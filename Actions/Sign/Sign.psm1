<#
    .SYNOPSIS
    Checks whether nuget.org is added as a nuget source.
#>
function AssertNugetSourceIsAdded() {
    $nugetSource = "https://api.nuget.org/v3/index.json"
    $nugetSourceExists = dotnet nuget list source | Select-String -Pattern $nugetSource
    if (-not $nugetSourceExists) {
        throw "Nuget source $nugetSource is not added. Please add the source using 'dotnet nuget add source $nugetSource' or add another source with nuget.org as an upstream source."
    }
}

<#
    .SYNOPSIS
    Installs the dotnet signing tool.
    .DESCRIPTION
    Installs the dotnet signing tool.
#>
function Install-SigningTool() {
    . (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)

    # Create folder in temp directory with a unique name
    $tempFolder = Join-Path -Path (GetTemporaryPath) "SigningTool-$(Get-Random)"

    # Get version of the signing tool
    $version = GetPackageVersion -PackageName "sign"

    # Install the signing tool in the temp folder
    Write-Host "Installing signing tool version $version in $tempFolder"
    New-Item -ItemType Directory -Path $tempFolder | Out-Null
    dotnet tool install sign --version $version --tool-path $tempFolder | Out-Host

    # Return the path to the signing tool
    $signingTool = Join-Path -Path $tempFolder "sign.exe"
    if (-not (Test-Path -Path $signingTool)) {
        # Check if nuget.org is added as a nuget source
        AssertNugetSourceIsAdded

        # If the tool is not found, throw an error
        throw "Failed to install signing tool. If you are using a self-hosted runner please make sure you've followed all the steps described in https://aka.ms/algosettings#runs-on."
    }
    return $signingTool
}

<#
    .SYNOPSIS
    Checks whether the current platform is Windows.
#>
function Test-IsWindowsPlatform() {
    # $IsWindows is not defined in Windows PowerShell, which only runs on Windows
    return ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
}

<#
    .SYNOPSIS
    Signs files using SignNavxApp.ps1.
    .DESCRIPTION
    Signs files using SignNavxApp.ps1, which doesn't depend on any signing tools and is used on platforms where the dotnet signing tool isn't supported.
    .PARAMETER Parameters
    The parameters for SignNavxApp.ps1.
#>
function Invoke-SignNavxApp() {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable] $Parameters
    )

    & (Join-Path -Path $PSScriptRoot -ChildPath "SignNavxApp.ps1" -Resolve) @Parameters
}

<#
    .SYNOPSIS
    Signs files in a given path using a certificate from Azure Key Vault.
    .DESCRIPTION
    Signs files in a given path using a certificate from Azure Key Vault.
    Connection to the Azure Key Vault can be done using a service principal or a managed identity.
    On Windows, the files are signed using the dotnet signing tool. The dotnet signing tool only supports Windows, on other platforms the files are signed using SignNavxApp.ps1.
    .PARAMETER KeyVaultName
    The name of the Azure Key Vault where the certificate is stored.
    .PARAMETER CertificateName
    The name of the certificate in the Azure Key Vault.
    .PARAMETER ClientId
    [Optional] The client ID of the service principal used to authenticate with Azure Key Vault. If not specified, managed identity will be used.
    .PARAMETER ClientSecret
    [Optional] The client secret of the service principal used to authenticate with Azure Key Vault. If not specified, managed identity will be used.
    .PARAMETER TenantId
    [Optional] The tenant ID of the service principal used to authenticate with Azure Key Vault. If not specified, managed identity will be used.
    .PARAMETER FilesToSign
    The path to the file(s) to be signed. Supports wildcards.
    .PARAMETER Description
    The description to be included in the signature.
    .PARAMETER DescriptionUrl
    The URL to be included in the signature.
    .PARAMETER TimestampService
    The URL of the timestamp server.
    .PARAMETER DigestAlgorithm
    The digest algorithm to use for signing and timestamping.
    .PARAMETER Verbosity
    The verbosity level of the dotnet signing tool (not used on other platforms than Windows).
    .EXAMPLE
    Invoke-SigningTool -KeyVaultName "my-key-vault" -CertificateName "my-certificatename" -ClientId "my-client-id" -ClientSecret "my-client-secret" -TenantId "my-tenant-id" `
                    -FilesToSign "C:\path\to\files\*.app" -Description "Signed with AL-Go for GitHub" -DescriptionUrl "github.com/myorg/myrepo"
    .EXAMPLE
    Invoke-SigningTool -KeyVaultName "my-key-vault" -CertificateName "my-certificatename" -FilesToSign "C:\path\to\files\*.app" -Description "Signed with AL-Go for GitHub" -DescriptionUrl "github.com/myorg/myrepo"
#>
function Invoke-SigningTool() {
    param(
        [Parameter(Mandatory = $true, ParameterSetName="KeyVaultSigning")]
        [string] $KeyVaultName,
        [Parameter(Mandatory = $true, ParameterSetName="KeyVaultSigning")]
        [string] $CertificateName,
        [Parameter(Mandatory = $false, ParameterSetName="KeyVaultSigning")]
        [string] $ClientId,
        [Parameter(Mandatory = $false, ParameterSetName="KeyVaultSigning")]
        [string] $ClientSecret,
        [Parameter(Mandatory = $false, ParameterSetName="KeyVaultSigning")]
        [string] $TenantId,
        [Parameter(Mandatory = $true, ParameterSetName="TrustedSigning")]
        [string] $SigningEndpoint,
        [Parameter(Mandatory = $true, ParameterSetName="TrustedSigning")]
        [string] $SigningAccount,
        [Parameter(Mandatory = $true, ParameterSetName="TrustedSigning")]
        [string] $SigningCertificateProfile,
        [Parameter(Mandatory = $true)]
        [string] $FilesToSign,
        [Parameter(Mandatory = $true)]
        [string] $Description,
        [Parameter(Mandatory = $true)]
        [string] $DescriptionUrl,
        [Parameter(Mandatory = $false)]
        [string] $TimestampService = "http://timestamp.digicert.com",
        [Parameter(Mandatory = $false)]
        [string] $DigestAlgorithm = "sha256",
        [Parameter(Mandatory = $false)]
        [string] $Verbosity = "Information"
    )

    if (-not (Test-IsWindowsPlatform)) {
        # The dotnet signing tool only supports Windows. On other platforms, the files are signed using SignNavxApp.ps1
        $signNavxAppParams = @{
            "FilesToSign" = $FilesToSign
            "Description" = $Description
            "DescriptionUrl" = $DescriptionUrl
            "TimestampService" = $TimestampService
            "DigestAlgorithm" = $DigestAlgorithm
        }
        if ($PsCmdlet.ParameterSetName -eq "TrustedSigning") {
            Write-Host "Invoking SignNavxApp using trusted signing"
            $signNavxAppParams += @{
                "SigningEndpoint" = $SigningEndpoint
                "SigningAccount" = $SigningAccount
                "SigningCertificateProfile" = $SigningCertificateProfile
            }
        }
        else {
            $signNavxAppParams += @{
                "KeyVaultName" = $KeyVaultName
                "CertificateName" = $CertificateName
            }
            if ($ClientId -and $ClientSecret -and $TenantId) {
                Write-Host "Invoking SignNavxApp using clientId/clientSecret"
                $signNavxAppParams += @{
                    "ClientId" = $ClientId
                    "ClientSecret" = $ClientSecret
                    "TenantId" = $TenantId
                }
            }
            else {
                Write-Host "Invoking SignNavxApp using the current Azure context"
            }
        }
        Invoke-SignNavxApp -Parameters $signNavxAppParams
        return
    }

    $signingToolExe = Install-SigningTool

    # Sign files
    if ($PsCmdlet.ParameterSetName -eq "TrustedSigning") {
        Write-Host "Invoking signing tool using trusted signing"
        . $signingToolExe code artifact-signing `
            --artifact-signing-endpoint $SigningEndpoint `
            --artifact-signing-account $SigningAccount `
            --artifact-signing-certificate-profile $SigningCertificateProfile `
            --description $Description `
            --description-url $DescriptionUrl `
            --file-digest $DigestAlgorithm `
            --timestamp-digest $DigestAlgorithm `
            --timestamp-url $TimestampService `
            --verbosity $Verbosity `
            $FilesToSign
    }
    else {
        if ($ClientId -and $ClientSecret -and $TenantId) {
            Write-Host "Invoking signing tool using clientId/clientSecret"
            . $signingToolExe code azure-key-vault `
                --azure-key-vault-url "https://$KeyVaultName.vault.azure.net/" `
                --azure-key-vault-certificate $CertificateName `
                --azure-key-vault-client-id $ClientId `
                --azure-key-vault-client-secret $ClientSecret `
                --azure-key-vault-tenant-id $TenantId `
                --description $Description `
                --description-url $DescriptionUrl `
                --file-digest $DigestAlgorithm `
                --timestamp-digest $DigestAlgorithm `
                --timestamp-url $TimestampService `
                --verbosity $Verbosity `
                $FilesToSign
        }
        else {
            Write-Host "Invoking signing tool using managed identity"
            . $signingToolExe code azure-key-vault `
                --azure-key-vault-url "https://$KeyVaultName.vault.azure.net/" `
                --azure-key-vault-certificate $CertificateName `
                --azure-key-vault-managed-identity $true `
                --description $Description `
                --description-url $DescriptionUrl `
                --file-digest $DigestAlgorithm `
                --timestamp-digest $DigestAlgorithm `
                --timestamp-url $TimestampService `
                --verbosity $Verbosity `
                $FilesToSign
        }
    }

    $signingExitCode = $LASTEXITCODE
    Write-Host "Signing tool exited with code $signingExitCode."
}

Export-ModuleMember -Function Invoke-SigningTool
