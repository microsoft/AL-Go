[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock/callback parameters must match function signatures')]
param()

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

. (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
Import-Module (Join-Path $PSScriptRoot '../Actions/.Modules/CheckForWarningsUtils.psm1' -Resolve) -DisableNameChecking -Force

Describe 'CheckForWarningsUtils.psm1 Tests' {
    BeforeAll {
        # The module functions call Trace-Information (telemetry). Provide a global no-op stub so the
        # tests don't depend on telemetry configuration or make network calls. It must be global to be
        # visible to the module's own calls, and its parameters mirror the real Trace-Information
        # (TelemetryHelper.psm1) so it doesn't break other test files that share the same Pester session.
        function global:Trace-Information { param([string] $Message, [string] $ActionName, $AdditionalData) }

        $script:warningLine1 = '::warning file=App/MyCodeunit.al,line=10,col=5::AA0001 The variable is never used.'
        $script:warningLine2 = '::warning file=App/MyPage.al,line=42,col=9::AL0603 The property has been deprecated.'
        # Raw AL compiler format emitted by workspace compilation into BuildOutput.txt
        $script:alcWarningLine1 = "Codeunits\MyCodeunit.al(10,5): warning AA0001: The variable is never used."
        $script:alcWarningLine2 = "Pages\MyPage.al(42,9): warning AL0603: The property has been deprecated."
    }

    Context 'Get-Warnings' {
        It 'Parses warning lines into structured objects' {
            InModuleScope CheckForWarningsUtils -Parameters @{ warningLine = $warningLine1 } {
                param($warningLine)
                $file = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $file -Value @($warningLine, 'Some unrelated build output line') -Encoding UTF8
                $warnings = @(Get-Warnings -BuildFile $file)
                $warnings.Count | Should -Be 1
                $warnings[0].Id | Should -Be 'AA0001'
                $warnings[0].File | Should -Be 'App/MyCodeunit.al'
                $warnings[0].Description | Should -Be 'The variable is never used.'
                $warnings[0].Line | Should -Be '10'
                $warnings[0].Col | Should -Be '5'
            }
        }

        It 'Returns nothing for a build log with no warnings' {
            InModuleScope CheckForWarningsUtils {
                $file = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $file -Value @('Compiling...', 'Done.') -Encoding UTF8
                @(Get-Warnings -BuildFile $file).Count | Should -Be 0
            }
        }

        It 'Returns nothing when the build file does not exist' {
            InModuleScope CheckForWarningsUtils {
                @(Get-Warnings -BuildFile (Join-Path $TestDrive 'does-not-exist.txt')).Count | Should -Be 0
            }
        }

        It 'Parses raw AL compiler (workspace compilation) warning format' {
            InModuleScope CheckForWarningsUtils -Parameters @{ alcLine = $alcWarningLine1 } {
                param($alcLine)
                $file = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $file -Value @($alcLine, 'Compilation completed successfully.') -Encoding UTF8
                $warnings = @(Get-Warnings -BuildFile $file)
                $warnings.Count | Should -Be 1
                $warnings[0].Id | Should -Be 'AA0001'
                # File separators are normalized to forward slashes regardless of source format.
                $warnings[0].File | Should -Be 'Codeunits/MyCodeunit.al'
                $warnings[0].Description | Should -Be 'The variable is never used.'
                $warnings[0].Line | Should -Be '10'
                $warnings[0].Col | Should -Be '5'
            }
        }
    }

    Context 'Compare-BuildWarnings' {
        It 'Does not throw when the PR introduces no new warnings' {
            InModuleScope CheckForWarningsUtils -Parameters @{ warningLine1 = $warningLine1 } {
                param($warningLine1)
                $reference = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                $pr = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $reference -Value @($warningLine1) -Encoding UTF8
                Set-Content -Path $pr -Value @($warningLine1) -Encoding UTF8
                { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Not -Throw
            }
        }

        It 'Throws when the PR introduces a new warning' {
            InModuleScope CheckForWarningsUtils -Parameters @{ warningLine1 = $warningLine1; warningLine2 = $warningLine2 } {
                param($warningLine1, $warningLine2)
                $reference = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                $pr = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $reference -Value @($warningLine1) -Encoding UTF8
                Set-Content -Path $pr -Value @($warningLine1, $warningLine2) -Encoding UTF8
                { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Throw '*New warnings were introduced*'
            }
        }

        It 'Does not throw when a pre-existing warning is removed' {
            InModuleScope CheckForWarningsUtils -Parameters @{ warningLine1 = $warningLine1; warningLine2 = $warningLine2 } {
                param($warningLine1, $warningLine2)
                $reference = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                $pr = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $reference -Value @($warningLine1, $warningLine2) -Encoding UTF8
                Set-Content -Path $pr -Value @($warningLine1) -Encoding UTF8
                { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Not -Throw
            }
        }

        It 'Throws when the PR introduces a new warning in raw AL compiler (workspace) format' {
            InModuleScope CheckForWarningsUtils -Parameters @{ alcWarningLine1 = $alcWarningLine1; alcWarningLine2 = $alcWarningLine2 } {
                param($alcWarningLine1, $alcWarningLine2)
                $reference = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                $pr = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $reference -Value @($alcWarningLine1) -Encoding UTF8
                Set-Content -Path $pr -Value @($alcWarningLine1, $alcWarningLine2) -Encoding UTF8
                { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Throw '*New warnings were introduced*'
            }
        }

        It 'Does not throw when only an embedded build version in the description differs' {
            InModuleScope CheckForWarningsUtils {
                # Same AL0523 warning, but the referenced base app version differs between builds
                # (the build/revision numbers come from the workflow run number).
                $refLine = "Bank\PostedDepositLine.Table.al(10,5): warning AL0523: The Table 'Posted Deposit Line' already defines a method called 'ShowDimensions' with the same parameter types in 'Base Application by Microsoft (29.0.2147483647.75423)'. This warning will become an error in a future release."
                $prLine = "Bank\PostedDepositLine.Table.al(10,5): warning AL0523: The Table 'Posted Deposit Line' already defines a method called 'ShowDimensions' with the same parameter types in 'Base Application by Microsoft (29.0.2147483647.75450)'. This warning will become an error in a future release."
                $reference = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                $pr = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $reference -Value @($refLine) -Encoding UTF8
                Set-Content -Path $pr -Value @($prLine) -Encoding UTF8
                { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Not -Throw
            }
        }

        It 'Does not throw when the same warning appears in different compilation formats' {
            InModuleScope CheckForWarningsUtils {
                # A project that switches between container and workspace compilation will have a baseline
                # in one format and a PR build in the other. The same warning must match across formats,
                # including the path separator difference (forward slash vs backslash).
                $refLine = '::warning file=Bank/MyCodeunit.al,line=10,col=5::AA0001 The variable is never used.'
                $prLine = "Bank\MyCodeunit.al(10,5): warning AA0001: The variable is never used."
                $reference = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                $pr = Join-Path $TestDrive ([System.IO.Path]::GetRandomFileName())
                Set-Content -Path $reference -Value @($refLine) -Encoding UTF8
                Set-Content -Path $pr -Value @($prLine) -Encoding UTF8
                { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Not -Throw
            }
        }
    }

    Context 'Get-NormalizedWarningDescription' {
        It 'Normalizes only quoted paths inside the known repository: <description>' -TestCases @(
            @{ description = "File 'D:\a\repo[1]\src\My File.txt'."; expected = "File '{repository}/src/My File.txt'." }
            @{ description = 'File "D:/a/repo[1]/src/My File.txt".'; expected = 'File "{repository}/src/My File.txt".' }
            @{ description = "File 'D:\a\repo[1]-other\src\File.txt'."; expected = "File 'D:\a\repo[1]-other\src\File.txt'." }
            @{ description = "File 'E:\external\src\File.txt'."; expected = "File 'E:\external\src\File.txt'." }
            @{ description = "File 'D:\a\repo[1]\..\external\File.txt'."; expected = "File 'D:\a\repo[1]\..\external\File.txt'." }
            @{ description = "File 'd:\A\REPO[1]\src\MyFile.txt'."; expected = "File '{repository}/src/MyFile.txt'." }
            @{ description = 'File "\\SERVER\SHARE\Repo\src\MyFile.txt".'; repositoryRoot = '\\server\share\repo'; expected = 'File "{repository}/src/MyFile.txt".' }
            @{ description = "File '/work/Repo/src/MyFile.txt'."; repositoryRoot = '/work/repo'; expected = "File '/work/Repo/src/MyFile.txt'." }
            @{ description = "File '/work/repo/src/MyFile.txt'."; repositoryRoot = '/work/repo'; expected = "File '{repository}/src/MyFile.txt'." }
            @{ description = "File 'D:\a\repo[1]\O'Brien\..\..\external\file.txt'."; expected = "File 'D:\a\repo[1]\O'Brien\..\..\external\file.txt'." }
            @{ description = "File 'D:\a\repo[1]\O'Brien\file.txt'."; expected = "File 'D:\a\repo[1]\O'Brien\file.txt'." }
            @{ description = 'File "D:\a\repo[1]\O''Brien\file.txt".'; expected = 'File "{repository}/O''Brien/file.txt".' }
            @{ description = 'File "D:\a\repo[1]\O''Brien\..\..\external\file.txt".'; expected = 'File "D:\a\repo[1]\O''Brien\..\..\external\file.txt".' }
        ) {
            param($description, $expected, $repositoryRoot = 'D:\a\repo[1]')
            InModuleScope CheckForWarningsUtils -Parameters @{ description = $description; expected = $expected; repositoryRoot = $repositoryRoot } {
                param($description, $expected, $repositoryRoot)
                Get-NormalizedWarningDescription -Description $description -RepositoryRoot $repositoryRoot | Should -BeExactly $expected
            }
        }

        It 'Replaces a four-part version number with a placeholder' {
            InModuleScope CheckForWarningsUtils {
                Get-NormalizedWarningDescription -Description "references 'App (1.2.3.4)'" | Should -Be "references 'App ({version})'"
            }
        }

        It 'Replaces multiple four-part version numbers in one description' {
            InModuleScope CheckForWarningsUtils {
                Get-NormalizedWarningDescription -Description 'from (1.0.0.1) to (2.0.0.2)' | Should -Be 'from ({version}) to ({version})'
            }
        }

        It 'Leaves a three-part version untouched' {
            InModuleScope CheckForWarningsUtils {
                Get-NormalizedWarningDescription -Description 'version 1.2.3 is fine' | Should -Be 'version 1.2.3 is fine'
            }
        }

        It 'Leaves a description without a version unchanged' {
            InModuleScope CheckForWarningsUtils {
                Get-NormalizedWarningDescription -Description 'The variable is never used.' | Should -Be 'The variable is never used.'
            }
        }

        It 'Returns an empty string for empty input' {
            InModuleScope CheckForWarningsUtils {
                Get-NormalizedWarningDescription -Description '' | Should -Be ''
            }
        }
    }

    Context 'Workspace checkout paths' {
        It 'Uses each build log repository root without guessing from app paths: <change>' -TestCases @(
            @{ change = 'checkout root only'; shouldThrow = $false }
            @{ change = 'Unix checkout'; shouldThrow = $false }
            @{ change = 'new warning'; shouldThrow = $true }
            @{ change = 'different relative path'; shouldThrow = $true }
            @{ change = 'different code'; shouldThrow = $true }
            @{ change = 'different message'; shouldThrow = $true }
            @{ change = 'missing baseline context'; shouldThrow = $true }
            @{ change = 'missing current context'; shouldThrow = $true }
            @{ change = 'moved app'; shouldThrow = $true }
            @{ change = 'historical moved app'; shouldThrow = $true }
        ) {
            param($change, $shouldThrow)
            InModuleScope CheckForWarningsUtils -Parameters @{ change = $change; shouldThrow = $shouldThrow } {
                param($change, $shouldThrow)
                $reference = Join-Path $TestDrive 'reference.txt'
                $pr = Join-Path $TestDrive 'pr.txt'
                $referenceRoot = 'D:\a\BCApps\BCApps'
                $prRoot = 'C:\vss-agent\2.338.2\_work\BCApps\BCApps'
                $referenceLines = @(
                    "Path: $referenceRoot\src\Apps\W1\APIV1\test"
                    "src\TODO - Tests.txt(1,1): warning AL1025: The file at location '$referenceRoot\src\Apps\W1\APIV1\test\src\TODO - Tests.txt' does not match any definition."
                    "Path: $referenceRoot\src\Apps\W1\Intrastat\app"
                    "AppResources\DataExchDefMap.xml(1,1): warning AL1025: The file at location '$referenceRoot\src\Apps\W1\Intrastat\app\AppResources\DataExchDefMap.xml' does not match any definition."
                )
                $prLines = @($referenceLines | ForEach-Object { $_.Replace($referenceRoot, $prRoot) })
                switch ($change) {
                    'Unix checkout' {
                        $prLines = @($prLines | ForEach-Object { $_.Replace($prRoot, '/home/runner/work/BCApps/BCApps').Replace('\', '/') })
                        $prRoot = '/home/runner/work/BCApps/BCApps'
                    }
                    'new warning' { $prLines += 'src\New.al(3,4): warning AA0001: A new diagnostic.' }
                    'different relative path' { $prLines[1] = $prLines[1].Replace("\src\TODO - Tests.txt'", "\other\TODO - Tests.txt'") }
                    'different code' { $prLines[1] = $prLines[1].Replace('AL1025', 'AL1026') }
                    'different message' { $prLines[1] = $prLines[1].Replace('any definition', 'another definition') }
                    { $_ -in 'moved app', 'historical moved app' } {
                        $referenceLines = @($referenceLines | ForEach-Object { $_.Replace('\src\Apps\', '\old\src\Apps\') })
                    }
                }
                $originalDescription = ($prLines[1] -split ': warning AL1025: ', 2)[1]
                if ($change -notin 'missing baseline context', 'historical moved app') {
                    $referenceLines = @("AL-Go repository root: $referenceRoot") + $referenceLines
                }
                if ($change -ne 'missing current context') {
                    $prLines = @("AL-Go repository root: $prRoot") + $prLines
                }
                Set-Content -Path $reference -Value $referenceLines -Encoding UTF8
                Set-Content -Path $pr -Value $prLines -Encoding UTF8
                if ($shouldThrow) {
                    { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Throw '*New warnings were introduced*'
                }
                else {
                    { Compare-BuildWarnings -referenceBuild $reference -prBuild $pr } | Should -Not -Throw
                    $warnings = @(Get-Warnings -BuildFile $pr -RepositoryRoot $prRoot)
                    $warnings[0].Description | Should -Be $originalDescription
                    $warnings[0].NormalizedDescription | Should -Be "The file at location '{repository}/src/Apps/W1/APIV1/test/src/TODO - Tests.txt' does not match any definition."
                }
            }
        }

        It 'Rejects invalid repository root metadata rather than ignoring it' {
            InModuleScope CheckForWarningsUtils {
                $file = Join-Path $TestDrive 'invalid-root.txt'
                Set-Content -Path $file -Value 'AL-Go repository root: relative/path' -Encoding UTF8
                { Compare-BuildWarnings -referenceBuild $file -prBuild $file } | Should -Throw '*Invalid repository root metadata*'
            }
        }
    }

    Context 'Test-ForNewWarnings guards' {
        It 'compares the selected queue reference and skips missing artifacts just like a CI/CD baseline' {
            $savedEnvironment = @{}
            foreach ($name in @('GITHUB_BASE_REF', 'GITHUB_EVENT_NAME', '_ALGoMergeQueueBaseline', 'RUNNER_TEMP', 'GITHUB_API_URL', 'GITHUB_REPOSITORY')) {
                $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            }
            try {
                $env:GITHUB_BASE_REF = 'main'
                $env:GITHUB_EVENT_NAME = 'pull_request'
                $env:_ALGoMergeQueueBaseline = '{"runId":"42","sha":"parent"}'
                $env:RUNNER_TEMP = $TestDrive
                $env:GITHUB_API_URL = 'https://api.github.com'
                $env:GITHUB_REPOSITORY = 'test/repo'
                $buildOutput = Join-Path $TestDrive 'BuildOutput.txt'
                Set-Content $buildOutput $warningLine1 -Encoding UTF8
                Mock Import-Module -ModuleName CheckForWarningsUtils {}
                Mock Trace-Information -ModuleName CheckForWarningsUtils {}
                Mock GetArtifactsFromWorkflowRun -ModuleName CheckForWarningsUtils { @{ id = 1 } }
                Mock DownloadArtifact -ModuleName CheckForWarningsUtils {
                    Set-Content (Join-Path $path 'reference.txt') $script:warningLine1 -Encoding UTF8
                }
                $parameters = @{ token = 'token'; project = 'P1'; settings = @{ failOn = 'newWarning' }; buildMode = 'Default'; prBuildOutputFile = $buildOutput; baselineWorkflowRunId = '42' }
                { Test-ForNewWarnings @parameters } | Should -Not -Throw
                Should -Invoke GetArtifactsFromWorkflowRun -ModuleName CheckForWarningsUtils -Times 1 -Exactly -ParameterFilter { $workflowRun -eq '42' -and $mask -eq 'BuildOutput' }
                Mock GetArtifactsFromWorkflowRun -ModuleName CheckForWarningsUtils {}
                { Test-ForNewWarnings @parameters } | Should -Not -Throw
                $env:_ALGoMergeQueueBaseline = ''
                { Test-ForNewWarnings @parameters } | Should -Not -Throw
                Should -Invoke DownloadArtifact -ModuleName CheckForWarningsUtils -Times 1 -Exactly
                Mock GetArtifactsFromWorkflowRun -ModuleName CheckForWarningsUtils { throw 'Artifact lookup failed' }
                { Test-ForNewWarnings @parameters } | Should -Throw 'Artifact lookup failed'
                $env:_ALGoMergeQueueBaseline = '{"runId":"42","sha":"parent"}'
                { Test-ForNewWarnings @parameters } | Should -Throw 'Artifact lookup failed'
            }
            finally {
                foreach ($name in $savedEnvironment.Keys) {
                    [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
                }
            }
        }

        It 'Skips the PR warning check when the baseline run ID is "<runId>"' -TestCases @(@{ runId = '0' }, @{ runId = '' }) {
            param($runId)
            $savedBaseRef = $ENV:GITHUB_BASE_REF
            try {
                $ENV:GITHUB_BASE_REF = 'releases/29.1'
                { Test-ForNewWarnings -settings @{ failOn = 'newWarning' } -buildMode 'Default' -prBuildOutputFile (Join-Path $TestDrive 'BuildOutput.txt') -baselineWorkflowRunId $runId } | Should -Not -Throw
            }
            finally {
                $ENV:GITHUB_BASE_REF = $savedBaseRef
            }
        }

        It 'Returns without checking when the build is not a pull request' {
            $savedBaseRef = $ENV:GITHUB_BASE_REF
            try {
                $ENV:GITHUB_BASE_REF = ''
                { Test-ForNewWarnings -token 'token' -project 'P1' -settings @{ failOn = 'newWarning' } -buildMode 'Default' -prBuildOutputFile 'BuildOutput.txt' -baselineWorkflowRunId '123' } | Should -Not -Throw
            }
            finally {
                $ENV:GITHUB_BASE_REF = $savedBaseRef
            }
        }

        It 'Returns without checking when failOn is not newWarning' {
            $savedBaseRef = $ENV:GITHUB_BASE_REF
            try {
                $ENV:GITHUB_BASE_REF = 'main'
                { Test-ForNewWarnings -token 'token' -project 'P1' -settings @{ failOn = 'error' } -buildMode 'Default' -prBuildOutputFile 'BuildOutput.txt' -baselineWorkflowRunId '123' } | Should -Not -Throw
            }
            finally {
                $ENV:GITHUB_BASE_REF = $savedBaseRef
            }
        }
    }
}
