Get-Module TestActionsHelper | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'TestActionsHelper.psm1')
$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Describe "Sign Action Tests" {
    BeforeAll {
        $actionName = "Sign"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        $scriptName = "$actionName.ps1"
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'scriptPath', Justification = 'False positive.')]
        $scriptPath = Join-Path $scriptRoot $scriptName
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'actionScript', Justification = 'False positive.')]
        $actionScript = GetActionScript -scriptRoot $scriptRoot -scriptName $scriptName
    }

    It 'Compile Action' {
        Invoke-Expression $actionScript
    }

    It 'Test action.yaml matches script' {
        $outputs = [ordered]@{
        }
        YamlTest -scriptRoot $scriptRoot -actionName $actionName -actionScript $actionScript -outputs $outputs
    }

    # Call action

}

Describe "Sign module" {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '../Actions/Sign/Sign.psm1') -Force -DisableNameChecking

        # Fake signing tool, which saves the arguments it is invoked with
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'signingToolArgumentsFile', Justification = 'False positive.')]
        $signingToolArgumentsFile = Join-Path $TestDrive 'signingToolArguments.txt'
        $fakeSigningTool = Join-Path $TestDrive 'sign.ps1'
        Set-Content -Path $fakeSigningTool -Value "Set-Content -Path '$signingToolArgumentsFile' -Value `$args"
    }

    BeforeEach {
        Mock Write-Host {} -ModuleName Sign
        Mock Install-SigningTool { return $fakeSigningTool } -ModuleName Sign
        Mock Invoke-SignNavxApp {} -ModuleName Sign
    }

    AfterAll {
        Remove-Module Sign -Force -ErrorAction SilentlyContinue
    }

    It 'Uses SignNavxApp on other platforms than Windows (<name>)' -TestCases @(
        @{
            "name" = 'Azure Key Vault using clientId and clientSecret'
            "signingParameters" = @{ "KeyVaultName" = 'my-vault'; "CertificateName" = 'my-certificate'; "ClientId" = 'my-client-id'; "ClientSecret" = 'my-client-secret'; "TenantId" = 'my-tenant-id' }
            "expectedParameters" = @{ "KeyVaultName" = 'my-vault'; "CertificateName" = 'my-certificate'; "ClientId" = 'my-client-id'; "ClientSecret" = 'my-client-secret'; "TenantId" = 'my-tenant-id' }
        }
        @{
            "name" = 'Azure Key Vault using the current Azure context'
            "signingParameters" = @{ "KeyVaultName" = 'my-vault'; "CertificateName" = 'my-certificate'; "ClientId" = 'my-client-id'; "TenantId" = 'my-tenant-id' }
            "expectedParameters" = @{ "KeyVaultName" = 'my-vault'; "CertificateName" = 'my-certificate' }
        }
        @{
            "name" = 'Azure Trusted Signing'
            "signingParameters" = @{ "SigningEndpoint" = 'https://weu.codesigning.azure.net'; "SigningAccount" = 'my-account'; "SigningCertificateProfile" = 'my-profile' }
            "expectedParameters" = @{ "SigningEndpoint" = 'https://weu.codesigning.azure.net'; "SigningAccount" = 'my-account'; "SigningCertificateProfile" = 'my-profile' }
        }
    ) {
        param($signingParameters, $expectedParameters)
        Mock Test-IsWindowsPlatform { return $false } -ModuleName Sign
        $expectedParameters += @{ "FilesToSign" = 'project/.buildartifacts/Apps/*.app'; "Description" = 'Signed with AL-Go for GitHub'; "DescriptionUrl" = 'https://github.com/org/repo'; "TimestampService" = 'http://timestamp.digicert.com'; "DigestAlgorithm" = 'SHA256' }

        Invoke-SigningTool @signingParameters -FilesToSign 'project/.buildartifacts/Apps/*.app' -Description 'Signed with AL-Go for GitHub' -DescriptionUrl 'https://github.com/org/repo' -DigestAlgorithm 'SHA256' -Verbosity 'Information'

        Should -Invoke Install-SigningTool -ModuleName Sign -Times 0 -Exactly
        Should -Invoke Invoke-SignNavxApp -ModuleName Sign -Times 1 -Exactly -ParameterFilter {
            (($Parameters.Keys | Sort-Object | ForEach-Object { "$_=$($Parameters[$_])" }) -join ';') -eq (($expectedParameters.Keys | Sort-Object | ForEach-Object { "$_=$($expectedParameters[$_])" }) -join ';')
        }
    }

    It 'Uses the dotnet signing tool on Windows' {
        Mock Test-IsWindowsPlatform { return $true } -ModuleName Sign

        Invoke-SigningTool -KeyVaultName 'my-vault' -CertificateName 'my-certificate' -ClientId 'my-client-id' -ClientSecret 'my-client-secret' -TenantId 'my-tenant-id' `
            -FilesToSign 'project/.buildartifacts/Apps/*.app' -Description 'Signed with AL-Go for GitHub' -DescriptionUrl 'https://github.com/org/repo'

        Should -Invoke Invoke-SignNavxApp -ModuleName Sign -Times 0 -Exactly
        $signingToolArguments = @(Get-Content -Path $signingToolArgumentsFile)
        $signingToolArguments[0..1] | Should -Be @('code', 'azure-key-vault')
        $signingToolArguments | Should -Contain 'https://my-vault.vault.azure.net/'
        $signingToolArguments | Should -Contain 'project/.buildartifacts/Apps/*.app'
    }
}
