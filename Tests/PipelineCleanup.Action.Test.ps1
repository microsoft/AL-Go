Get-Module TestActionsHelper | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'TestActionsHelper.psm1')
$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Describe "PipelineCleanup Action Tests" {
    BeforeAll {
        $actionName = "PipelineCleanup"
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

    Context 'Job-specific cleanup' {
        BeforeAll {
            . (Join-Path $scriptRoot '..\AL-Go-Helper.ps1' -Resolve)
            function Remove-BcContainer {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'containerName', Justification = 'Mock parameter matches the BCH command.')]
                param($containerName)
            }
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref] $tokens, [ref] $parseErrors)
            $parseErrors | Should -BeNullOrEmpty
            $cleanupTry = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] }
            $cleanupCode = $cleanupTry.Extent.Text
            $cleanupCode = $cleanupCode.Replace($cleanupTry.Body.Statements[0].Extent.Text, '')
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'cleanup', Justification = 'Pester fixture used in later tests.')]
            $cleanup = [scriptblock]::Create($cleanupCode)
        }

        BeforeEach {
            $script:previousBuildId = $env:_ALGoBuildId
            $env:_ALGoBuildId = [guid]::NewGuid().ToString('N')
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'project', Justification = 'Used by the extracted cleanup action.')]
            $project = '.'
            Mock DownloadAndImportBcContainerHelper {}
            Mock Remove-BcContainer {}
            Mock Write-Host {}
        }

        AfterEach {
            $env:_ALGoBuildId = $script:previousBuildId
        }

        It 'Skips without generating an identity or downloading BCH when the build never started' {
            $env:_ALGoBuildId = $null
            & $cleanup
            Should -Invoke DownloadAndImportBcContainerHelper -Times 0
            Should -Invoke Remove-BcContainer -Times 0
            Should -Invoke Write-Host -Times 1 -ParameterFilter { $Object -like '*Skipping container cleanup*' }
            $env:_ALGoBuildId | Should -BeNullOrEmpty
        }

        It 'Targets the persisted job identity rather than reconstructing a project/run name' {
            & $cleanup
            Should -Invoke Remove-BcContainer -Times 1 -Exactly -ParameterFilter {
                $containerName -ceq (GetContainerName)
            }
        }

        It 'Logs cleanup failures without warning annotations or failing the job' {
            Mock Remove-BcContainer { throw 'Docker unavailable' }
            { & $cleanup } | Should -Not -Throw
            Should -Invoke Write-Host -Times 1 -ParameterFilter {
                $Object -eq 'Pipeline Cleanup failed: Docker unavailable'
            }
        }
    }

}
