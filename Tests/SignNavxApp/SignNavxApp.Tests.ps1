$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

# SignNavxApp.ps1 requires PowerShell 7. The tests are running in a separate step in the CI workflow, using PowerShell 7 on both Windows and Linux.
Describe "SignNavxApp" -Skip:($PSVersionTable.PSVersion.Major -lt 7) {
    BeforeAll {
        if ($PSVersionTable.PSVersion.Major -lt 7) {
            return
        }

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'scriptPath', Justification = 'False positive.')]
        $scriptPath = Join-Path $PSScriptRoot '../../Actions/Sign/SignNavxApp.ps1' -Resolve
        $sha256 = [System.Security.Cryptography.HashAlgorithmName]::SHA256
        $pkcs1 = [System.Security.Cryptography.RSASignaturePadding]::Pkcs1

        # Create a certificate chain: root CA -> issuing CA -> code signing certificate
        $rootKey = [System.Security.Cryptography.RSA]::Create(2048)
        $rootRequest = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Test Root CA', $rootKey, $sha256, $pkcs1)
        $rootRequest.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
        $rootCertificate = $rootRequest.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-2), [DateTimeOffset]::UtcNow.AddDays(30))

        $issuingKey = [System.Security.Cryptography.RSA]::Create(2048)
        $issuingRequest = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Test Issuing CA', $issuingKey, $sha256, $pkcs1)
        $issuingRequest.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
        $issuingCertificate = $issuingRequest.Create($rootCertificate, [DateTimeOffset]::UtcNow.AddDays(-2), [DateTimeOffset]::UtcNow.AddDays(20), [byte[]](1, 2, 3, 4))
        $issuingCertificate = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::CopyWithPrivateKey($issuingCertificate, $issuingKey)

        # The serial number has the most significant bit set, which requires a leading zero in the DER encoding
        $signingKey = [System.Security.Cryptography.RSA]::Create(2048)
        $signingRequest = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Test Code Signing', $signingKey, $sha256, $pkcs1)
        $enhancedKeyUsages = [System.Security.Cryptography.OidCollection]::new()
        $enhancedKeyUsages.Add([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.3')) | Out-Null
        $signingRequest.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($enhancedKeyUsages, $false))
        $signingCertificate = $signingRequest.Create($issuingCertificate, [DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(10), [byte[]](0x9A, 0x11, 0x22, 0x33))
        $signingCertificate = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::CopyWithPrivateKey($signingCertificate, $signingKey)

        $certificates = [System.Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
        $certificates.Add($signingCertificate) | Out-Null
        $certificates.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($issuingCertificate.RawData)) | Out-Null
        $certificates.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($rootCertificate.RawData)) | Out-Null
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'pfxFile', Justification = 'False positive.')]
        $pfxFile = Join-Path $TestDrive 'test.pfx'
        [System.IO.File]::WriteAllBytes($pfxFile, $certificates.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, 'pfx-password'))
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'pfxPassword', Justification = 'False positive.')]
        $pfxPassword = [System.Net.NetworkCredential]::new('', 'pfx-password').SecurePassword

        $publicCertificates = [System.Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
        $publicCertificates.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($rootCertificate.RawData)) | Out-Null
        $publicCertificates.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($issuingCertificate.RawData)) | Out-Null
        $publicCertificates.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($signingCertificate.RawData)) | Out-Null
        # Azure Trusted Signing returns the certificate chain as a base64 encoded string containing a base64 encoded PKCS#7 certificate chain
        $pkcs7 = [System.Convert]::ToBase64String($publicCertificates.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs7))
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'trustedSigningCertificateChain', Justification = 'Used by mocks.')]
        $trustedSigningCertificateChain = [System.Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes($pkcs7))

        # Certificate of the fake timestamp service. A timestamp certificate must have timestamping as its only (and critical) enhanced key usage.
        $timestampRequest = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Test Timestamp Service', [System.Security.Cryptography.RSA]::Create(2048), $sha256, $pkcs1)
        $timestampKeyUsages = [System.Security.Cryptography.OidCollection]::new()
        $timestampKeyUsages.Add([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.8')) | Out-Null
        $timestampRequest.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($timestampKeyUsages, $true))
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'timestampCertificate', Justification = 'Used by mocks.')]
        $timestampCertificate = $timestampRequest.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(10))

        function New-DerElement([int] $tag, [byte[]] $content) {
            $length = $content.Length
            if ($length -lt 0x80) {
                $header = [byte[]]@($tag, $length)
            }
            elseif ($length -lt 0x100) {
                $header = [byte[]]@($tag, 0x81, $length)
            }
            else {
                $header = [byte[]]@($tag, 0x82, ($length -shr 8), ($length -band 0xFF))
            }
            return , [byte[]]($header + $content)
        }

        # Creates the response to a RFC 3161 timestamp request, like a timestamp service does: a timestamp token (TSTInfo) signed by the timestamp service
        function New-TimestampResponse([byte[]] $requestBytes) {
            $request = $null
            $bytesConsumed = 0
            [System.Security.Cryptography.Pkcs.Rfc3161TimestampRequest]::TryDecode($requestBytes, [ref] $request, [ref] $bytesConsumed) | Should -BeTrue
            $hashAlgorithm = New-DerElement 0x30 ([byte[]]([System.Security.Cryptography.CryptoConfig]::EncodeOID($request.HashAlgorithmId.Value) + [byte[]]@(0x05, 0x00)))
            $messageImprint = New-DerElement 0x30 ([byte[]]($hashAlgorithm + (New-DerElement 0x04 $request.GetMessageHash().ToArray())))
            $tstInfo = New-DerElement 0x30 ([byte[]](
                    (New-DerElement 0x02 ([byte[]]@(1))) +
                    [System.Security.Cryptography.CryptoConfig]::EncodeOID('1.2.3.4.1') +
                    $messageImprint +
                    (New-DerElement 0x02 ([byte[]]@(0x01, 0x02, 0x03))) +
                    (New-DerElement 0x18 ([System.Text.Encoding]::ASCII.GetBytes([DateTime]::UtcNow.ToString('yyyyMMddHHmmss') + 'Z'))) +
                    (New-DerElement 0x02 $request.GetNonce().ToArray())
                ))

            $timestampToken = [System.Security.Cryptography.Pkcs.SignedCms]::new([System.Security.Cryptography.Pkcs.ContentInfo]::new([System.Security.Cryptography.Oid]::new('1.2.840.113549.1.9.16.1.4'), $tstInfo))
            $cmsSigner = [System.Security.Cryptography.Pkcs.CmsSigner]::new([System.Security.Cryptography.Pkcs.SubjectIdentifierType]::IssuerAndSerialNumber, $timestampCertificate)
            $cmsSigner.IncludeOption = [System.Security.Cryptography.X509Certificates.X509IncludeOption]::EndCertOnly
            $cmsSigner.DigestAlgorithm = [System.Security.Cryptography.Oid]::new('2.16.840.1.101.3.4.2.1')
            # The signingCertificateV2 attribute, which identifies the certificate of the timestamp service by its SHA256 hash
            $signingCertificateV2 = New-DerElement 0x30 (New-DerElement 0x30 (New-DerElement 0x30 (New-DerElement 0x04 ([System.Security.Cryptography.SHA256]::HashData($timestampCertificate.RawData)))))
            $cmsSigner.SignedAttributes.Add([System.Security.Cryptography.AsnEncodedData]::new([System.Security.Cryptography.Oid]::new('1.2.840.113549.1.9.16.2.47'), $signingCertificateV2)) | Out-Null
            $timestampToken.ComputeSignature($cmsSigner)

            # Status 0 means that the timestamp is granted
            $status = New-DerElement 0x30 (New-DerElement 0x02 ([byte[]]@(0)))
            return , (New-DerElement 0x30 ([byte[]]($status + $timestampToken.Encode())))
        }

        function ConvertTo-Base64Url([byte[]] $bytes) {
            return [System.Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }

        function ConvertFrom-Base64Url([string] $value) {
            $value = $value.Replace('-', '+').Replace('_', '/')
            return , [System.Convert]::FromBase64String($value.PadRight($value.Length + ((4 - ($value.Length % 4)) % 4), '='))
        }

        function Get-Sha256([byte[]] $bytes, [int] $count = -1) {
            if ($count -lt 0) {
                $count = $bytes.Length
            }
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                return [System.Convert]::ToHexString($sha256.ComputeHash($bytes, 0, $count))
            }
            finally {
                $sha256.Dispose()
            }
        }

        # Creates a file in the NAVX format: a 40 bytes header containing the size of the content, followed by the content
        function New-NavxFile([string] $name, [int] $contentSize = 5000) {
            $content = [byte[]]::new($contentSize)
            [System.Random]::new(42).NextBytes($content)
            $header = [byte[]]::new(40)
            [System.Text.Encoding]::ASCII.GetBytes('NAVX').CopyTo($header, 0)
            [System.BitConverter]::GetBytes([int] 40).CopyTo($header, 4)
            [System.BitConverter]::GetBytes([int] 2).CopyTo($header, 8)
            [guid]::NewGuid().ToByteArray().CopyTo($header, 12)
            [System.BitConverter]::GetBytes([int] $contentSize).CopyTo($header, 28)
            [System.Text.Encoding]::ASCII.GetBytes('NAVX').CopyTo($header, 36)
            $path = Join-Path $TestDrive $name
            [System.IO.File]::WriteAllBytes($path, [byte[]]($header + $content))
            return $path
        }

        # Reads the signature block of a NAVX file: NXSB, the PKCS#7 signature, the offset of the signature block and NXSB
        function Read-NavxSignature([string] $path) {
            $bytes = [System.IO.File]::ReadAllBytes($path)
            $offset = 40 + [System.BitConverter]::ToInt32($bytes, 28)
            $signedCms = [System.Security.Cryptography.Pkcs.SignedCms]::new()
            $signedCms.Decode([byte[]]$bytes[($offset + 4)..($bytes.Length - 9)])
            $content = $signedCms.ContentInfo.Content
            return @{
                "Bytes" = $bytes
                "Offset" = $offset
                "HeadMagic" = [System.Text.Encoding]::ASCII.GetString($bytes, $offset, 4)
                "TailMagic" = [System.Text.Encoding]::ASCII.GetString($bytes, $bytes.Length - 4, 4)
                "TailOffset" = [System.BitConverter]::ToInt32($bytes, $bytes.Length - 8)
                "SignedCms" = $signedCms
                "Signer" = $signedCms.SignerInfos[0]
                "ContentHex" = [System.Convert]::ToHexString($content)
                "FileDigestHex" = [System.Convert]::ToHexString([byte[]]$content[($content.Length - 32)..($content.Length - 1)])
            }
        }

        # Asserts that a NAVX file has a valid Authenticode signature, made by the test code signing certificate
        function Assert-ValidNavxSignature([string] $path, [byte[]] $unsignedBytes) {
            $signature = Read-NavxSignature -path $path
            $signature.HeadMagic | Should -Be 'NXSB'
            $signature.TailMagic | Should -Be 'NXSB'
            $signature.TailOffset | Should -Be $signature.Offset
            $signature.Offset | Should -Be $unsignedBytes.Length
            # The part of the file covered by the signature is unchanged
            Get-Sha256 -bytes $signature.Bytes -count $signature.Offset | Should -Be (Get-Sha256 -bytes $unsignedBytes)
            $signature.SignedCms.ContentInfo.ContentType.Value | Should -Be '1.3.6.1.4.1.311.2.1.4'
            $signature.FileDigestHex | Should -Be (Get-Sha256 -bytes $unsignedBytes)
            # The identifier of the NAV SIP
            $signature.ContentHex | Should -BeLike "*$([System.Convert]::ToHexString(([guid]'36FFA03E-F824-48E7-8E07-4A2DCB034CC7').ToByteArray()))*"
            $signature.SignedCms.SignerInfos.Count | Should -Be 1
            $signature.Signer.Certificate.Thumbprint | Should -Be $signingCertificate.Thumbprint
            # Verifies the signature and the message digest
            { $signature.Signer.CheckSignature($true) } | Should -Not -Throw
            return $signature
        }

        function Get-KeyVaultResponse($Method, $Uri, $Body) {
            if ("$Method" -eq 'Get' -and "$Uri" -eq 'https://my-vault.vault.azure.net/certificates/my-certificate?api-version=7.4') {
                return [PSCustomObject]@{ "kid" = $state.KeyVaultKeyId; "cer" = [System.Convert]::ToBase64String($signingCertificate.RawData) }
            }
            if ("$Method" -eq 'Post' -and "$Uri" -eq 'https://my-vault.vault.azure.net/keys/my-certificate/0123456789/sign?api-version=7.4') {
                $request = $Body | ConvertFrom-Json
                $request.alg | Should -Be 'RS256'
                $signature = $signingKey.SignHash((ConvertFrom-Base64Url $request.value), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
                return [PSCustomObject]@{ "kid" = $state.KeyVaultKeyId; "value" = ConvertTo-Base64Url $signature }
            }
            throw "Unexpected request: $Method $Uri"
        }

        # Signing with Azure Trusted Signing is a long-running operation, which is in progress when the status is requested the first time
        function Get-TrustedSigningResponse($Method, $Uri, $Body) {
            $profileUrl = 'https://weu.codesigning.azure.net/codesigningaccounts/my-account/certificateprofiles/my-profile'
            if ("$Method" -eq 'Post' -and "$Uri" -eq "$($profileUrl):sign?api-version=2024-06-15") {
                $request = $Body | ConvertFrom-Json
                $request.signatureAlgorithm | Should -Be 'RS256'
                $state.Signature = $signingKey.SignHash([System.Convert]::FromBase64String($request.digest), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
                $state.StatusRequests = 0
                return [PSCustomObject]@{ "id" = 'my-operation-id'; "status" = 'InProgress'; "result" = [PSCustomObject]@{} }
            }
            if ("$Method" -eq 'Get' -and "$Uri" -eq "$profileUrl/sign/my-operation-id?api-version=2024-06-15") {
                $state.StatusRequests++
                if ($state.StatusRequests -lt 2) {
                    return [PSCustomObject]@{ "id" = 'my-operation-id'; "status" = 'InProgress'; "result" = [PSCustomObject]@{} }
                }
                return [PSCustomObject]@{ "id" = 'my-operation-id'; "status" = 'Succeeded'; "result" = [PSCustomObject]@{ "signature" = [System.Convert]::ToBase64String($state.Signature); "signingCertificate" = $trustedSigningCertificateChain } }
            }
            throw "Unexpected request: $Method $Uri"
        }
    }

    BeforeEach {
        $requests = [System.Collections.Generic.List[hashtable]]::new()
        # State shared with the mocks, which are running in the scope of the script being tested
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'state', Justification = 'Used by mocks.')]
        $state = @{ "KeyVaultKeyId" = 'https://my-vault.vault.azure.net/keys/my-certificate/0123456789' }
        Mock Write-Host {}
        Mock Start-Sleep {}
        Mock Invoke-WebRequest { throw "Unexpected request: $Uri" }
        Mock Invoke-RestMethod {
            $requests.Add(@{ "Method" = "$Method"; "Uri" = "$Uri"; "Authorization" = $Headers.Authorization })
            return Get-KeyVaultResponse -Method $Method -Uri $Uri -Body $Body
        }
    }

    It 'Signs an app with a .pfx file' {
        $appFile = New-NavxFile -name 'My Publisher, Inc._My App_1.0.0.0.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)

        & $scriptPath -FilesToSign (Join-Path $TestDrive '*_My App_*.app') -PfxFile $pfxFile -PfxPassword $pfxPassword -Description 'My description' -DescriptionUrl 'https://github.com/org/repo' -TimestampService ''

        $signature = Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes
        # The issuing certificate is included in the signature, the root certificate isn't
        $signature.SignedCms.Certificates.Subject | Sort-Object | Should -Be @('CN=Test Code Signing', 'CN=Test Issuing CA')
        $opusInfo = [System.Convert]::ToHexString(($signature.Signer.SignedAttributes | Where-Object { $_.Oid.Value -eq '1.3.6.1.4.1.311.2.1.12' }).Values[0].RawData)
        $opusInfo | Should -BeLike "*$([System.Convert]::ToHexString([System.Text.Encoding]::BigEndianUnicode.GetBytes('My description')))*"
        $opusInfo | Should -BeLike "*$([System.Convert]::ToHexString([System.Text.Encoding]::ASCII.GetBytes('https://github.com/org/repo')))*"
        $signature.Signer.SignedAttributes.Oid.Value | Should -Be @('1.2.840.113549.1.9.3', '1.3.6.1.4.1.311.2.1.11', '1.2.840.113549.1.9.4', '1.3.6.1.4.1.311.2.1.12')
    }

    It 'Replaces an existing signature' {
        $appFile = New-NavxFile -name 'resign.app' -contentSize 2500000
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)

        & $scriptPath -FilesToSign $appFile -PfxFile $pfxFile -PfxPassword $pfxPassword -Description 'A much longer description than the second description' -TimestampService ''
        $firstLength = (Get-Item $appFile).Length
        & $scriptPath -FilesToSign $appFile -PfxFile $pfxFile -PfxPassword $pfxPassword -Description 'Short' -TimestampService '' -DigestAlgorithm 'SHA256'

        (Get-Item $appFile).Length | Should -BeLessThan $firstLength
        Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes | Out-Null
    }

    It 'Does not modify files which cannot be signed (<name>)' -TestCases @(
        @{ "name" = 'not a NAVX file'; "trailingBytes" = 0; "magic" = 'ZIPX'; "expectedError" = '*NAVX header not found*' }
        @{ "name" = 'unexpected data after the content'; "trailingBytes" = 100; "magic" = 'NAVX'; "expectedError" = '*NAVX signature block not found*' }
    ) {
        param($trailingBytes, $magic, $expectedError)
        $appFile = New-NavxFile -name 'invalid.app'
        $bytes = [System.IO.File]::ReadAllBytes($appFile) + [byte[]]::new($trailingBytes)
        [System.Text.Encoding]::ASCII.GetBytes($magic).CopyTo($bytes, 0)
        [System.IO.File]::WriteAllBytes($appFile, [byte[]]$bytes)

        { & $scriptPath -FilesToSign $appFile -PfxFile $pfxFile -PfxPassword $pfxPassword -TimestampService '' } | Should -Throw $expectedError
        Get-Sha256 -bytes ([System.IO.File]::ReadAllBytes($appFile)) | Should -Be (Get-Sha256 -bytes ([byte[]]$bytes))
    }

    It 'Adds a timestamp from the timestamp service to the signature' {
        $appFile = New-NavxFile -name 'timestamped.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
        Mock Invoke-WebRequest { return [PSCustomObject]@{ "Content" = New-TimestampResponse -requestBytes $Body } } -ParameterFilter { $Uri -eq 'http://timestamp.example.com' -and $ContentType -eq 'application/timestamp-query' }

        & $scriptPath -FilesToSign $appFile -PfxFile $pfxFile -PfxPassword $pfxPassword -TimestampService 'http://timestamp.example.com'

        $signature = Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        $timestampAttribute = @($signature.Signer.UnsignedAttributes | Where-Object { $_.Oid.Value -eq '1.3.6.1.4.1.311.3.3.1' })
        $timestampAttribute.Count | Should -Be 1
        $timestampToken = $null
        $bytesConsumed = 0
        [System.Security.Cryptography.Pkcs.Rfc3161TimestampToken]::TryDecode($timestampAttribute[0].Values[0].RawData, [ref] $timestampToken, [ref] $bytesConsumed) | Should -BeTrue
        # The timestamp token is a timestamp of the signature, signed by the timestamp service
        $timestampToken.TokenInfo.HashAlgorithmId.Value | Should -Be '2.16.840.1.101.3.4.2.1'
        [System.Convert]::ToHexString($timestampToken.TokenInfo.GetMessageHash().ToArray()) | Should -Be (Get-Sha256 -bytes $signature.Signer.GetSignature())
        $timestampSigner = $timestampToken.AsSignedCms().SignerInfos[0]
        $timestampSigner.Certificate.Subject | Should -Be 'CN=Test Timestamp Service'
        { $timestampSigner.CheckSignature($true) } | Should -Not -Throw
    }

    It 'Does not modify the file when the timestamp service fails' {
        $appFile = New-NavxFile -name 'timestamp.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)

        { & $scriptPath -FilesToSign $appFile -PfxFile $pfxFile -PfxPassword $pfxPassword -TimestampService 'http://timestamp.example.com' } | Should -Throw '*Unable to get a timestamp from http://timestamp.example.com*'

        Should -Invoke Invoke-WebRequest -Times 3 -Exactly -ParameterFilter { $Uri -eq 'http://timestamp.example.com' -and $ContentType -eq 'application/timestamp-query' }
        Get-Sha256 -bytes ([System.IO.File]::ReadAllBytes($appFile)) | Should -Be (Get-Sha256 -bytes $unsignedBytes)
    }

    It 'Signs apps with a certificate in Azure Key Vault using an access token' {
        $appFile1 = New-NavxFile -name 'keyvault1.app'
        $appFile2 = New-NavxFile -name 'keyvault2.app' -contentSize 100
        $unsignedBytes1 = [System.IO.File]::ReadAllBytes($appFile1)
        $unsignedBytes2 = [System.IO.File]::ReadAllBytes($appFile2)

        & $scriptPath -FilesToSign (Join-Path $TestDrive 'keyvault*.app') -KeyVaultName 'my-vault' -CertificateName 'my-certificate' -AccessToken 'my-access-token' -TimestampService ''

        Assert-ValidNavxSignature -path $appFile1 -unsignedBytes $unsignedBytes1 | Out-Null
        Assert-ValidNavxSignature -path $appFile2 -unsignedBytes $unsignedBytes2 | Out-Null
        # The certificate is only requested once, and the access token is used for all requests
        $requests.Method | Should -Be @('Get', 'Post', 'Post')
        $requests.Authorization | Select-Object -Unique | Should -Be 'Bearer my-access-token'
    }

    It 'Authenticates with Azure using clientId and clientSecret' {
        $appFile = New-NavxFile -name 'clientsecret.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
        Mock Invoke-RestMethod {
            $state.TokenRequest = $Body
            return [PSCustomObject]@{ "access_token" = 'token-from-client-secret' }
        } -ParameterFilter { "$Uri" -eq 'https://login.microsoftonline.com/my-tenant-id/oauth2/v2.0/token' }

        & $scriptPath -FilesToSign $appFile -KeyVaultName 'https://my-vault.vault.azure.net/' -CertificateName 'my-certificate' -ClientId 'my-client-id' -ClientSecret 'my-client-secret' -TenantId 'my-tenant-id' -TimestampService ''

        Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes | Out-Null
        $state.TokenRequest.client_id | Should -Be 'my-client-id'
        $state.TokenRequest.client_secret | Should -Be 'my-client-secret'
        $state.TokenRequest.scope | Should -Be 'https://vault.azure.net/.default'
        $requests.Authorization | Select-Object -Unique | Should -Be 'Bearer token-from-client-secret'
    }

    It 'Authenticates with Azure using the current Azure PowerShell context' {
        $appFile = New-NavxFile -name 'azcontext.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
        function Get-AzAccessToken { param($ResourceUrl) throw "Get-AzAccessToken should be mocked (called for $ResourceUrl)" }
        Mock Get-AzAccessToken { return [PSCustomObject]@{ "Token" = [System.Net.NetworkCredential]::new('', "token-for-$ResourceUrl").SecurePassword } }

        & $scriptPath -FilesToSign $appFile -KeyVaultName 'my-vault' -CertificateName 'my-certificate' -TimestampService ''

        Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes | Out-Null
        $requests.Authorization | Select-Object -Unique | Should -Be 'Bearer token-for-https://vault.azure.net'
    }

    It 'Does not send the access token to another host than the Key Vault' {
        $appFile = New-NavxFile -name 'otherhost.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
        $state.KeyVaultKeyId = 'https://other-vault.vault.azure.net/keys/my-certificate/0123456789'

        { & $scriptPath -FilesToSign $appFile -KeyVaultName 'my-vault' -CertificateName 'my-certificate' -AccessToken 'my-access-token' -TimestampService '' } | Should -Throw '*is not located in the Key Vault*'
        { & $scriptPath -FilesToSign $appFile -KeyVaultName 'http://my-vault.vault.azure.net' -CertificateName 'my-certificate' -AccessToken 'my-access-token' -TimestampService '' } | Should -Throw '*is not a https URL*'

        $requests.Method | Should -Be @('Get')
        Get-Sha256 -bytes ([System.IO.File]::ReadAllBytes($appFile)) | Should -Be (Get-Sha256 -bytes $unsignedBytes)
    }

    It 'Signs an app with Azure Trusted Signing' {
        $appFile = New-NavxFile -name 'trustedsigning.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
        Mock Invoke-RestMethod {
            $requests.Add(@{ "Method" = "$Method"; "Uri" = "$Uri"; "Authorization" = $Headers.Authorization })
            return Get-TrustedSigningResponse -Method $Method -Uri $Uri -Body $Body
        }

        & $scriptPath -FilesToSign $appFile -SigningEndpoint 'https://weu.codesigning.azure.net/' -SigningAccount 'my-account' -SigningCertificateProfile 'my-profile' -AccessToken 'my-access-token' -TimestampService ''

        $signature = Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes
        $signature.SignedCms.Certificates.Subject | Sort-Object | Should -Be @('CN=Test Code Signing', 'CN=Test Issuing CA')
        $requests.Method | Should -Be @('Post', 'Get', 'Get')
        $requests.Authorization | Select-Object -Unique | Should -Be 'Bearer my-access-token'
    }

    It 'Does not modify the file when Azure Trusted Signing fails' {
        $appFile = New-NavxFile -name 'trustedsigningfailure.app'
        $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
        Mock Invoke-RestMethod { return [PSCustomObject]@{ "id" = 'my-operation-id'; "status" = 'Failed'; "result" = [PSCustomObject]@{} } }

        { & $scriptPath -FilesToSign $appFile -SigningEndpoint 'weu.codesigning.azure.net' -SigningAccount 'my-account' -SigningCertificateProfile 'my-profile' -AccessToken 'my-access-token' -TimestampService '' } | Should -Throw '*ended with status Failed*'

        Get-Sha256 -bytes ([System.IO.File]::ReadAllBytes($appFile)) | Should -Be (Get-Sha256 -bytes $unsignedBytes)
    }

    # The Sign action uses SignNavxApp.ps1 on other platforms than Windows, where the dotnet signing tool isn't supported
    Context 'Sign action on other platforms than Windows' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '../../Actions/Sign/Sign.psm1') -Force -DisableNameChecking
            function global:Get-AzAccessToken { param($ResourceUrl) throw "Get-AzAccessToken should be mocked (called for $ResourceUrl)" }
        }

        AfterAll {
            Remove-Module Sign -Force -ErrorAction SilentlyContinue
            Remove-Item -Path 'function:\Get-AzAccessToken' -ErrorAction SilentlyContinue
        }

        BeforeEach {
            Mock Write-Host {} -ModuleName Sign
            Mock Start-Sleep {} -ModuleName Sign
            Mock Test-IsWindowsPlatform { return $false } -ModuleName Sign
            Mock Install-SigningTool { throw 'The dotnet signing tool should not be used on other platforms than Windows' } -ModuleName Sign
        }

        It 'Signs an app with a certificate in Azure Key Vault using clientId and clientSecret' {
            $appFile = New-NavxFile -name 'action-keyvault.app'
            $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
            Mock Invoke-RestMethod {
                if ("$Uri" -eq 'https://login.microsoftonline.com/my-tenant-id/oauth2/v2.0/token') {
                    return [PSCustomObject]@{ "access_token" = 'token-from-client-secret' }
                }
                $requests.Add(@{ "Method" = "$Method"; "Uri" = "$Uri"; "Authorization" = $Headers.Authorization })
                return Get-KeyVaultResponse -Method $Method -Uri $Uri -Body $Body
            } -ModuleName Sign

            Invoke-SigningTool -KeyVaultName 'my-vault' -CertificateName 'my-certificate' -ClientId 'my-client-id' -ClientSecret 'my-client-secret' -TenantId 'my-tenant-id' `
                -FilesToSign (Join-Path $TestDrive 'action-key*.app') -Description 'Signed with AL-Go for GitHub' -DescriptionUrl 'https://github.com/org/repo' -TimestampService '' -DigestAlgorithm 'SHA256'

            Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes | Out-Null
            $requests.Method | Should -Be @('Get', 'Post')
            $requests.Authorization | Select-Object -Unique | Should -Be 'Bearer token-from-client-secret'
        }

        It 'Signs an app with Azure Trusted Signing using the current Azure context' {
            $appFile = New-NavxFile -name 'action-trustedsigning.app'
            $unsignedBytes = [System.IO.File]::ReadAllBytes($appFile)
            Mock Get-AzAccessToken { return [PSCustomObject]@{ "Token" = [System.Net.NetworkCredential]::new('', "token-for-$ResourceUrl").SecurePassword } } -ModuleName Sign
            Mock Invoke-RestMethod {
                $requests.Add(@{ "Method" = "$Method"; "Uri" = "$Uri"; "Authorization" = $Headers.Authorization })
                return Get-TrustedSigningResponse -Method $Method -Uri $Uri -Body $Body
            } -ModuleName Sign

            Invoke-SigningTool -SigningEndpoint 'https://weu.codesigning.azure.net' -SigningAccount 'my-account' -SigningCertificateProfile 'my-profile' `
                -FilesToSign $appFile -Description 'Signed with AL-Go for GitHub' -DescriptionUrl 'https://github.com/org/repo' -TimestampService ''

            Assert-ValidNavxSignature -path $appFile -unsignedBytes $unsignedBytes | Out-Null
            $requests.Authorization | Select-Object -Unique | Should -Be 'Bearer token-for-https://codesigning.azure.net'
        }
    }
}
