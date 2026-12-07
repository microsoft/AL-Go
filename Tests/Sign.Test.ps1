[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Test case parameters are used inside Pester assertion scriptblocks')]
param()

Get-Module TestActionsHelper | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'TestActionsHelper.psm1')
$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot '..\Actions\Sign\Sign.psm1') -Force -DisableNameChecking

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

InModuleScope Sign {
    $signingTestCases = @(
        @{
            Name = 'Trusted Signing'
            SigningParameters = @{
                SigningEndpoint = 'https://example.com'
                SigningAccount = 'test-account'
                SigningCertificateProfile = 'test-profile'
            }
        },
        @{
            Name = 'Key Vault client secret'
            SigningParameters = @{
                KeyVaultName = 'test-vault'
                CertificateName = 'test-certificate'
                ClientId = 'test-client'
                ClientSecret = 'test-secret'
                TenantId = 'test-tenant'
            }
        },
        @{
            Name = 'Key Vault managed identity'
            SigningParameters = @{
                KeyVaultName = 'test-vault'
                CertificateName = 'test-certificate'
            }
        }
    )

    Describe 'Signing tool exit status' {
        BeforeEach {
            $script:signingExitCode = 0
            Mock Write-Host {}
            Mock Install-SigningTool {
                return {
                    # Exercise native exit codes without installing the signer or contacting Azure.
                    $PSNativeCommandUseErrorActionPreference = $false
                    & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command "exit $script:signingExitCode"
                }
            }
        }

        It 'Logs a nonzero native exit code without throwing for <Name>' -TestCases $signingTestCases {
            param($Name, $SigningParameters)

            $script:signingExitCode = 23

            {
                Invoke-SigningTool @SigningParameters -FilesToSign '*.app' -Description $Name -DescriptionUrl 'https://example.com'
            } | Should -Not -Throw

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
                $Object -eq 'Signing tool exited with code 23.'
            }
        }

        It 'Logs a zero native exit code for <Name>' -TestCases $signingTestCases {
            param($Name, $SigningParameters)

            {
                Invoke-SigningTool @SigningParameters -FilesToSign '*.app' -Description $Name -DescriptionUrl 'https://example.com'
            } | Should -Not -Throw

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
                $Object -eq 'Signing tool exited with code 0.'
            }
        }
    }
}
