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
            function Remove-BcCompilerFolder {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'compilerFolder', Justification = 'Mock parameter matches the BCH command.')]
                param($compilerFolder)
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
            $script:previousCleanCompilerFolder = $env:_ALGoCleanCompilerFolder
            $env:_ALGoBuildId = [guid]::NewGuid().ToString('N')
            $env:_ALGoCleanCompilerFolder = $null
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'bcContainerHelperConfig', Justification = 'Used by the extracted cleanup action and test cases.')]
            $bcContainerHelperConfig = @{ hostHelperFolder = (Join-Path $TestDrive ([guid]::NewGuid().ToString())) }
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'project', Justification = 'Used by the extracted cleanup action.')]
            $project = '.'
            Mock DownloadAndImportBcContainerHelper {}
            Mock Remove-BcContainer {}
            Mock Remove-BcCompilerFolder { Remove-Item -LiteralPath $compilerFolder -Recurse -Force }
            Mock Write-Host {}
            Mock OutputWarning {}
        }

        AfterEach {
            $env:_ALGoBuildId = $script:previousBuildId
            $env:_ALGoCleanCompilerFolder = $script:previousCleanCompilerFolder
        }

        It 'Skips without generating an identity or downloading BCH when the build never started' {
            $env:_ALGoBuildId = $null
            & $cleanup
            Should -Invoke DownloadAndImportBcContainerHelper -Times 0
            Should -Invoke Remove-BcContainer -Times 0
            Should -Invoke Remove-BcCompilerFolder -Times 0
            Should -Invoke Write-Host -Times 1 -ParameterFilter { $Object -like '*Skipping container cleanup*' }
            $env:_ALGoBuildId | Should -BeNullOrEmpty
        }

        It 'Targets the persisted job identity rather than reconstructing a project/run name' {
            & $cleanup
            Should -Invoke Remove-BcContainer -Times 1 -Exactly -ParameterFilter {
                $containerName -ceq (GetContainerName)
            }
        }

        It 'Warns about container cleanup failures without failing the job' {
            Mock Remove-BcContainer { throw 'Docker unavailable' }
            { & $cleanup } | Should -Not -Throw
            Should -Invoke OutputWarning -Times 1 -ParameterFilter {
                $message -eq 'Container cleanup failed: Docker unavailable'
            }
        }

        It 'Removes only the compiler folder derived from this job identity when cleanup is enabled' {
            $env:_ALGoCleanCompilerFolder = 'true'
            $expected = Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\$(GetContainerName)compiler"
            $otherFolder = Join-Path $bcContainerHelperConfig.hostHelperFolder 'compiler\another-job'
            New-Item -Path $expected, $otherFolder -ItemType Directory -Force | Out-Null
            & $cleanup
            $expected | Should -Not -Exist
            $otherFolder | Should -Exist
            Should -Invoke Remove-BcCompilerFolder -Times 1 -Exactly -ParameterFilter {
                $compilerFolder -ceq $expected
            }
        }

        It 'Does not remove a compiler folder when cleanup is not enabled (<Flag>)' -TestCases @(
            @{ Flag = $null }
            @{ Flag = 'false' }
        ) {
            param($Flag)
            $env:_ALGoCleanCompilerFolder = $Flag
            $existing = Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\$(GetContainerName)compiler"
            New-Item -Path $existing -ItemType Directory -Force | Out-Null
            & $cleanup
            $existing | Should -Exist
            Should -Invoke Remove-BcCompilerFolder -Times 0
        }

        It 'Cleans the compiler folder even if container removal fails' {
            $env:_ALGoCleanCompilerFolder = 'true'
            $expected = Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\$(GetContainerName)compiler"
            New-Item -Path $expected -ItemType Directory -Force | Out-Null
            Mock Remove-BcContainer { throw 'Docker unavailable' }
            { & $cleanup } | Should -Not -Throw
            $expected | Should -Not -Exist
            Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -eq 'Container cleanup failed: Docker unavailable' }
        }

        It 'Skips an already removed compiler folder' {
            $env:_ALGoCleanCompilerFolder = 'true'
            & $cleanup
            Should -Invoke Remove-BcCompilerFolder -Times 0
        }

        It 'Reports compiler cleanup failure without failing the job or hiding a container failure' {
            $env:_ALGoCleanCompilerFolder = 'true'
            $expected = Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\$(GetContainerName)compiler"
            New-Item -Path $expected -ItemType Directory -Force | Out-Null
            Mock Remove-BcContainer { throw 'Docker unavailable' }
            Mock Remove-BcCompilerFolder { throw 'folder locked' }
            { & $cleanup } | Should -Not -Throw
            Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like '*folder locked*' }
            Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -eq 'Container cleanup failed: Docker unavailable' }
        }
    }

}
