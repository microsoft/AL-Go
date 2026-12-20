[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock parameters match BCH signatures.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester fixtures are used by later blocks and extracted action scriptblocks.')]
param()

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Describe 'Build resource lifecycle wiring' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\Actions\AL-Go-Helper.ps1' -Resolve)
        $tokens = $null
        $parseErrors = $null
        $compileAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot '..\Actions\CompileApps\Compile.ps1'), [ref] $tokens, [ref] $parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $pipelineAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot '..\Actions\RunPipeline\RunPipeline.ps1'), [ref] $tokens, [ref] $parseErrors)
        $parseErrors | Should -BeNullOrEmpty
    }

    It 'Initializes the job identity inside either build action before invoking BCH' {
        foreach ($ast in @($compileAst, $pipelineAst)) {
            $initialize = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Initialize-BuildResources'
                }, $true)
            $initialize | Should -Not -BeNullOrEmpty
            $resourceCreation = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -in @('New-BcCompilerFolder', 'Run-AlPipeline')
                }, $true)
            $initialize.Extent.StartOffset | Should -BeLessThan $resourceCreation.Extent.StartOffset
        }
    }

    Context 'Pipeline staging folder cleanup' {
        BeforeAll {
            function docker {}
            function Test-BcContainer { param($containerName) }
            $outerTry = $pipelineAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] }
            $initializeCode = ($pipelineAst.EndBlock.Statements | Where-Object {
                    $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    $_.Left.Extent.Text -in @('$containerBaseFolder', '$containerBaseFolderCreated', '$projectPath')
                }).Extent.Text -join [Environment]::NewLine
            $statements = @($outerTry.Body.Statements)
            $start = @($statements | Where-Object { $_.Extent.Text -like 'if ($bcContainerHelperConfig.useVolumes*' })[0]
            $end = @($statements | Where-Object { $_.Extent.Text -like '$projectPath = Join-Path*' })[0]
            $createCode = ($statements | Where-Object {
                    $_.Extent.StartOffset -ge $start.Extent.StartOffset -and
                    $_.Extent.EndOffset -le $end.Extent.EndOffset
                }).Extent.Text -join [Environment]::NewLine
            $setLocationCode = @($statements | Where-Object { $_.Extent.Text -eq 'Set-Location $projectPath' })[0].Extent.Text
            $stagingLifecycle = [scriptblock]::Create("$initializeCode`ntry { $createCode`n$setLocationCode } finally $($outerTry.Finally.Extent.Text)")
        }

        BeforeEach {
            $testRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            $volumeRoot = Join-Path $testRoot 'hostHelperFolder'
            $workspace = Join-Path $testRoot 'workspace'
            $containerName = 'bctestjob123456'
            $stagingFolder = Join-Path $volumeRoot $containerName
            $otherJobFolder = Join-Path $volumeRoot 'another-job'
            $project = 'ProjectA'
            $baseFolder = $workspace
            $bcContainerHelperConfig = @{ useVolumes = $true; hostHelperFolder = 'HostHelperFolder' }
            New-Item -Path (Join-Path $workspace 'ProjectA'), (Join-Path $workspace 'ProjectB'), $otherJobFolder -ItemType Directory -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $workspace 'ProjectA\app.al') -Value 'source A' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $workspace 'ProjectB\app.al') -Value 'source B' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $otherJobFolder 'active.txt') -Value 'another job' -Encoding UTF8
            $previousWorkspace = $env:GITHUB_WORKSPACE
            $env:GITHUB_WORKSPACE = $workspace
            Push-Location $workspace
            Mock docker { "'hostHelperFolder': '$volumeRoot'" }
            Mock Test-BcContainer { $false }
            Mock Write-Host {}
            Mock OutputWarning {}
        }

        AfterEach {
            Pop-Location
            $env:GITHUB_WORKSPACE = $previousWorkspace
        }

        It 'Removes the complete staging folder without touching the workspace or another job' {
            & $stagingLifecycle
            $stagingFolder | Should -Not -Exist
            (Join-Path $workspace 'ProjectA\app.al') | Should -Exist
            (Join-Path $workspace 'ProjectB\app.al') | Should -Exist
            (Join-Path $otherJobFolder 'active.txt') | Should -Exist
            (Get-Location).Path | Should -Be $workspace
            Should -Invoke OutputWarning -Times 0
        }

        It 'Removes a partial staging copy before the project path has been assigned' {
            Mock Copy-Item {
                Set-Content -LiteralPath (Join-Path $Destination 'partial.txt') -Value 'partial copy' -Encoding UTF8
                throw 'workspace copy failed'
            }
            { & $stagingLifecycle } | Should -Throw '*workspace copy failed*'
            $stagingFolder | Should -Not -Exist
            (Join-Path $otherJobFolder 'active.txt') | Should -Exist
        }

        It 'Does not replace or clean a pre-existing staging folder' {
            New-Item -Path $stagingFolder -ItemType Directory | Out-Null
            $existingFile = Join-Path $stagingFolder 'existing.txt'
            Set-Content -LiteralPath $existingFile -Value 'existing data' -Encoding UTF8
            Mock Copy-Item {}
            { & $stagingLifecycle } | Should -Throw '*already exists*'
            Get-Content -LiteralPath $existingFile -Encoding UTF8 | Should -Be 'existing data'
            Should -Invoke Copy-Item -Times 0
        }

        It 'Does not clean a folder when creation fails after another job creates it' {
            Mock New-Item {
                [System.IO.Directory]::CreateDirectory($stagingFolder) | Out-Null
                Set-Content -LiteralPath (Join-Path $stagingFolder 'active.txt') -Value 'another job' -Encoding UTF8
                throw 'folder creation failed'
            } -ParameterFilter { $Path -eq $stagingFolder }
            { & $stagingLifecycle } | Should -Throw '*folder creation failed*'
            Get-Content -LiteralPath (Join-Path $stagingFolder 'active.txt') -Encoding UTF8 | Should -Be 'another job'
        }

        It 'Reports staging cleanup errors without hiding the original copy error' {
            Mock Copy-Item { throw 'workspace copy failed' }
            Mock Remove-Item { throw 'folder locked' }
            { & $stagingLifecycle } | Should -Throw '*workspace copy failed*'
            Should -Invoke OutputWarning -Times 1 -Exactly -ParameterFilter {
                $message -like 'Build staging folder cleanup failed:*folder locked*'
            }
        }
    }

    It 'Persists the job identity from both build actions without requiring settings' {
        $previousEnvironment = @{}
        foreach ($name in @('_ALGoBuildId', 'containerName', 'GITHUB_ENV')) {
            $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        try {
            $env:GITHUB_ENV = Join-Path $TestDrive "$([guid]::NewGuid()).env"
            foreach ($ast in @($compileAst, $pipelineAst)) {
                $env:_ALGoBuildId = $null
                $initialize = $ast.Find({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst] -and
                        $node.GetCommandName() -eq 'Initialize-BuildResources'
                    }, $true)
                & ([scriptblock]::Create($initialize.Extent.Text))
                $env:_ALGoBuildId | Should -Match '^[a-f0-9]{32}$'
                Get-Content -LiteralPath $env:GITHUB_ENV -Encoding UTF8 |
                    Should -Contain "_ALGoBuildId=$env:_ALGoBuildId"
            }
        }
        finally {
            foreach ($name in $previousEnvironment.Keys) {
                [Environment]::SetEnvironmentVariable($name, $previousEnvironment[$name])
            }
        }
    }

    Context 'Compiler working folder handoff' {
        BeforeAll {
            function New-BcCompilerFolder { param($artifactUrl, $vsixFile, $containerName, $cacheFolder) }
            function Remove-BcCompilerFolder { param($compilerFolder) }
            $outerTry = $compileAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] }
            $statements = @($outerTry.Body.Statements)
            $start = @($statements | Where-Object { $_.Extent.Text -like 'if ($newCompilerFolderParameters.containerName*' })[0]
            $end = @($statements | Where-Object { $_.Extent.Text -like '$null = New-BcCompilerFolder*' })[0]
            $createCode = ($statements | Where-Object {
                    $_.Extent.StartOffset -ge $start.Extent.StartOffset -and
                    $_.Extent.EndOffset -le $end.Extent.EndOffset
                }).Extent.Text -join [Environment]::NewLine
            $compilerLifecycle = [scriptblock]::Create("try { $createCode } finally $($outerTry.Finally.Extent.Text)")
        }

        BeforeEach {
            $previousCleanCompilerFolder = $env:_ALGoCleanCompilerFolder
            $previousGithubEnv = $env:GITHUB_ENV
            $env:_ALGoCleanCompilerFolder = $null
            $env:GITHUB_ENV = Join-Path $TestDrive "$([guid]::NewGuid()).env"
            $containerName = 'bctestjob123456'
            $compilerFolder = $null
            $bcContainerHelperConfig = @{ hostHelperFolder = (Join-Path $TestDrive ([guid]::NewGuid().ToString())) }
            $newCompilerFolderParameters = @{
                artifactUrl = 'test-artifact'
                containerName = "$($containerName)compiler"
                cacheFolder = ''
                vsixFile = ''
            }
            Mock New-BcCompilerFolder {
                $folder = Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\$containerName"
                New-Item -Path $folder -ItemType Directory -Force | Out-Null
                return $folder
            }
            Mock Remove-BcCompilerFolder { Remove-Item -LiteralPath $compilerFolder -Recurse -Force }
            Mock Pop-Location {}
            Mock OutputWarning {}
        }

        AfterEach {
            $env:_ALGoCleanCompilerFolder = $previousCleanCompilerFolder
            $env:GITHUB_ENV = $previousGithubEnv
        }

        It 'Preserves and persists the assigned compiler folder for later steps and final cleanup' {
            & $compilerLifecycle
            $expected = Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\bctestjob123456compiler"
            $expected | Should -Exist
            $env:_ALGoCleanCompilerFolder | Should -BeExactly 'true'
            Get-Content -LiteralPath $env:GITHUB_ENV -Encoding UTF8 | Should -Contain "_ALGoCleanCompilerFolder=true"
            Should -Invoke Remove-BcCompilerFolder -Times 0
            Should -Invoke Pop-Location -Times 1
        }

        It 'Persists a partially created compiler folder for final cleanup while preserving the original error' {
            Mock New-BcCompilerFolder {
                New-Item -Path (Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\$containerName") -ItemType Directory -Force | Out-Null
                throw 'compiler extraction failed'
            }
            { & $compilerLifecycle } | Should -Throw '*compiler extraction failed*'
            (Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\bctestjob123456compiler") | Should -Exist
            $env:_ALGoCleanCompilerFolder | Should -BeExactly 'true'
            Get-Content -LiteralPath $env:GITHUB_ENV -Encoding UTF8 | Should -Contain "_ALGoCleanCompilerFolder=true"
            Should -Invoke Remove-BcCompilerFolder -Times 0
        }

        It 'Does not replace or clean an already-existing compiler folder' {
            New-Item -Path (Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\bctestjob123456compiler") -ItemType Directory -Force | Out-Null
            { & $compilerLifecycle } | Should -Throw '*already exists*'
            Should -Invoke New-BcCompilerFolder -Times 0
            Should -Invoke Remove-BcCompilerFolder -Times 0
            $env:_ALGoCleanCompilerFolder | Should -BeNullOrEmpty
        }

        It 'Rejects a hook which redirects the compiler working folder' {
            $newCompilerFolderParameters.containerName = 'another-job'
            { & $compilerLifecycle } | Should -Throw '*must preserve*'
            Should -Invoke New-BcCompilerFolder -Times 0
            Should -Invoke Remove-BcCompilerFolder -Times 0
            $env:_ALGoCleanCompilerFolder | Should -BeNullOrEmpty
        }

    }
}
