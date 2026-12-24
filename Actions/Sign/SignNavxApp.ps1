#Requires -Version 7.2
<#
    .SYNOPSIS
    Signs Business Central app files (.app files in the NAVX format) with a code signing certificate.
    .DESCRIPTION
    Signs Business Central app files with an Authenticode signature, in the same way as the NAV SIP (NavSip.dll) does it on Windows.
    The script is self-contained. It doesn't use NavSip.dll, SignTool or any other external signing tool and works on Windows, Linux and macOS.

    The code signing certificate can be:
    - A certificate in an Azure Key Vault (the private key never leaves the Key Vault)
    - A certificate profile in an Azure Trusted Signing (Artifact Signing) account
    - A .pfx file

    When using Azure Key Vault or Azure Trusted Signing, authentication is done using (in this order):
    - The access token specified in AccessToken
    - The service principal specified in ClientId, ClientSecret and TenantId
    - The current Azure PowerShell context (Connect-AzAccount)

    Only RSA certificates are supported. An existing signature on a file is replaced.
    .PARAMETER FilesToSign
    The path to the file(s) to be signed. Supports wildcards.
    .PARAMETER KeyVaultName
    The name (or https URL) of the Azure Key Vault where the certificate is stored.
    .PARAMETER CertificateName
    The name of the certificate in the Azure Key Vault.
    .PARAMETER SigningEndpoint
    The endpoint of the Azure Trusted Signing account (ex. https://weu.codesigning.azure.net).
    .PARAMETER SigningAccount
    The name of the Azure Trusted Signing account.
    .PARAMETER SigningCertificateProfile
    The name of the certificate profile in the Azure Trusted Signing account.
    .PARAMETER PfxFile
    The path to a .pfx file containing the code signing certificate and its private key.
    .PARAMETER PfxPassword
    The password of the .pfx file.
    .PARAMETER ClientId
    [Optional] The client ID of the service principal used to authenticate with Azure.
    .PARAMETER ClientSecret
    [Optional] The client secret of the service principal used to authenticate with Azure.
    .PARAMETER TenantId
    [Optional] The tenant ID of the service principal used to authenticate with Azure.
    .PARAMETER AccessToken
    [Optional] An access token used to authenticate with Azure. The token must be issued for https://vault.azure.net (Azure Key Vault) or https://codesigning.azure.net (Azure Trusted Signing).
    .PARAMETER Description
    The description to be included in the signature.
    .PARAMETER DescriptionUrl
    The URL to be included in the signature.
    .PARAMETER TimestampService
    The URL of the RFC 3161 timestamp server. Specify an empty string to sign without a timestamp.
    .PARAMETER DigestAlgorithm
    The digest algorithm to use for signing and timestamping.
    .EXAMPLE
    ./SignNavxApp.ps1 -FilesToSign "./output/*.app" -KeyVaultName "my-key-vault" -CertificateName "my-certificate" -ClientId "my-client-id" -ClientSecret "my-client-secret" -TenantId "my-tenant-id" -Description "Signed with AL-Go for GitHub" -DescriptionUrl "https://github.com/myorg/myrepo"
    .EXAMPLE
    ./SignNavxApp.ps1 -FilesToSign "./output/*.app" -SigningEndpoint "https://weu.codesigning.azure.net" -SigningAccount "my-account" -SigningCertificateProfile "my-profile"
    .EXAMPLE
    ./SignNavxApp.ps1 -FilesToSign "./output/my.app" -PfxFile "./my-certificate.pfx" -PfxPassword (Read-Host -AsSecureString)
#>
[CmdletBinding(DefaultParameterSetName = 'KeyVault')]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string[]] $FilesToSign,
    [Parameter(Mandatory = $true, ParameterSetName = 'KeyVault')]
    [string] $KeyVaultName,
    [Parameter(Mandatory = $true, ParameterSetName = 'KeyVault')]
    [string] $CertificateName,
    [Parameter(Mandatory = $true, ParameterSetName = 'TrustedSigning')]
    [string] $SigningEndpoint,
    [Parameter(Mandatory = $true, ParameterSetName = 'TrustedSigning')]
    [string] $SigningAccount,
    [Parameter(Mandatory = $true, ParameterSetName = 'TrustedSigning')]
    [string] $SigningCertificateProfile,
    [Parameter(Mandatory = $true, ParameterSetName = 'Pfx')]
    [string] $PfxFile,
    [Parameter(Mandatory = $false, ParameterSetName = 'Pfx')]
    [securestring] $PfxPassword,
    [Parameter(Mandatory = $false, ParameterSetName = 'KeyVault')]
    [Parameter(Mandatory = $false, ParameterSetName = 'TrustedSigning')]
    [string] $ClientId,
    [Parameter(Mandatory = $false, ParameterSetName = 'KeyVault')]
    [Parameter(Mandatory = $false, ParameterSetName = 'TrustedSigning')]
    [string] $ClientSecret,
    [Parameter(Mandatory = $false, ParameterSetName = 'KeyVault')]
    [Parameter(Mandatory = $false, ParameterSetName = 'TrustedSigning')]
    [string] $TenantId,
    [Parameter(Mandatory = $false, ParameterSetName = 'KeyVault')]
    [Parameter(Mandatory = $false, ParameterSetName = 'TrustedSigning')]
    [string] $AccessToken,
    [Parameter(Mandatory = $false)]
    [string] $Description = '',
    [Parameter(Mandatory = $false)]
    [string] $DescriptionUrl = '',
    [Parameter(Mandatory = $false)]
    [string] $TimestampService = 'http://timestamp.digicert.com',
    [Parameter(Mandatory = $false)]
    [ValidateSet('sha256', 'sha384', 'sha512')]
    [string] $DigestAlgorithm = 'sha256'
)

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

# Minimal DER encoder for the ASN.1 structures in an Authenticode signature
class NavxDer {
    static [byte[]] Concat([byte[][]] $items) {
        $stream = [System.IO.MemoryStream]::new()
        foreach ($item in $items) {
            $stream.Write($item, 0, $item.Length)
        }
        return $stream.ToArray()
    }

    static [byte[]] Element([int] $tag, [byte[]] $content) {
        $stream = [System.IO.MemoryStream]::new()
        $stream.WriteByte($tag)
        $length = $content.Length
        if ($length -lt 0x80) {
            $stream.WriteByte($length)
        }
        else {
            $lengthBytes = [System.Collections.Generic.List[byte]]::new()
            while ($length -gt 0) {
                $lengthBytes.Insert(0, [byte]($length -band 0xFF))
                $length = $length -shr 8
            }
            $stream.WriteByte(0x80 -bor $lengthBytes.Count)
            $stream.Write($lengthBytes.ToArray(), 0, $lengthBytes.Count)
        }
        $stream.Write($content, 0, $content.Length)
        return $stream.ToArray()
    }

    static [byte[]] Sequence([byte[][]] $items) {
        return [NavxDer]::Element(0x30, [NavxDer]::Concat($items))
    }

    # DER requires the elements of a SET OF to be sorted by their encoding
    static [byte[]] SetOf([int] $tag, [byte[][]] $items) {
        $sorted = [System.Collections.Generic.List[byte[]]]::new($items)
        $sorted.Sort([System.Comparison[byte[]]] { param($x, $y) [string]::CompareOrdinal([System.Convert]::ToHexString($x), [System.Convert]::ToHexString($y)) })
        return [NavxDer]::Element($tag, [NavxDer]::Concat($sorted.ToArray()))
    }

    static [byte[]] SetOf([byte[][]] $items) {
        return [NavxDer]::SetOf(0x31, $items)
    }

    static [byte[]] ObjectIdentifier([string] $oid) {
        $arcs = [uint64[]]$oid.Split('.')
        $stream = [System.IO.MemoryStream]::new()
        $stream.WriteByte(40 * $arcs[0] + $arcs[1])
        for ($i = 2; $i -lt $arcs.Length; $i++) {
            $arc = $arcs[$i]
            $arcBytes = [System.Collections.Generic.List[byte]]::new()
            $arcBytes.Add([byte]($arc -band 0x7F))
            $arc = $arc -shr 7
            while ($arc -gt 0) {
                $arcBytes.Insert(0, [byte](0x80 -bor ($arc -band 0x7F)))
                $arc = $arc -shr 7
            }
            $stream.Write($arcBytes.ToArray(), 0, $arcBytes.Count)
        }
        return [NavxDer]::Element(0x06, $stream.ToArray())
    }

    # Encodes a non-negative integer, specified as big-endian bytes
    static [byte[]] Integer([byte[]] $bigEndianValue) {
        $start = 0
        while ($start -lt ($bigEndianValue.Length - 1) -and $bigEndianValue[$start] -eq 0) {
            $start++
        }
        $length = $bigEndianValue.Length - $start
        $padding = 0
        if ($bigEndianValue[$start] -band 0x80) {
            $padding = 1
        }
        $content = [byte[]]::new($length + $padding)
        [System.Array]::Copy($bigEndianValue, $start, $content, $padding, $length)
        return [NavxDer]::Element(0x02, $content)
    }

    static [byte[]] Integer([int] $value) {
        return [NavxDer]::Integer([byte[]]@((($value -shr 24) -band 0xFF), (($value -shr 16) -band 0xFF), (($value -shr 8) -band 0xFF), ($value -band 0xFF)))
    }

    static [byte[]] OctetString([byte[]] $value) {
        return [NavxDer]::Element(0x04, $value)
    }

    static [byte[]] AlgorithmIdentifier([string] $oid) {
        return [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oid), [byte[]]@(0x05, 0x00)))
    }
}

$oids = @{
    "signedData"             = '1.2.840.113549.1.7.2'
    "contentType"            = '1.2.840.113549.1.9.3'
    "messageDigest"          = '1.2.840.113549.1.9.4'
    "rsaEncryption"          = '1.2.840.113549.1.1.1'
    "spcIndirectData"        = '1.3.6.1.4.1.311.2.1.4'
    "spcStatementType"       = '1.3.6.1.4.1.311.2.1.11'
    "spcSpOpusInfo"          = '1.3.6.1.4.1.311.2.1.12'
    "spcIndividualCodeSign"  = '1.3.6.1.4.1.311.2.1.21'
    "spcSipInfo"             = '1.3.6.1.4.1.311.2.1.30'
    "rfc3161CounterSign"     = '1.3.6.1.4.1.311.3.3.1'
}

$digestAlgorithms = @{
    "sha256" = @{ "Name" = [System.Security.Cryptography.HashAlgorithmName]::SHA256; "Oid" = '2.16.840.1.101.3.4.2.1'; "SignatureAlgorithm" = 'RS256' }
    "sha384" = @{ "Name" = [System.Security.Cryptography.HashAlgorithmName]::SHA384; "Oid" = '2.16.840.1.101.3.4.2.2'; "SignatureAlgorithm" = 'RS384' }
    "sha512" = @{ "Name" = [System.Security.Cryptography.HashAlgorithmName]::SHA512; "Oid" = '2.16.840.1.101.3.4.2.3'; "SignatureAlgorithm" = 'RS512' }
}

# The identifier of the NAV SIP, which is the subject interface package handling NAVX files on Windows
$navSipGuid = [guid]'36FFA03E-F824-48E7-8E07-4A2DCB034CC7'
$navxHeaderSize = 40
$navxMagic = 'NAVX'
$navxSignatureBlockMagic = 'NXSB'

$accessTokens = @{}
$azureCredentials = @{
    "AccessToken" = $AccessToken
    "ClientId" = $ClientId
    "ClientSecret" = $ClientSecret
    "TenantId" = $TenantId
}
$signingCertificates = $null

<#
    .SYNOPSIS
    Computes the hash of a byte array.
#>
function Get-Hash {
    param(
        [byte[]] $Data,
        [System.Security.Cryptography.HashAlgorithmName] $HashAlgorithmName
    )

    $hash = [System.Security.Cryptography.IncrementalHash]::CreateHash($HashAlgorithmName)
    try {
        $hash.AppendData($Data, 0, $Data.Length)
        return , $hash.GetHashAndReset()
    }
    finally {
        $hash.Dispose()
    }
}

<#
    .SYNOPSIS
    Reads the header of a NAVX file and computes the digest of the part of the file, which is covered by the signature.
    .DESCRIPTION
    A NAVX file consists of a 40 bytes header (including the size of the content), the content and an optional signature block.
    The signature covers the header and the content.
#>
function Get-NavxFileInfo {
    param(
        [string] $Path,
        [System.Security.Cryptography.HashAlgorithmName] $HashAlgorithmName
    )

    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $header = [byte[]]::new($navxHeaderSize)
        if ($stream.Read($header, 0, $navxHeaderSize) -ne $navxHeaderSize -or
            [System.Text.Encoding]::ASCII.GetString($header, 0, 4) -ne $navxMagic -or
            [System.Text.Encoding]::ASCII.GetString($header, 36, 4) -ne $navxMagic) {
            throw "$Path is not a Business Central app file (NAVX header not found)."
        }
        [long] $signatureOffset = $navxHeaderSize + [System.BitConverter]::ToUInt32($header, 28)
        if ($signatureOffset -gt $stream.Length) {
            throw "$Path is corrupt (the size in the NAVX header exceeds the size of the file)."
        }
        $isSigned = $stream.Length -gt $signatureOffset
        if ($isSigned) {
            $blockMagic = [byte[]]::new(4)
            $stream.Position = $signatureOffset
            if ($stream.Read($blockMagic, 0, 4) -ne 4 -or [System.Text.Encoding]::ASCII.GetString($blockMagic) -ne $navxSignatureBlockMagic) {
                throw "$Path contains unexpected data after the app content (NAVX signature block not found)."
            }
        }

        $stream.Position = 0
        $hash = [System.Security.Cryptography.IncrementalHash]::CreateHash($HashAlgorithmName)
        try {
            $buffer = [byte[]]::new(1MB)
            $remaining = $signatureOffset
            while ($remaining -gt 0) {
                $bytesRead = $stream.Read($buffer, 0, [System.Math]::Min($buffer.Length, $remaining))
                if ($bytesRead -le 0) {
                    throw "Unexpected end of file when reading $Path"
                }
                $hash.AppendData($buffer, 0, $bytesRead)
                $remaining -= $bytesRead
            }
            $digest = $hash.GetHashAndReset()
        }
        finally {
            $hash.Dispose()
        }
        return @{
            "SignatureOffset" = $signatureOffset
            "Digest" = $digest
            "IsSigned" = $isSigned
        }
    }
    finally {
        $stream.Dispose()
    }
}

<#
    .SYNOPSIS
    Writes the signature block to a NAVX file, replacing any existing signature block.
    .DESCRIPTION
    The signature block consists of the magic NXSB, the DER encoded PKCS#7 signature, the offset of the signature block and the magic NXSB.
#>
function Set-NavxSignature {
    param(
        [string] $Path,
        [long] $SignatureOffset,
        [byte[]] $SignedData
    )

    $magic = [System.Text.Encoding]::ASCII.GetBytes($navxSignatureBlockMagic)
    $offsetBytes = [byte[]]@(($SignatureOffset -band 0xFF), (($SignatureOffset -shr 8) -band 0xFF), (($SignatureOffset -shr 16) -band 0xFF), (($SignatureOffset -shr 24) -band 0xFF))
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $stream.SetLength($SignatureOffset)
        $stream.Position = $SignatureOffset
        $stream.Write($magic, 0, $magic.Length)
        $stream.Write($SignedData, 0, $SignedData.Length)
        $stream.Write($offsetBytes, 0, $offsetBytes.Length)
        $stream.Write($magic, 0, $magic.Length)
    }
    finally {
        $stream.Dispose()
    }
}

<#
    .SYNOPSIS
    Creates the content (without the outer SEQUENCE header) of the SpcIndirectDataContent structure for a NAVX file.
    .DESCRIPTION
    SpcIndirectDataContent contains the identification of the SIP and the digest of the file.
#>
function New-SpcIndirectDataContent {
    param(
        [byte[]] $FileDigest,
        [string] $DigestAlgorithmOid
    )

    $zero = [NavxDer]::Integer(0)
    $sipInfo = [NavxDer]::Sequence([byte[][]]@([NavxDer]::Integer(1), [NavxDer]::OctetString($navSipGuid.ToByteArray()), $zero, $zero, $zero, $zero, $zero))
    $data = [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.spcSipInfo), $sipInfo))
    $messageDigest = [NavxDer]::Sequence([byte[][]]@([NavxDer]::AlgorithmIdentifier($DigestAlgorithmOid), [NavxDer]::OctetString($FileDigest)))
    return , [NavxDer]::Concat([byte[][]]@($data, $messageDigest))
}

<#
    .SYNOPSIS
    Creates the DER encoded SET OF authenticated attributes, which is the data being signed.
#>
function New-SignedAttributes {
    param(
        [byte[]] $IndirectDataContent,
        [System.Security.Cryptography.HashAlgorithmName] $HashAlgorithmName,
        [string] $Description,
        [string] $DescriptionUrl
    )

    # In Authenticode, the message digest is the digest of the content of SpcIndirectDataContent, without the outer SEQUENCE header
    $contentDigest = Get-Hash -Data $IndirectDataContent -HashAlgorithmName $HashAlgorithmName

    $opusInfo = [System.Collections.Generic.List[byte[]]]::new()
    if ($Description) {
        $opusInfo.Add([NavxDer]::Element(0xA0, [NavxDer]::Element(0x80, [System.Text.Encoding]::BigEndianUnicode.GetBytes($Description))))
    }
    if ($DescriptionUrl) {
        $opusInfo.Add([NavxDer]::Element(0xA1, [NavxDer]::Element(0x80, [System.Text.Encoding]::ASCII.GetBytes($DescriptionUrl))))
    }

    $attributes = [byte[][]]@(
        [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.contentType), [NavxDer]::SetOf([byte[][]]@(, [NavxDer]::ObjectIdentifier($oids.spcIndirectData))))),
        [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.spcStatementType), [NavxDer]::SetOf([byte[][]]@(, [NavxDer]::Sequence([byte[][]]@(, [NavxDer]::ObjectIdentifier($oids.spcIndividualCodeSign))))))),
        [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.messageDigest), [NavxDer]::SetOf([byte[][]]@(, [NavxDer]::OctetString($contentDigest))))),
        [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.spcSpOpusInfo), [NavxDer]::SetOf([byte[][]]@(, [NavxDer]::Sequence($opusInfo.ToArray())))))
    )
    return , [NavxDer]::SetOf($attributes)
}

<#
    .SYNOPSIS
    Creates the DER encoded PKCS#7 SignedData structure, which is the Authenticode signature.
    .PARAMETER Certificates
    The certificates to include in the signature. The first certificate is the signing certificate.
#>
function New-SignedData {
    param(
        [byte[]] $IndirectDataContent,
        [byte[]] $SignedAttributes,
        [byte[]] $Signature,
        [System.Security.Cryptography.X509Certificates.X509Certificate2[]] $Certificates,
        [string] $DigestAlgorithmOid,
        [byte[]] $TimestampToken
    )

    $signingCertificate = $Certificates[0]
    $digestAlgorithm = [NavxDer]::AlgorithmIdentifier($DigestAlgorithmOid)

    # The serial number is returned with the least significant byte first
    $serialNumber = $signingCertificate.GetSerialNumber()
    [System.Array]::Reverse($serialNumber)
    $issuerAndSerialNumber = [NavxDer]::Sequence([byte[][]]@($signingCertificate.IssuerName.RawData, [NavxDer]::Integer($serialNumber)))

    # The authenticated attributes are signed as a SET OF, but stored with the context specific tag [0]
    $authenticatedAttributes = [byte[]]$SignedAttributes.Clone()
    $authenticatedAttributes[0] = 0xA0

    $signerInfo = [System.Collections.Generic.List[byte[]]]::new()
    $signerInfo.Add([NavxDer]::Integer(1))
    $signerInfo.Add($issuerAndSerialNumber)
    $signerInfo.Add($digestAlgorithm)
    $signerInfo.Add($authenticatedAttributes)
    $signerInfo.Add([NavxDer]::AlgorithmIdentifier($oids.rsaEncryption))
    $signerInfo.Add([NavxDer]::OctetString($Signature))
    if ($TimestampToken) {
        $timestampAttribute = [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.rfc3161CounterSign), [NavxDer]::SetOf([byte[][]]@(, $TimestampToken))))
        $signerInfo.Add([NavxDer]::SetOf(0xA1, [byte[][]]@(, $timestampAttribute)))
    }

    $contentInfo = [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.spcIndirectData), [NavxDer]::Element(0xA0, [NavxDer]::Element(0x30, $IndirectDataContent))))
    $signedData = [NavxDer]::Sequence([byte[][]]@(
            [NavxDer]::Integer(1),
            [NavxDer]::SetOf([byte[][]]@(, $digestAlgorithm)),
            $contentInfo,
            [NavxDer]::SetOf(0xA0, [byte[][]]@($Certificates | ForEach-Object { , $_.RawData })),
            [NavxDer]::SetOf([byte[][]]@(, [NavxDer]::Sequence($signerInfo.ToArray())))
        ))
    return , [NavxDer]::Sequence([byte[][]]@([NavxDer]::ObjectIdentifier($oids.signedData), [NavxDer]::Element(0xA0, $signedData)))
}

<#
    .SYNOPSIS
    Gets the certificates to include in the signature: the signing certificate followed by the intermediate certificates.
    .DESCRIPTION
    Intermediate certificates are taken from AdditionalCertificates or downloaded using the Authority Information Access extension of the certificates.
    Root certificates are not included, as these needs to be trusted by the system verifying the signature anyway.
#>
function Get-CertificateChain {
    param(
        [System.Security.Cryptography.X509Certificates.X509Certificate2] $SigningCertificate,
        [System.Security.Cryptography.X509Certificates.X509Certificate2[]] $AdditionalCertificates = @()
    )

    $certificates = [System.Collections.Generic.List[System.Security.Cryptography.X509Certificates.X509Certificate2]]::new()
    $certificates.Add($SigningCertificate)
    $chain = [System.Security.Cryptography.X509Certificates.X509Chain]::new()
    try {
        $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        $chain.ChainPolicy.VerificationFlags = [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::AllFlags
        foreach ($additionalCertificate in $AdditionalCertificates) {
            $chain.ChainPolicy.ExtraStore.Add($additionalCertificate) | Out-Null
        }
        # The result of building the chain is ignored. Whether the certificate is trusted is determined when the signature is verified.
        $chain.Build($SigningCertificate) | Out-Null
        foreach ($chainElement in $chain.ChainElements) {
            $certificate = $chainElement.Certificate
            $isSigningCertificate = $certificate.Thumbprint -eq $SigningCertificate.Thumbprint
            $isRootCertificate = [System.Linq.Enumerable]::SequenceEqual($certificate.SubjectName.RawData, $certificate.IssuerName.RawData)
            if (-not $isSigningCertificate -and -not $isRootCertificate) {
                $certificates.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($certificate.RawData))
            }
        }
    }
    finally {
        $chain.Dispose()
    }
    return , $certificates.ToArray()
}

<#
    .SYNOPSIS
    Gets an access token for an Azure resource.
    .PARAMETER Resource
    The Azure resource to get an access token for (ex. https://vault.azure.net).
#>
function Get-AzureAccessToken {
    param(
        [string] $Resource
    )

    if ($accessTokens.ContainsKey($Resource)) {
        return $accessTokens[$Resource]
    }

    if ($azureCredentials.AccessToken) {
        $token = $azureCredentials.AccessToken
    }
    elseif ($azureCredentials.ClientId -and $azureCredentials.ClientSecret -and $azureCredentials.TenantId) {
        Write-Host "Authenticating with Azure using clientId and clientSecret"
        $tokenRequest = @{
            "grant_type" = 'client_credentials'
            "client_id" = $azureCredentials.ClientId
            "client_secret" = $azureCredentials.ClientSecret
            "scope" = "$Resource/.default"
        }
        try {
            $token = (Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$([uri]::EscapeDataString($azureCredentials.TenantId))/oauth2/v2.0/token" -Body $tokenRequest -ContentType 'application/x-www-form-urlencoded').access_token
        }
        catch {
            throw "Unable to authenticate with Azure using clientId and clientSecret. Error was $($_.Exception.Message)"
        }
    }
    elseif (Get-Command -Name 'Get-AzAccessToken' -ErrorAction SilentlyContinue) {
        Write-Host "Authenticating with Azure using the current Azure PowerShell context"
        $token = (Get-AzAccessToken -ResourceUrl $Resource -WarningAction SilentlyContinue).Token
        if ($token -is [securestring]) {
            $token = [System.Net.NetworkCredential]::new('', $token).Password
        }
    }
    else {
        throw "Unable to authenticate with Azure. Please specify AccessToken, specify ClientId, ClientSecret and TenantId or connect to Azure using Connect-AzAccount."
    }
    if (-not $token) {
        throw "Unable to get an access token for $Resource"
    }
    if ($env:GITHUB_ACTIONS -eq 'true') {
        Write-Host "::add-mask::$token"
    }
    $accessTokens[$Resource] = $token
    return $token
}

<#
    .SYNOPSIS
    Converts the name of a service to a https URL and ensures that access tokens are only sent over https.
#>
function Get-ServiceUrl {
    param(
        [string] $NameOrUrl,
        [string] $UrlFormat
    )

    if ($NameOrUrl -notlike '*://*') {
        $NameOrUrl = $UrlFormat -f $NameOrUrl
    }
    if ($NameOrUrl -notlike 'https://*') {
        throw "$NameOrUrl is not a https URL"
    }
    return $NameOrUrl.TrimEnd('/')
}

<#
    .SYNOPSIS
    Signs a digest using the private key in a .pfx file.
    .OUTPUTS
    A hashtable with the signature and the certificates to include in the signature (signing certificate first).
#>
function Invoke-PfxSigning {
    param(
        [string] $PfxFile,
        [securestring] $PfxPassword,
        [byte[]] $Digest,
        [hashtable] $DigestAlgorithmInfo
    )

    if (-not $script:signingCertificates) {
        $pfxPath = (Resolve-Path -LiteralPath $PfxFile).ProviderPath
        $password = ''
        if ($PfxPassword) {
            $password = [System.Net.NetworkCredential]::new('', $PfxPassword).Password
        }
        # Avoid persisting the private key on disk (not supported on macOS)
        $keyStorageFlags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
        if ($IsMacOS) {
            $keyStorageFlags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::DefaultKeySet
        }
        $certificateLoader = 'System.Security.Cryptography.X509Certificates.X509CertificateLoader' -as [type]
        if ($certificateLoader) {
            $pfxCertificates = $certificateLoader::LoadPkcs12CollectionFromFile($pfxPath, $password, $keyStorageFlags)
        }
        else {
            $pfxCertificates = [System.Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
            $pfxCertificates.Import($pfxPath, $password, $keyStorageFlags)
        }
        $signingCertificate = $pfxCertificates | Where-Object { $_.HasPrivateKey } | Select-Object -First 1
        if (-not $signingCertificate) {
            throw "$PfxFile doesn't contain a certificate with a private key."
        }
        $additionalCertificates = @($pfxCertificates | Where-Object { -not $_.HasPrivateKey })
        $script:signingCertificates = Get-CertificateChain -SigningCertificate $signingCertificate -AdditionalCertificates $additionalCertificates
    }

    $privateKey = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($script:signingCertificates[0])
    if (-not $privateKey) {
        throw "The certificate in $PfxFile doesn't have an RSA private key. Only RSA certificates are supported."
    }
    try {
        $signature = $privateKey.SignHash($Digest, $DigestAlgorithmInfo.Name, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    }
    finally {
        $privateKey.Dispose()
    }
    return @{
        "Signature" = $signature
        "Certificates" = $script:signingCertificates
    }
}

<#
    .SYNOPSIS
    Signs a digest using the private key of a certificate in Azure Key Vault. The private key never leaves the Key Vault.
    .OUTPUTS
    A hashtable with the signature and the certificates to include in the signature (signing certificate first).
#>
function Invoke-KeyVaultSigning {
    param(
        [string] $KeyVaultName,
        [string] $CertificateName,
        [byte[]] $Digest,
        [hashtable] $DigestAlgorithmInfo
    )

    $keyVaultUrl = Get-ServiceUrl -NameOrUrl $KeyVaultName -UrlFormat 'https://{0}.vault.azure.net'
    $headers = @{ "Authorization" = "Bearer $(Get-AzureAccessToken -Resource 'https://vault.azure.net')" }

    if (-not $script:signingCertificates) {
        try {
            $certificateBundle = Invoke-RestMethod -Method Get -Uri "$keyVaultUrl/certificates/$([uri]::EscapeDataString($CertificateName))?api-version=7.4" -Headers $headers
        }
        catch {
            throw "Unable to get the certificate $CertificateName from the Key Vault $keyVaultUrl. Error was $($_.Exception.Message)"
        }
        # Only send the access token to the Key Vault, which the certificate was requested from
        $keyId = "$($certificateBundle.kid)".TrimEnd('/')
        if (-not $keyId.StartsWith("$keyVaultUrl/keys/", [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "The key of the certificate $CertificateName is not located in the Key Vault $keyVaultUrl"
        }
        $signingCertificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([System.Convert]::FromBase64String($certificateBundle.cer))
        $script:keyVaultKeyId = $keyId
        $script:signingCertificates = Get-CertificateChain -SigningCertificate $signingCertificate
    }

    $signRequest = @{
        "alg" = $DigestAlgorithmInfo.SignatureAlgorithm
        "value" = [System.Convert]::ToBase64String($Digest).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }
    try {
        $signResult = Invoke-RestMethod -Method Post -Uri "$($script:keyVaultKeyId)/sign?api-version=7.4" -Headers $headers -ContentType 'application/json' -Body ($signRequest | ConvertTo-Json)
    }
    catch {
        throw "Unable to sign using the certificate $CertificateName in the Key Vault $keyVaultUrl. Error was $($_.Exception.Message)"
    }
    $signatureValue = "$($signResult.value)".Replace('-', '+').Replace('_', '/')
    $signatureValue = $signatureValue.PadRight($signatureValue.Length + ((4 - ($signatureValue.Length % 4)) % 4), '=')
    return @{
        "Signature" = [System.Convert]::FromBase64String($signatureValue)
        "Certificates" = $script:signingCertificates
    }
}

<#
    .SYNOPSIS
    Signs a digest using a certificate profile in an Azure Trusted Signing (Artifact Signing) account.
    .DESCRIPTION
    The certificates used by Azure Trusted Signing are short-lived. The certificate chain is returned together with the signature.
    .OUTPUTS
    A hashtable with the signature and the certificates to include in the signature (signing certificate first).
#>
function Invoke-TrustedSigning {
    param(
        [string] $SigningEndpoint,
        [string] $SigningAccount,
        [string] $SigningCertificateProfile,
        [byte[]] $Digest,
        [hashtable] $DigestAlgorithmInfo
    )

    $apiVersion = '2024-06-15'
    $endpoint = Get-ServiceUrl -NameOrUrl $SigningEndpoint -UrlFormat 'https://{0}'
    $profileUrl = "$endpoint/codesigningaccounts/$([uri]::EscapeDataString($SigningAccount))/certificateprofiles/$([uri]::EscapeDataString($SigningCertificateProfile))"
    $headers = @{ "Authorization" = "Bearer $(Get-AzureAccessToken -Resource 'https://codesigning.azure.net')" }

    $signRequest = @{
        "signatureAlgorithm" = $DigestAlgorithmInfo.SignatureAlgorithm
        "digest" = [System.Convert]::ToBase64String($Digest)
    }
    try {
        $operation = Invoke-RestMethod -Method Post -Uri "$($profileUrl):sign?api-version=$apiVersion" -Headers $headers -ContentType 'application/json' -Body ($signRequest | ConvertTo-Json)
        # Signing is a long-running operation
        $timeout = [datetime]::UtcNow.AddMinutes(5)
        while ($operation.status -ne 'Succeeded') {
            if ($operation.status -notin 'InProgress', 'In Progress', 'NotStarted', 'Running') {
                throw "Signing operation $($operation.id) ended with status $($operation.status)"
            }
            if ([datetime]::UtcNow -gt $timeout) {
                throw "Signing operation $($operation.id) timed out"
            }
            Start-Sleep -Milliseconds 500
            $operation = Invoke-RestMethod -Method Get -Uri "$profileUrl/sign/$([uri]::EscapeDataString($operation.id))?api-version=$apiVersion" -Headers $headers
        }
    }
    catch {
        throw "Unable to sign using the certificate profile $SigningCertificateProfile in the trusted signing account $SigningAccount. Error was $($_.Exception.Message)"
    }

    # The signing certificate is returned as a base64 encoded PKCS#7 certificate chain
    $certificateChain = [System.Convert]::FromBase64String($operation.result.signingCertificate)
    try {
        $certificateChain = [System.Convert]::FromBase64String(([System.Text.Encoding]::ASCII.GetString($certificateChain) -replace '-----[^-]+-----' -replace '\s'))
    }
    catch [System.FormatException] {
        Write-Verbose "The certificate chain is not base64 encoded"
    }
    $pkcs7 = [System.Security.Cryptography.Pkcs.SignedCms]::new()
    $pkcs7.Decode($certificateChain)
    $certificates = @($pkcs7.Certificates)
    $signature = [System.Convert]::FromBase64String($operation.result.signature)

    # The signing certificate is the certificate, which can verify the signature
    $signingCertificate = $null
    foreach ($certificate in $certificates) {
        $publicKey = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($certificate)
        if ($publicKey) {
            try {
                if ($publicKey.VerifyHash($Digest, $signature, $DigestAlgorithmInfo.Name, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)) {
                    $signingCertificate = $certificate
                    break
                }
            }
            finally {
                $publicKey.Dispose()
            }
        }
    }
    if (-not $signingCertificate) {
        throw "The trusted signing account $SigningAccount didn't return a signing certificate matching the signature"
    }
    return @{
        "Signature" = $signature
        "Certificates" = Get-CertificateChain -SigningCertificate $signingCertificate -AdditionalCertificates $certificates
    }
}

<#
    .SYNOPSIS
    Gets a RFC 3161 timestamp token for a signature.
    .OUTPUTS
    The DER encoded timestamp token.
#>
function Get-TimestampToken {
    param(
        [byte[]] $Signature,
        [System.Security.Cryptography.HashAlgorithmName] $HashAlgorithmName,
        [string] $TimestampService
    )

    $signatureDigest = Get-Hash -Data $Signature -HashAlgorithmName $HashAlgorithmName
    $nonce = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(8)
    $nonce[0] = $nonce[0] -band 0x7F
    $timestampRequest = [System.Security.Cryptography.Pkcs.Rfc3161TimestampRequest]::CreateFromHash($signatureDigest, $HashAlgorithmName, $null, $nonce, $true, $null)
    $attempts = 3
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        try {
            $response = Invoke-WebRequest -Method Post -Uri $TimestampService -Body $timestampRequest.Encode() -ContentType 'application/timestamp-query'
            $bytesConsumed = 0
            # ProcessResponse validates that the timestamp token matches the request
            $timestampToken = $timestampRequest.ProcessResponse([byte[]]$response.Content, [ref] $bytesConsumed)
            return , $timestampToken.AsSignedCms().Encode()
        }
        catch {
            if ($attempt -eq $attempts) {
                throw "Unable to get a timestamp from $TimestampService. Error was $($_.Exception.Message)"
            }
            Write-Host "::Warning::Unable to get a timestamp from $TimestampService (attempt $attempt of $attempts). Error was $($_.Exception.Message)"
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

$files = @(Get-ChildItem -Path $FilesToSign -File | Select-Object -ExpandProperty FullName)
if ($files.Count -eq 0) {
    throw "No files to sign were found in $($FilesToSign -join ', ')"
}
$digestAlgorithmInfo = $digestAlgorithms[$DigestAlgorithm.ToLowerInvariant()]

foreach ($file in $files) {
    Write-Host "Signing $file"
    $navxFileInfo = Get-NavxFileInfo -Path $file -HashAlgorithmName $digestAlgorithmInfo.Name
    $indirectDataContent = New-SpcIndirectDataContent -FileDigest $navxFileInfo.Digest -DigestAlgorithmOid $digestAlgorithmInfo.Oid
    $signedAttributes = New-SignedAttributes -IndirectDataContent $indirectDataContent -HashAlgorithmName $digestAlgorithmInfo.Name -Description $Description -DescriptionUrl $DescriptionUrl
    $signedAttributesDigest = Get-Hash -Data $signedAttributes -HashAlgorithmName $digestAlgorithmInfo.Name

    switch ($PSCmdlet.ParameterSetName) {
        'Pfx' { $signResult = Invoke-PfxSigning -PfxFile $PfxFile -PfxPassword $PfxPassword -Digest $signedAttributesDigest -DigestAlgorithmInfo $digestAlgorithmInfo }
        'TrustedSigning' { $signResult = Invoke-TrustedSigning -SigningEndpoint $SigningEndpoint -SigningAccount $SigningAccount -SigningCertificateProfile $SigningCertificateProfile -Digest $signedAttributesDigest -DigestAlgorithmInfo $digestAlgorithmInfo }
        default { $signResult = Invoke-KeyVaultSigning -KeyVaultName $KeyVaultName -CertificateName $CertificateName -Digest $signedAttributesDigest -DigestAlgorithmInfo $digestAlgorithmInfo }
    }

    # Make sure that the signature can be verified using the signing certificate, before modifying the file
    $publicKey = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($signResult.Certificates[0])
    if (-not $publicKey) {
        throw "The signing certificate $($signResult.Certificates[0].Subject) is not an RSA certificate. Only RSA certificates are supported."
    }
    try {
        if (-not $publicKey.VerifyHash($signedAttributesDigest, $signResult.Signature, $digestAlgorithmInfo.Name, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)) {
            throw "The signature doesn't match the signing certificate $($signResult.Certificates[0].Subject)"
        }
    }
    finally {
        $publicKey.Dispose()
    }

    $timestampToken = $null
    if ($TimestampService) {
        $timestampToken = Get-TimestampToken -Signature $signResult.Signature -HashAlgorithmName $digestAlgorithmInfo.Name -TimestampService $TimestampService
    }
    else {
        Write-Host "::Warning::No timestamp service specified. The signature of $file will not be valid after the signing certificate has expired."
    }

    $signedData = New-SignedData -IndirectDataContent $indirectDataContent -SignedAttributes $signedAttributes -Signature $signResult.Signature -Certificates $signResult.Certificates -DigestAlgorithmOid $digestAlgorithmInfo.Oid -TimestampToken $timestampToken
    Set-NavxSignature -Path $file -SignatureOffset $navxFileInfo.SignatureOffset -SignedData $signedData
    if ($navxFileInfo.IsSigned) {
        Write-Host "Replaced the existing signature of $file (signed with $($signResult.Certificates[0].Subject))"
    }
    else {
        Write-Host "Signed $file (signed with $($signResult.Certificates[0].Subject))"
    }
}
