[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock/callback parameters must match function signatures')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Extracted action statements consume caller-selection fixture variables at runtime')]
param()

Get-Module TestActionsHelper | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'TestActionsHelper.psm1')
$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

# Import AL-Go-Helper first (needed for helper functions)
. (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)

# Import the module
Import-Module (Join-Path $PSScriptRoot "../Actions/DownloadProjectDependencies/DownloadProjectDependencies.psm1" -Resolve) -Force

Describe "Merge-queue baseline artifact eligibility" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
        Import-Module (Join-Path $PSScriptRoot '../Actions/.Modules/AlToolHelper.psm1') -DisableNameChecking
    }
    BeforeEach {
        $script:savedQueueEnvironment = @{}
        foreach ($name in @('GITHUB_REPOSITORY', 'GITHUB_API_URL', 'GITHUB_RUN_NUMBER')) {
            $script:savedQueueEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_REPOSITORY = 'test/repo'
        $env:GITHUB_API_URL = 'https://api.github.com'
        $env:GITHUB_RUN_NUMBER = '20'
        New-Item (Join-Path $TestDrive 'P\App') -ItemType Directory -Force | Out-Null
        '{"id":"app-id","version":"1.0.0.0"}' | Set-Content (Join-Path $TestDrive 'P\App\app.json') -Encoding UTF8
        New-Item (Join-Path $TestDrive 'packages') -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $TestDrive 'packages\app.app') '' -Encoding UTF8
        $script:queueSettings = @{
            incrementalBuilds = @{ useMergeQueueBaseline = $true; onPull_Request = $true; mode = 'modifiedApps'; retentionDays = 7 }
            appFolders = @('App'); testFolders = @(); bcptTestFolders = @(); doNotBuildTests = $false
            appBuild = [int32]::MaxValue; appRevision = 20; generateDependencyArtifact = $false
        }
        $script:queueParameters = @{ candidate = @{ id = 42; head_sha = 'target-parent' }; token = 'dummy'; baseFolder = $TestDrive; project = 'P'; buildMode = 'Default'; projectDependencies = @{}; settings = $script:queueSettings }
        Mock ResolveProjectFolders -ModuleName DownloadProjectDependencies {}
        Mock NewTemporaryFolder -ModuleName DownloadProjectDependencies { (New-Item (Join-Path $TestDrive ([guid]::NewGuid().ToString())) -ItemType Directory).FullName }
        Mock GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies { @{ id = "$projects-$mask"; name = "$projects-$mask"; archive_download_url = 'https://api.github.com/artifact' } }
        Mock DownloadArtifact -ModuleName DownloadProjectDependencies {
            $folder = Join-Path $path $artifact.name
            New-Item $folder -ItemType Directory -Force | Out-Null
            Copy-Item (Join-Path $TestDrive 'packages\*.app') $folder
            return $folder
        }
        Mock GetAlToolPath -ModuleName DownloadProjectDependencies { 'altool' }
        Mock Get-AlAppManifest -ModuleName DownloadProjectDependencies { @{ id = 'app-id'; version = '1.0.2147483647.19' } }
    }
    AfterEach {
        foreach ($name in $script:savedQueueEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:savedQueueEnvironment[$name])
        }
    }

    It 'returns only boolean true for eligible artifacts, without requiring nonexistent test apps' {
        $eligible = Test-MergeQueueBaselineArtifacts @queueParameters
        $eligible | Should -BeOfType ([bool])
        $eligible | Should -BeTrue
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies -Times 0 -Exactly -ParameterFilter { $mask -eq 'TestApps' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter { $mask -eq 'BuildOutput' }
    }

    It 'returns boolean false for missing or expired required artifacts: <mask>' -TestCases @(
        @{ mask = 'Apps' }, @{ mask = 'TestApps' }, @{ mask = 'BuildOutput' }, @{ mask = 'CleanApps' }
    ) {
        param($mask)
        $script:missingQueueMask = $mask
        if ($mask -eq 'TestApps') { $queueSettings.testFolders = @('Tests') }
        if ($mask -eq 'CleanApps') { $queueParameters.buildMode = 'Clean' }
        Mock GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies {
            if ($mask -ne $script:missingQueueMask) { @{ id = "$projects-$mask"; name = "$projects-$mask" } }
        }
        $eligible = Test-MergeQueueBaselineArtifacts @queueParameters
        $eligible | Should -BeOfType ([bool])
        $eligible | Should -BeFalse
        Should -Invoke DownloadArtifact -ModuleName DownloadProjectDependencies -Times 0 -Exactly
    }

    It 'rejects artifacts when a dependency project is absent from the queue' {
        $queueParameters.projectDependencies = @{ P = @('OtherCountry') }
        Mock ReadSettings -ModuleName DownloadProjectDependencies { $script:queueSettings + @{ buildModes = @('Default'); runNumberOffset = 0 } }
        Mock GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies {} -ParameterFilter { $projects -eq 'OtherCountry' }
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeFalse
        Should -Invoke DownloadArtifact -ModuleName DownloadProjectDependencies -Times 0 -Exactly
    }

    It 'checks all expected app IDs before rejecting newer package versions' {
        $queueParameters.projectDependencies = @{ P = @('Dependency') }
        Mock ReadSettings -ModuleName DownloadProjectDependencies { $script:queueSettings + @{ buildModes = @('Default'); runNumberOffset = 0 } }
        New-Item (Join-Path $TestDrive 'Dependency\App') -ItemType Directory -Force | Out-Null
        '{"id":"missing-id","version":"1.0.0.0"}' | Set-Content (Join-Path $TestDrive 'Dependency\App\app.json') -Encoding UTF8
        Mock Get-AlAppManifest -ModuleName DownloadProjectDependencies { @{ id = 'app-id'; version = '1.0.2147483647.21' } }
        Mock OutputNotice -ModuleName DownloadProjectDependencies {}

        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeFalse

        Should -Invoke DownloadArtifact -ModuleName DownloadProjectDependencies -Times 2 -Exactly
        Should -Invoke OutputNotice -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter { $message -like '*missing package*' }
        Should -Invoke OutputNotice -ModuleName DownloadProjectDependencies -Times 0 -Exactly -ParameterFilter { $message -like '*newer package*' }
    }

    It 'validates dependency packages using their supported build mode and version settings' {
        $queueParameters.projectDependencies = @{ P = @('OtherCountry') }
        $queueParameters.buildMode = 'Clean'
        $script:dependencySettings = $queueSettings.Clone()
        $script:dependencySettings.buildModes = @('Default')
        $script:dependencySettings.runNumberOffset = 0
        New-Item (Join-Path $TestDrive 'OtherCountry\App') -ItemType Directory -Force | Out-Null
        Copy-Item (Join-Path $TestDrive 'P\App\app.json') (Join-Path $TestDrive 'OtherCountry\App\app.json')
        Mock ReadSettings -ModuleName DownloadProjectDependencies { $script:dependencySettings.Clone() }
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeTrue
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter { $workflowRun -eq '42' -and $projects -eq 'OtherCountry' -and $mask -eq 'Apps' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies -Times 0 -Exactly -ParameterFilter { $projects -eq 'OtherCountry' -and $mask -eq 'BuildOutput' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter { $workflowRun -eq '42' -and $projects -eq 'P' -and $mask -eq 'CleanApps' }
        Should -Invoke ReadSettings -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter { $project -eq 'OtherCountry' -and $buildMode -eq 'Default' }
    }

    It 'supports test-only projects without requiring an Apps artifact' {
        $queueSettings.appFolders = @()
        $queueSettings.testFolders = @('App')
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeTrue
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies -Times 0 -Exactly -ParameterFilter { $mask -eq 'Apps' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter { $mask -eq 'TestApps' }
    }

    It 'cleans up package validation downloads and leaves consumption to the existing artifact helpers' {
        $script:validationFolder = Join-Path $TestDrive 'validation'
        Mock NewTemporaryFolder -ModuleName DownloadProjectDependencies {
            (New-Item $script:validationFolder -ItemType Directory).FullName
        }
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeTrue
        Test-Path -LiteralPath $script:validationFolder | Should -BeFalse
        Should -Invoke DownloadArtifact -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter { $artifact.name -eq 'P-Apps' -and $unpack }
        Should -Invoke DownloadArtifact -ModuleName DownloadProjectDependencies -Times 0 -Exactly -ParameterFilter { $artifact.name -like '*BuildOutput' }
    }

    It 'rejects ambiguous warning reference artifacts' {
        Mock GetArtifactsFromWorkflowRun -ModuleName DownloadProjectDependencies { @(@{ id = 1 }, @{ id = 2 }) } -ParameterFilter { $mask -eq 'BuildOutput' }
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeFalse
        Should -Invoke DownloadArtifact -ModuleName DownloadProjectDependencies -Times 0 -Exactly
    }

    It 'propagates manifest inspection failures rather than silently accepting or switching baselines' {
        Mock Get-AlAppManifest -ModuleName DownloadProjectDependencies { throw 'Manifest inspection failed' }
        { Test-MergeQueueBaselineArtifacts @queueParameters } | Should -Throw 'Manifest inspection failed'
    }

    It 'rejects a newer package on an old PR rerun, but accepts a lower queue offset' {
        Mock Get-AlAppManifest -ModuleName DownloadProjectDependencies { @{ id = 'app-id'; version = '1.0.2147483647.21' } }
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeFalse
        $queueSettings.appRevision = 60020
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeTrue
    }

    It 'rejects missing packages and propagates unexpected download failures' {
        Mock Get-AlAppManifest -ModuleName DownloadProjectDependencies { @{ id = 'other-id'; version = '1.0.2147483647.19' } }
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeFalse
        Mock DownloadArtifact -ModuleName DownloadProjectDependencies { throw 'Download failed' }
        { Test-MergeQueueBaselineArtifacts @queueParameters } | Should -Throw 'Download failed'
    }

    It 'does not let an older duplicate package hide a newer incompatible version' {
        Set-Content (Join-Path $TestDrive 'packages\older.app') '' -Encoding UTF8
        $script:manifestRead = 0
        Mock Get-AlAppManifest -ModuleName DownloadProjectDependencies {
            $script:manifestRead++
            if ($script:manifestRead -eq 1) { return @{ id = 'app-id'; version = '1.0.2147483647.21' } }
            @{ id = 'app-id'; version = '1.0.2147483647.19' }
        }
        Test-MergeQueueBaselineArtifacts @queueParameters | Should -BeFalse
    }
}

Describe "Merge-queue baseline caller selection" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
        # Exercise the action's actual selection statements without running unrelated dependency downloads.
        $actionPath = Join-Path $PSScriptRoot '../Actions/DownloadProjectDependencies/DownloadProjectDependencies.Action.ps1'
        $actionAst = [System.Management.Automation.Language.Parser]::ParseFile($actionPath, [ref]$null, [ref]$null)
        $selectionStatements = @($actionAst.EndBlock.Statements | Where-Object {
            $_.Extent.Text.StartsWith('$settings =') -or
            ($_.Extent.Text.StartsWith('if (') -and $_.Extent.Text.Contains("incrementalBuilds['useMergeQueueBaseline']"))
        })
        $selectionStatements.Count | Should -Be 2
        $selectBaseline = [scriptblock]::Create(($selectionStatements.Extent.Text -join "`n"))
    }
    BeforeEach {
        $savedEnvironment = @{}
        foreach ($name in @('GITHUB_EVENT_NAME', 'GITHUB_EVENT_PATH', 'GITHUB_SHA', 'GITHUB_ENV', 'Settings')) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_EVENT_NAME = 'pull_request'
        $env:GITHUB_EVENT_PATH = Join-Path $TestDrive 'event.json'
        $env:GITHUB_SHA = 'merge'
        $env:GITHUB_ENV = Join-Path $TestDrive "$([guid]::NewGuid()).env"
        '{"pull_request":{"head":{"sha":"pr-head"}}}' | Set-Content $env:GITHUB_EVENT_PATH -Encoding UTF8
        $queueSettings = @{ incrementalBuilds = @{ useMergeQueueBaseline = $true; onPull_Request = $true; mode = 'modifiedApps'; retentionDays = 7 } }
        $env:Settings = $queueSettings | ConvertTo-Json -Depth 3 -Compress
        $baselineWorkflowRunID = '123'
        $baseFolder = $TestDrive
        $project = 'P'
        $buildMode = 'Default'
        $projectDependencies = @{ P = @('Dependency') }
        $token = 'dummy'
        Mock RunAndCheck {
            if ($args -contains 'rev-parse') { return 'merge' }
            @('tree tree-sha', 'parent target-parent', 'parent pr-head')
        }
        Mock FindSuccessfulMergeQueueRun { @{ id = 42; head_sha = 'target-parent' } }
        Mock Test-MergeQueueBaselineArtifacts { $true }
    }
    AfterEach {
        foreach ($name in $savedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
        }
    }

    It 'selects the eligible candidate once and exports coherent metadata with existing baseline <existingRunId>' -TestCases @(
        @{ existingRunId = '123' }, @{ existingRunId = '0' }
    ) {
        param($existingRunId)
        $baselineWorkflowRunID = $existingRunId
        . $selectBaseline
        $baselineWorkflowRunID | Should -Be '42'
        $baseline = (Get-Content $env:GITHUB_ENV -Encoding UTF8).Substring('_ALGoMergeQueueBaseline='.Length) | ConvertFrom-Json
        $baseline.runId | Should -Be '42'
        $baseline.sha | Should -Be 'target-parent'
        $baseline.mergeSHA | Should -Be 'merge'
        Should -Invoke FindSuccessfulMergeQueueRun -Times 1 -Exactly -ParameterFilter { $headSHA -eq 'target-parent' -and $retention -eq 7 }
        Should -Invoke Test-MergeQueueBaselineArtifacts -Times 1 -Exactly -ParameterFilter {
            $candidate.id -eq 42 -and $project -eq 'P' -and $buildMode -eq 'Default' -and $projectDependencies.P -contains 'Dependency'
        }
    }

    It 'keeps the existing baseline and clears the override for <case>' -TestCases @(
        @{ case = 'no candidate' }, @{ case = 'ineligible artifacts' }
    ) {
        param($case)
        if ($case -eq 'no candidate') { Mock FindSuccessfulMergeQueueRun {} }
        else { Mock Test-MergeQueueBaselineArtifacts { $false } }
        . $selectBaseline
        $baselineWorkflowRunID | Should -Be '123'
        Get-Content $env:GITHUB_ENV -Encoding UTF8 | Should -Be '_ALGoMergeQueueBaseline='
        if ($case -eq 'no candidate') { Should -Invoke Test-MergeQueueBaselineArtifacts -Times 0 -Exactly }
    }

    It 'does not discover candidates outside opted-in PR modifiedApps builds: <case>' -TestCases @(
        @{ case = 'disabled' }, @{ case = 'push' }, @{ case = 'merge_group' }, @{ case = 'pull_request_target' },
        @{ case = 'full-build' }, @{ case = 'modifiedProjects' }
    ) {
        param($case)
        switch ($case) {
            'disabled' { $queueSettings.incrementalBuilds.useMergeQueueBaseline = $false }
            'full-build' { $queueSettings.incrementalBuilds.onPull_Request = $false }
            'modifiedProjects' { $queueSettings.incrementalBuilds.mode = $case }
            default { $env:GITHUB_EVENT_NAME = $case }
        }
        $env:Settings = $queueSettings | ConvertTo-Json -Depth 3 -Compress
        . $selectBaseline
        $baselineWorkflowRunID | Should -Be '123'
        Should -Invoke FindSuccessfulMergeQueueRun -Times 0 -Exactly
        Should -Invoke Test-MergeQueueBaselineArtifacts -Times 0 -Exactly
    }

    It 'rejects a head-only, stale or unrelated merge checkout: <case>' -TestCases @(
        @{ case = 'head-only' }, @{ case = 'stale' }, @{ case = 'unrelated' }
    ) {
        param($case)
        if ($case -eq 'stale') { $env:GITHUB_SHA = 'another-merge' }
        if ($case -eq 'unrelated') { '{"pull_request":{"head":{"sha":"another-head"}}}' | Set-Content $env:GITHUB_EVENT_PATH -Encoding UTF8 }
        if ($case -eq 'head-only') {
            Mock RunAndCheck {
                if ($args -contains 'rev-parse') { return 'merge' }
                'parent target-parent'
            }
        }
        . $selectBaseline
        $baselineWorkflowRunID | Should -Be '123'
        Should -Invoke FindSuccessfulMergeQueueRun -Times 0 -Exactly
    }

    It 'propagates <stage> errors without selecting a new baseline' -TestCases @(
        @{ stage = 'lookup' }, @{ stage = 'validation' }
    ) {
        param($stage)
        if ($stage -eq 'lookup') { Mock FindSuccessfulMergeQueueRun { throw 'Lookup failed' } }
        else { Mock Test-MergeQueueBaselineArtifacts { throw 'Validation failed' } }
        { . $selectBaseline } | Should -Throw '*failed'
        $baselineWorkflowRunID | Should -Be '123'
        Test-Path $env:GITHUB_ENV | Should -BeFalse
    }
}

Describe "DownloadProjectDependencies - Test-IsZipFile Tests" {
    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFolder', Justification = 'False positive.')]
        $testFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
    }

    AfterEach {
        if (Test-Path $testFolder) {
            Remove-Item -Path $testFolder -Recurse -Force
        }
    }

    It 'Returns true for files with .zip extension' {
        $zipFile = Join-Path $testFolder "test.zip"
        [System.IO.File]::WriteAllBytes($zipFile, [byte[]](1, 2, 3))
        InModuleScope DownloadProjectDependencies -Parameters @{ Path = $zipFile } {
            param($Path)
            Test-IsZipFile -Path $Path | Should -Be $true
        }
    }

    It 'Returns true for files with ZIP magic bytes but non-zip extension' {
        $nupkgFile = Join-Path $testFolder "package.nupkg"
        [System.IO.File]::WriteAllBytes($nupkgFile, [byte[]](0x50, 0x4B, 0x03, 0x04, 0x00))
        InModuleScope DownloadProjectDependencies -Parameters @{ Path = $nupkgFile } {
            param($Path)
            Test-IsZipFile -Path $Path | Should -Be $true
        }
    }

    It 'Returns false for non-zip file without zip extension' {
        $txtFile = Join-Path $testFolder "readme.txt"
        [System.IO.File]::WriteAllBytes($txtFile, [byte[]](0x48, 0x65, 0x6C, 0x6C, 0x6F))
        InModuleScope DownloadProjectDependencies -Parameters @{ Path = $txtFile } {
            param($Path)
            Test-IsZipFile -Path $Path | Should -Be $false
        }
    }

    It 'Returns false for empty file without zip extension' {
        $emptyFile = Join-Path $testFolder "empty.bin"
        [System.IO.File]::WriteAllBytes($emptyFile, [byte[]]@())
        InModuleScope DownloadProjectDependencies -Parameters @{ Path = $emptyFile } {
            param($Path)
            Test-IsZipFile -Path $Path | Should -Be $false
        }
    }

    It 'Returns false for 1-byte file without zip extension' {
        $oneByteFile = Join-Path $testFolder "onebyte.bin"
        [System.IO.File]::WriteAllBytes($oneByteFile, [byte[]](0x50))
        InModuleScope DownloadProjectDependencies -Parameters @{ Path = $oneByteFile } {
            param($Path)
            Test-IsZipFile -Path $Path | Should -Be $false
        }
    }

    It 'Returns false for .app file even with PK bytes' {
        $appFile = Join-Path $testFolder "test.app"
        [System.IO.File]::WriteAllBytes($appFile, [byte[]](0x50, 0x4B, 0x03, 0x04))
        InModuleScope DownloadProjectDependencies -Parameters @{ Path = $appFile } {
            param($Path)
            Test-IsZipFile -Path $Path | Should -Be $false
        }
    }
}

Describe "DownloadProjectDependencies - Get-AppFilesFromUrl Tests" {
    BeforeEach {
        # Create a temp download folder
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'downloadPath', Justification = 'False positive.')]
        $downloadPath = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName

        # Set up RUNNER_TEMP for zip extraction
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalRunnerTemp', Justification = 'False positive.')]
        $originalRunnerTemp = $env:RUNNER_TEMP
        $env:RUNNER_TEMP = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName

        # Create a test .app file to use as mock response
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'mockAppFile', Justification = 'False positive.')]
        $mockAppFile = Join-Path $env:RUNNER_TEMP "MockApp.app"
        [System.IO.File]::WriteAllBytes($mockAppFile, [byte[]](1, 2, 3, 4, 5))
    }

    AfterEach {
        # Clean up
        if (Test-Path $downloadPath) {
            Remove-Item -Path $downloadPath -Recurse -Force
        }
        if ($env:RUNNER_TEMP -and (Test-Path $env:RUNNER_TEMP)) {
            Remove-Item -Path $env:RUNNER_TEMP -Recurse -Force
        }
        $env:RUNNER_TEMP = $originalRunnerTemp
    }

    It 'Downloads a single .app file from URL' {
        # Mock Invoke-WebRequest at module level - this works because Invoke-CommandWithRetry
        # calls Invoke-WebRequest with a scriptblock that runs in the module scope
        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            [System.IO.File]::WriteAllBytes($OutFile, [byte[]](1, 2, 3, 4, 5))
        } -ModuleName DownloadProjectDependencies

        $result = Get-AppFilesFromUrl -Url "https://example.com/downloads/TestApp.app" -CleanUrl "https://example.com/downloads/TestApp.app" -DownloadPath $downloadPath

        @($result) | Should -HaveCount 1
        @($result)[0] | Should -BeLike "*TestApp.app"
        Test-Path @($result)[0] | Should -BeTrue
    }

    It 'Extracts .app files from a zip archive' {
        # Create test .app files in a zip
        $zipSourcePath = Join-Path $env:RUNNER_TEMP "ZipSource"
        New-Item -ItemType Directory -Path $zipSourcePath | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $zipSourcePath "App1.app"), [byte[]](1, 2, 3))
        [System.IO.File]::WriteAllBytes((Join-Path $zipSourcePath "App2.app"), [byte[]](4, 5, 6))
        $zipPath = Join-Path $env:RUNNER_TEMP "TestApps.zip"
        Compress-Archive -Path "$zipSourcePath\*" -DestinationPath $zipPath

        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            Copy-Item -Path $zipPath -Destination $OutFile -Force
        } -ModuleName DownloadProjectDependencies

        $result = Get-AppFilesFromUrl -Url "https://example.com/downloads/TestApps.zip" -CleanUrl "https://example.com/downloads/TestApps.zip" -DownloadPath $downloadPath

        $result | Should -HaveCount 2
        $result | Should -Contain (Join-Path $downloadPath "App1.app")
        $result | Should -Contain (Join-Path $downloadPath "App2.app")
        Test-Path (Join-Path $downloadPath "App1.app") | Should -BeTrue
        Test-Path (Join-Path $downloadPath "App2.app") | Should -BeTrue
        # Zip file should be removed
        Test-Path (Join-Path $downloadPath "TestApps.zip") | Should -BeFalse
    }

    It 'Extracts .app files from nested folders in zip archive' {
        # Create test .app files in nested structure
        $zipSourcePath = Join-Path $env:RUNNER_TEMP "ZipSourceNested"
        New-Item -ItemType Directory -Path "$zipSourcePath\folder1\subfolder" -Force | Out-Null
        New-Item -ItemType Directory -Path "$zipSourcePath\folder2" -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $zipSourcePath "folder1\subfolder\NestedApp.app"), [byte[]](1, 2, 3))
        [System.IO.File]::WriteAllBytes((Join-Path $zipSourcePath "folder2\AnotherApp.app"), [byte[]](4, 5, 6))
        $zipPath = Join-Path $env:RUNNER_TEMP "NestedApps.zip"
        Compress-Archive -Path "$zipSourcePath\*" -DestinationPath $zipPath

        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            Copy-Item -Path $zipPath -Destination $OutFile -Force
        } -ModuleName DownloadProjectDependencies

        $result = Get-AppFilesFromUrl -Url "https://example.com/downloads/NestedApps.zip" -CleanUrl "https://example.com/downloads/NestedApps.zip" -DownloadPath $downloadPath

        $result | Should -HaveCount 2
        $result | Should -Contain (Join-Path $downloadPath "NestedApp.app")
        $result | Should -Contain (Join-Path $downloadPath "AnotherApp.app")
    }

    It 'Extracts .app files from nested ZIP inside ZIP' {
        # Create inner ZIP with .app file
        $innerZipSource = Join-Path $env:RUNNER_TEMP "InnerZipSource"
        New-Item -ItemType Directory -Path $innerZipSource -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $innerZipSource "InnerApp.app"), [byte[]](1, 2, 3))
        $innerZipPath = Join-Path $env:RUNNER_TEMP "InnerApps.zip"
        Compress-Archive -Path "$innerZipSource\*" -DestinationPath $innerZipPath

        # Create outer ZIP containing the inner ZIP and another .app
        $outerZipSource = Join-Path $env:RUNNER_TEMP "OuterZipSource"
        New-Item -ItemType Directory -Path $outerZipSource -Force | Out-Null
        Copy-Item -Path $innerZipPath -Destination (Join-Path $outerZipSource "InnerApps.zip")
        [System.IO.File]::WriteAllBytes((Join-Path $outerZipSource "OuterApp.app"), [byte[]](4, 5, 6))
        $outerZipPath = Join-Path $env:RUNNER_TEMP "OuterApps.zip"
        Compress-Archive -Path "$outerZipSource\*" -DestinationPath $outerZipPath

        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            Copy-Item -Path $outerZipPath -Destination $OutFile -Force
        } -ModuleName DownloadProjectDependencies

        $result = Get-AppFilesFromUrl -Url "https://example.com/downloads/OuterApps.zip" -CleanUrl "https://example.com/downloads/OuterApps.zip" -DownloadPath $downloadPath

        $result | Should -HaveCount 2
        $result | Should -Contain (Join-Path $downloadPath "OuterApp.app")
        $result | Should -Contain (Join-Path $downloadPath "InnerApp.app")
    }

    It 'Returns empty array and warns when zip contains no .app files' {
        # Create zip with non-.app files
        $zipSourcePath = Join-Path $env:RUNNER_TEMP "ZipSourceNoApps"
        New-Item -ItemType Directory -Path $zipSourcePath | Out-Null
        Set-Content -Path (Join-Path $zipSourcePath "readme.txt") -Value "No apps here"
        $zipPath = Join-Path $env:RUNNER_TEMP "NoApps.zip"
        Compress-Archive -Path "$zipSourcePath\*" -DestinationPath $zipPath

        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            Copy-Item -Path $zipPath -Destination $OutFile -Force
        } -ModuleName DownloadProjectDependencies

        Mock OutputWarning {} -ModuleName DownloadProjectDependencies

        $result = Get-AppFilesFromUrl -Url "https://example.com/downloads/NoApps.zip" -CleanUrl "https://example.com/downloads/NoApps.zip" -DownloadPath $downloadPath

        @($result) | Should -HaveCount 0
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -ParameterFilter {
            $message -like "*No .app files found in zip archive*"
        }
    }

    It 'Handles URL with query parameters' {
        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            [System.IO.File]::WriteAllBytes($OutFile, [byte[]](1, 2, 3, 4, 5))
        } -ModuleName DownloadProjectDependencies

        $result = Get-AppFilesFromUrl -Url "https://example.com/downloads/TestApp.app?token=abc123&expires=2025" -CleanUrl "https://example.com/downloads/TestApp.app?token=abc123&expires=2025" -DownloadPath $downloadPath

        @($result) | Should -HaveCount 1
        @($result)[0] | Should -BeLike "*TestApp.app"
    }

    It 'Generates GUID filename when URL path contains only invalid characters' {
        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            [System.IO.File]::WriteAllBytes($OutFile, [byte[]](1, 2, 3, 4, 5))
        } -ModuleName DownloadProjectDependencies

        # URL with only spaces/invalid chars as filename (after sanitization becomes empty)
        $result = Get-AppFilesFromUrl -Url "https://example.com/%20%20%20" -CleanUrl "https://example.com/%20%20%20" -DownloadPath $downloadPath

        @($result) | Should -HaveCount 1
        @($result)[0] | Should -Match "\.app$"
        # Should be a GUID pattern like: 12345678-1234-1234-1234-123456789abc.app
        @($result)[0] | Should -Match "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\.app$"
        Test-Path @($result)[0] | Should -BeTrue
    }

    It 'Throws with clean URL when download fails, not the secret-containing URL' {
        Mock Invoke-CommandWithRetry {
            throw "Connection refused"
        } -ModuleName DownloadProjectDependencies

        $secretUrl = "https://example.com/downloads/TestApp.app?token=supersecretvalue"
        $cleanUrl = 'https://example.com/downloads/TestApp.app?token=${{ mySecret }}'

        $errorThrown = $null
        try {
            Get-AppFilesFromUrl -Url $secretUrl -CleanUrl $cleanUrl -DownloadPath $downloadPath
        } catch {
            $errorThrown = $_.Exception.Message
        }

        $errorThrown | Should -Not -BeNullOrEmpty
        $errorThrown | Should -BeLike '*${{ mySecret }}*'
        $errorThrown | Should -Not -BeLike "*supersecretvalue*"
    }
}

Describe "DownloadProjectDependencies - Get-AppFilesFromLocalPath Tests" {
    BeforeEach {
        # Create a temp folder for test files
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFolder', Justification = 'False positive.')]
        $testFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName

        # Create destination folder for extracted files
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'destFolder', Justification = 'False positive.')]
        $destFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName

        # Set up RUNNER_TEMP for zip extraction
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalRunnerTemp', Justification = 'False positive.')]
        $originalRunnerTemp = $env:RUNNER_TEMP
        $env:RUNNER_TEMP = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
    }

    AfterEach {
        if (Test-Path $testFolder) {
            Remove-Item -Path $testFolder -Recurse -Force
        }
        if (Test-Path $destFolder) {
            Remove-Item -Path $destFolder -Recurse -Force
        }
        if ($env:RUNNER_TEMP -and (Test-Path $env:RUNNER_TEMP)) {
            Remove-Item -Path $env:RUNNER_TEMP -Recurse -Force
        }
        $env:RUNNER_TEMP = $originalRunnerTemp
    }

    It 'Copies single .app file to destination' {
        $appFile = Join-Path $testFolder "MyApp.app"
        [System.IO.File]::WriteAllBytes($appFile, [byte[]](1, 2, 3))

        $result = Get-AppFilesFromLocalPath -Path $appFile -DestinationPath $destFolder

        @($result) | Should -HaveCount 1
        @($result)[0] | Should -Be (Join-Path $destFolder "MyApp.app")
        Test-Path @($result)[0] | Should -BeTrue
    }

    It 'Copies all .app files from folder to destination' {
        # Create nested structure
        $subFolder = New-Item -ItemType Directory -Path (Join-Path $testFolder "SubFolder")
        [System.IO.File]::WriteAllBytes((Join-Path $testFolder "App1.app"), [byte[]](1, 2, 3))
        [System.IO.File]::WriteAllBytes((Join-Path $subFolder "App2.app"), [byte[]](4, 5, 6))
        [System.IO.File]::WriteAllBytes((Join-Path $subFolder "NotAnApp.txt"), [byte[]](7, 8, 9))

        $result = Get-AppFilesFromLocalPath -Path $testFolder -DestinationPath $destFolder

        @($result) | Should -HaveCount 2
        @($result) | Should -Contain (Join-Path $destFolder "App1.app")
        @($result) | Should -Contain (Join-Path $destFolder "App2.app")
        Test-Path (Join-Path $destFolder "App1.app") | Should -BeTrue
        Test-Path (Join-Path $destFolder "App2.app") | Should -BeTrue
        Test-Path (Join-Path $destFolder "NotAnApp.txt") | Should -BeFalse
    }

    It 'Resolves wildcard patterns' {
        [System.IO.File]::WriteAllBytes((Join-Path $testFolder "App1.app"), [byte[]](1, 2, 3))
        [System.IO.File]::WriteAllBytes((Join-Path $testFolder "App2.app"), [byte[]](4, 5, 6))
        [System.IO.File]::WriteAllBytes((Join-Path $testFolder "Other.txt"), [byte[]](7, 8, 9))

        $result = Get-AppFilesFromLocalPath -Path (Join-Path $testFolder "*.app") -DestinationPath $destFolder

        @($result) | Should -HaveCount 2
    }

    It 'Extracts .app files from a .nupkg file (ZIP with different extension)' {
        # Create a .nupkg (which is really a ZIP) - create as .zip first, then rename for PS5 compatibility
        $nupkgContentFolder = Join-Path $env:RUNNER_TEMP "NupkgContent"
        New-Item -ItemType Directory -Path $nupkgContentFolder | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $nupkgContentFolder "PackagedApp.app"), [byte[]](1, 2, 3))

        $tempZipFile= Join-Path $testFolder "MyPackage.zip"
        Compress-Archive -Path (Join-Path $nupkgContentFolder "*") -DestinationPath $tempZipFile
        $nupkgFile = Join-Path $testFolder "MyPackage.nupkg"
        Move-Item -Path $tempZipFile -Destination $nupkgFile

        $result = Get-AppFilesFromLocalPath -Path $nupkgFile -DestinationPath $destFolder

        @($result) | Should -HaveCount 1
        @($result)[0] | Should -BeLike "*PackagedApp.app"
        Test-Path @($result)[0] | Should -BeTrue
    }

    It 'Returns empty array for wildcard pattern with no matches' {
        $result = Get-AppFilesFromLocalPath -Path (Join-Path $testFolder "*.app") -DestinationPath $destFolder

        @($result) | Should -HaveCount 0
    }

    It 'Warns when no files found at local path' {
        Mock OutputWarning {} -ModuleName DownloadProjectDependencies

        # Use a cross-platform path (nested Join-Path for PS5 compatibility)
        $nonExistentPath = Join-Path (Join-Path $testFolder "NonExistent") "Path.app"
        $result = Get-AppFilesFromLocalPath -Path $nonExistentPath -DestinationPath $destFolder

        @($result) | Should -HaveCount 0
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -ParameterFilter {
            $message -like "*No files found at local path*"
        }
    }

    It 'Warns when encountering unknown file types' {
        Mock OutputWarning {} -ModuleName DownloadProjectDependencies

        [System.IO.File]::WriteAllBytes((Join-Path $testFolder "readme.txt"), [byte[]](1, 2, 3))

        $result = Get-AppFilesFromLocalPath -Path $testFolder -DestinationPath $destFolder

        @($result) | Should -HaveCount 0
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -ParameterFilter {
            $message -like "*Unknown file type*"
        }
    }
}

Describe "DownloadProjectDependencies - Get-DependenciesFromInstallApps Tests" {
    BeforeEach {
        # Create a temp download folder
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'downloadPath', Justification = 'False positive.')]
        $downloadPath = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName

        # Set up RUNNER_TEMP for zip extraction
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalRunnerTemp', Justification = 'False positive.')]
        $originalRunnerTemp = $env:RUNNER_TEMP
        $env:RUNNER_TEMP = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName

        # Store original env vars
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalSettings', Justification = 'False positive.')]
        $originalSettings = $env:Settings
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalSecrets', Justification = 'False positive.')]
        $originalSecrets = $env:Secrets
    }

    AfterEach {
        # Clean up
        if (Test-Path $downloadPath) {
            Remove-Item -Path $downloadPath -Recurse -Force
        }
        if ($env:RUNNER_TEMP -and (Test-Path $env:RUNNER_TEMP)) {
            Remove-Item -Path $env:RUNNER_TEMP -Recurse -Force
        }
        $env:RUNNER_TEMP = $originalRunnerTemp
        $env:Settings = $originalSettings
        $env:Secrets = $originalSecrets
    }

    It 'Returns empty arrays when no installApps or installTestApps configured' {
        $env:Settings = @{
            installApps = @()
            installTestApps = @()
        } | ConvertTo-Json -Depth 10

        $result = Get-DependenciesFromInstallApps -DestinationPath $downloadPath

        $result.Apps | Should -HaveCount 0
        $result.TestApps | Should -HaveCount 0
    }

    It 'Copies local .app files to destination path' {
        # Create temporary test files in a source folder (not the download path)
        $sourceFolder = Join-Path $env:RUNNER_TEMP "SourceApps"
        New-Item -ItemType Directory -Path $sourceFolder | Out-Null
        $testAppFile = Join-Path $sourceFolder "MyApp.app"
        [System.IO.File]::WriteAllBytes($testAppFile, [byte[]](1, 2, 3))
        $testTestAppFile = Join-Path $sourceFolder "TestApp.app"
        [System.IO.File]::WriteAllBytes($testTestAppFile, [byte[]](1, 2, 3))

        $env:Settings = @{
            installApps = @($testAppFile)
            installTestApps = @($testTestAppFile)
        } | ConvertTo-Json -Depth 10

        $result = Get-DependenciesFromInstallApps -DestinationPath $downloadPath

        $result.Apps | Should -Contain (Join-Path $downloadPath "MyApp.app")
        $result.TestApps | Should -Contain (Join-Path $downloadPath "TestApp.app")
        Test-Path (Join-Path $downloadPath "MyApp.app") | Should -BeTrue
        Test-Path (Join-Path $downloadPath "TestApp.app") | Should -BeTrue
    }

    It 'Returns empty array for non-existent local paths' {
        # Use a path that works cross-platform (nested Join-Path for PS5 compatibility)
        $nonExistentPath = Join-Path (Join-Path $downloadPath "NonExistent") "MyApp.app"
        $env:Settings = @{
            installApps = @($nonExistentPath)
            installTestApps = @()
        } | ConvertTo-Json -Depth 10

        $result = Get-DependenciesFromInstallApps -DestinationPath $downloadPath

        $result.Apps | Should -HaveCount 0
    }

    It 'Downloads apps from URLs' {
        $env:Settings = @{
            installApps = @("https://example.com/App1.app")
            installTestApps = @("https://example.com/TestApp1.app")
        } | ConvertTo-Json -Depth 10

        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            [System.IO.File]::WriteAllBytes($OutFile, [byte[]](1, 2, 3))
        } -ModuleName DownloadProjectDependencies

        $result = Get-DependenciesFromInstallApps -DestinationPath $downloadPath

        $result.Apps | Should -HaveCount 1
        $result.TestApps | Should -HaveCount 1
    }

    It 'Replaces secret placeholders in URLs' {
        $env:Settings = @{
            installApps = @('https://example.com/App.app?token=${{ mySecret }}')
            installTestApps = @()
        } | ConvertTo-Json -Depth 10

        # Base64 encode the secret value
        $secretValue = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("secret-token-value"))
        $env:Secrets = @{
            mySecret = $secretValue
        } | ConvertTo-Json -Depth 10

        $script:capturedUrl = $null
        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            $script:capturedUrl = $Uri
            [System.IO.File]::WriteAllBytes($OutFile, [byte[]](1, 2, 3))
        } -ModuleName DownloadProjectDependencies

        $null = Get-DependenciesFromInstallApps -DestinationPath $downloadPath

        $script:capturedUrl | Should -Be "https://example.com/App.app?token=secret-token-value"
    }

    It 'Resolves secret placeholder that contains the entire URL' {
        $env:Settings = @{
            installApps = @('${{ mySecret }}')
            installTestApps = @()
        } | ConvertTo-Json -Depth 10

        # The secret value is the whole URL
        $secretValue = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("https://example.com/SecretApp.app"))
        $env:Secrets = @{
            mySecret = $secretValue
        } | ConvertTo-Json -Depth 10

        $script:capturedUrl = $null
        Mock Invoke-WebRequest {
            param($Method, $UseBasicParsing, $Uri, $OutFile)
            $script:capturedUrl = $Uri
            [System.IO.File]::WriteAllBytes($OutFile, [byte[]](1, 2, 3))
        } -ModuleName DownloadProjectDependencies

        $result = Get-DependenciesFromInstallApps -DestinationPath $downloadPath

        $script:capturedUrl | Should -Be "https://example.com/SecretApp.app"
        $result.Apps | Should -HaveCount 1
    }

    It 'Throws error for unknown secret reference' {
        $env:Settings = @{
            installApps = @('https://example.com/App.app?token=${{ unknownSecret }}')
            installTestApps = @()
        } | ConvertTo-Json -Depth 10

        $env:Secrets = @{} | ConvertTo-Json -Depth 10

        { Get-DependenciesFromInstallApps -DestinationPath $downloadPath } | Should -Throw "*unknown secret 'unknownSecret'*"
    }

    It 'Throws error for secret with empty value (not found by ReadSecrets)' {
        $env:Settings = @{
            installApps = @('https://example.com/App.app?token=${{ missingSecret }}')
            installTestApps = @()
        } | ConvertTo-Json -Depth 10

        # ReadSecrets adds missing secrets as empty strings
        $env:Secrets = @{
            missingSecret = ""
        } | ConvertTo-Json -Depth 10

        { Get-DependenciesFromInstallApps -DestinationPath $downloadPath } | Should -Throw "*unknown secret 'missingSecret'*"
    }
}

Describe "DownloadProjectDependencies - Get-DependencyArtifactPattern Tests" {
    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalGitHubHeadRef', Justification = 'False positive.')]
        $originalGitHubHeadRef = $ENV:GITHUB_HEAD_REF
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalGitHubRefName', Justification = 'False positive.')]
        $originalGitHubRefName = $ENV:GITHUB_REF_NAME
    }

    AfterEach {
        $ENV:GITHUB_HEAD_REF = $originalGitHubHeadRef
        $ENV:GITHUB_REF_NAME = $originalGitHubRefName
    }

    It 'Returns null when project is not in the dependency map' {
        $ENV:GITHUB_HEAD_REF = ''
        $ENV:GITHUB_REF_NAME = 'main'

        $projectDependencies = @{}
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = 'MyProject'; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -BeNullOrEmpty
        }
    }

    It 'Returns null when project has an empty dependency array' {
        $ENV:GITHUB_HEAD_REF = ''
        $ENV:GITHUB_REF_NAME = 'main'

        $projectDependencies = @{ 'MyProject' = @() }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = 'MyProject'; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -BeNullOrEmpty
        }
    }

    It 'Returns correct pattern for a single dependency on the default branch' {
        $ENV:GITHUB_HEAD_REF = ''
        $ENV:GITHUB_REF_NAME = 'main'

        $projectDependencies = @{ 'App' = @('Base') }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = 'App'; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -Be '{Base-main-*Apps-*,Base-main-*Dependencies-*,Base-main-*BuildOutput-*}'
        }
    }

    It 'Uses GITHUB_HEAD_REF over GITHUB_REF_NAME and sanitizes branch slashes' {
        $ENV:GITHUB_HEAD_REF = 'feature/auth'
        $ENV:GITHUB_REF_NAME = 'main'

        $projectDependencies = @{ 'App' = @('Base') }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = 'App'; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -Be '{Base-feature_auth-*Apps-*,Base-feature_auth-*Dependencies-*,Base-feature_auth-*BuildOutput-*}'
        }
    }
}

Describe "DownloadProjectDependencies - Get-DependencyArtifactPattern Advanced Tests" {
    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalHeadRef', Justification = 'False positive.')]
        $originalHeadRef = $ENV:GITHUB_HEAD_REF
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalRefName', Justification = 'False positive.')]
        $originalRefName = $ENV:GITHUB_REF_NAME

        $ENV:GITHUB_HEAD_REF = ''
        $ENV:GITHUB_REF_NAME = 'main'
    }

    AfterEach {
        $ENV:GITHUB_HEAD_REF = $originalHeadRef
        $ENV:GITHUB_REF_NAME = $originalRefName
    }

    It 'Returns pattern with 6 brace entries for two dependencies' {
        $projectDependencies = @{ "App" = @("Base", "Common") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -Be "{Base-main-*Apps-*,Base-main-*Dependencies-*,Base-main-*BuildOutput-*,Common-main-*Apps-*,Common-main-*Dependencies-*,Common-main-*BuildOutput-*}"
        }
    }

    It 'Returns pattern with 9 brace entries for three flattened transitive dependencies' {
        $projectDependencies = @{ "App" = @("Base", "Common", "Core") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -Not -BeNullOrEmpty
            $result | Should -BeLike "*Base-main-*"
            $result | Should -BeLike "*Common-main-*"
            $result | Should -BeLike "*Core-main-*"
            # 3 deps x 3 entries each = 9 entries = 8 commas
            ($result.ToCharArray() | Where-Object { $_ -eq ',' }).Count | Should -Be 8
        }
    }

    It 'Sanitizes forward slashes in project dependency names' {
        $projectDependencies = @{ "App" = @("src/Common") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -BeLike "*src_Common-main-*"
            $result | Should -Not -BeLike "*src/Common*"
        }
    }

    It 'Sanitizes forward slashes in branch name from GITHUB_REF_NAME' {
        $ENV:GITHUB_HEAD_REF = ''
        $ENV:GITHUB_REF_NAME = 'release/v2.0'
        $projectDependencies = @{ "App" = @("Base") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -BeLike "*Base-release_v2.0-*"
            $result | Should -Not -BeLike "*release/v2.0*"
        }
    }

    It 'Escapes commas in branch name so brace expansion is not split (issue #2381)' {
        $ENV:GITHUB_HEAD_REF = 'users/dev/123-Add-A,-B,-C'
        $projectDependencies = @{ "App" = @("Base") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -Be '{Base-users_dev_123-Add-A\,-B\,-C-*Apps-*,Base-users_dev_123-Add-A\,-B\,-C-*Dependencies-*,Base-users_dev_123-Add-A\,-B\,-C-*BuildOutput-*}'
        }
    }

    It 'Escapes instead of wildcarding, so a look-alike branch such as A-B is not matched' {
        $ENV:GITHUB_HEAD_REF = 'A,B'
        $projectDependencies = @{ "App" = @("Base") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result.Contains('?') | Should -BeFalse
            $result | Should -BeLike '*Base-A\,B-*'
        }
    }

    It 'Escapes brace and extglob characters in branch name' {
        $ENV:GITHUB_HEAD_REF = 'feat/x+(y)@(z)!(w){a}#1'
        $projectDependencies = @{ "App" = @("Base") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -Be '{Base-feat_x\+\(y\)\@\(z\)\!\(w\)\{a\}\#1-*Apps-*,Base-feat_x\+\(y\)\@\(z\)\!\(w\)\{a\}\#1-*Dependencies-*,Base-feat_x\+\(y\)\@\(z\)\!\(w\)\{a\}\#1-*BuildOutput-*}'
        }
    }

    It 'Keeps only the separator commas unescaped when branch name contains commas' {
        $ENV:GITHUB_HEAD_REF = 'a,b,c'
        $projectDependencies = @{ "App" = @("Base", "Common") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            # 2 deps x 3 entries = 6 entries = 5 separator commas
            [regex]::Matches($result, '(?<!\\),').Count | Should -Be 5
        }
    }

    It 'Returns null when project is not in the dependencies map even if other projects exist' {
        $projectDependencies = @{ "Other" = @("Base") }
        InModuleScope DownloadProjectDependencies -Parameters @{ Project = "App"; ProjectDependencies = $projectDependencies } {
            param($Project, $ProjectDependencies)
            $result = Get-DependencyArtifactPattern -Project $Project -ProjectDependencies $ProjectDependencies
            $result | Should -BeNullOrEmpty
        }
    }
}

Describe "DownloadProjectDependencies - Write-DependencyFileWarnings Tests" {
    BeforeEach {
        Mock OutputWarning {} -ModuleName DownloadProjectDependencies
    }

    It 'Accepts empty and null dependency lists' {
        { Write-DependencyFileWarnings -Dependencies @() } | Should -Not -Throw
        { Write-DependencyFileWarnings -Dependencies $null } | Should -Not -Throw
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 0 -Exactly
    }

    It 'Accepts literal filenames and preserves test app markers' {
        $appFile = Join-Path $TestDrive "Publisher, LLC_App [1]_1.0.0.0.app"
        Set-Content -LiteralPath $appFile -Value "app" -Encoding UTF8
        $dependencies = @($appFile, "($appFile)")

        { Write-DependencyFileWarnings -Dependencies $dependencies } | Should -Not -Throw
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 0 -Exactly

        $dependencies | Should -HaveCount 2
        $dependencies[0] | Should -Be $appFile
        $dependencies[1] | Should -Be "($appFile)"
    }

    It 'Reports the complete missing path for <name>' -TestCases @(
        @{ name = 'regular apps'; isTestApp = $false }
        @{ name = 'test apps'; isTestApp = $true }
    ) {
        param($isTestApp)
        $appFile = Join-Path $TestDrive "Publisher, LLC_Missing_1.0.0.0.app"
        $dependency = $appFile
        if ($isTestApp) { $dependency = "($appFile)" }

        { Write-DependencyFileWarnings -Dependencies @($dependency) } | Should -Not -Throw
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter {
            $message -eq "Dependency file not found: $appFile"
        }
    }

    It 'Warns for directories' {
        { Write-DependencyFileWarnings -Dependencies @("$TestDrive") } | Should -Not -Throw
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter {
            $message -eq "Dependency file not found: $TestDrive"
        }
    }

    It 'Does not resolve missing literal paths as wildcard patterns' {
        Set-Content -LiteralPath (Join-Path $TestDrive "App1.app") -Value "app" -Encoding UTF8
        $appFile = Join-Path $TestDrive "App?.app"

        { Write-DependencyFileWarnings -Dependencies @($appFile) } | Should -Not -Throw
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter {
            $message -eq "Dependency file not found: $appFile"
        }
    }

    It 'Warns for empty dependency entries' {
        { Write-DependencyFileWarnings -Dependencies @('') } | Should -Not -Throw
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter {
            $message -eq "Dependency file not found: "
        }
    }

    It 'Warns on path check errors and continues checking remaining dependencies' {
        $firstPath = Join-Path $TestDrive "Publisher, LLC_Inaccessible.app"
        $secondPath = Join-Path $TestDrive "Missing.app"
        Mock Test-Path { throw "Access denied" } -ModuleName DownloadProjectDependencies -ParameterFilter {
            $LiteralPath -eq $firstPath
        }

        { Write-DependencyFileWarnings -Dependencies @($firstPath, $secondPath) } | Should -Not -Throw

        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter {
            $message -eq "Unable to check dependency file '$firstPath': Access denied"
        }
        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 1 -Exactly -ParameterFilter {
            $message -eq "Dependency file not found: $secondPath"
        }
    }

    It 'Continues after missing files without changing the dependency list' {
        $firstPath = Join-Path $TestDrive "Publisher, LLC_Missing.app"
        $secondPath = Join-Path $TestDrive "MissingTest.app"
        $dependencies = @($firstPath, "($secondPath)")

        { Write-DependencyFileWarnings -Dependencies $dependencies } | Should -Not -Throw

        Should -Invoke OutputWarning -ModuleName DownloadProjectDependencies -Times 2 -Exactly
        $dependencies | Should -HaveCount 2
        $dependencies[0] | Should -Be $firstPath
        $dependencies[1] | Should -Be "($secondPath)"
    }
}

Describe "DownloadProjectDependencies - Resolve-DependencyFiles Tests" {
    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFolder', Justification = 'False positive.')]
        $testFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'destFolder', Justification = 'False positive.')]
        $destFolder = (New-Item -ItemType Directory -Path (Join-Path $testFolder "dest")).FullName
    }

    AfterEach {
        if (Test-Path $testFolder) {
            Remove-Item -Path $testFolder -Recurse -Force
        }
    }

    It 'Returns empty array for empty input' {
        $result = Resolve-DependencyFiles -Dependencies @() -DestinationPath $destFolder
        $result | Should -HaveCount 0
    }

    It 'Returns empty array for null input' {
        $result = Resolve-DependencyFiles -Dependencies $null -DestinationPath $destFolder
        $result | Should -HaveCount 0
    }

    It 'Passes through .app file paths unchanged' {
        $appFile = Join-Path $testFolder "myapp.app"
        Set-Content -Path $appFile -Value "fake app content"

        $result = @(Resolve-DependencyFiles -Dependencies @($appFile) -DestinationPath $destFolder)

        $result | Should -HaveCount 1
        $result[0] | Should -Be $appFile
    }

    It 'Passes through test app markers for .app files' {
        $appFile = Join-Path $testFolder "testapp.app"
        Set-Content -Path $appFile -Value "fake test app"

        $result = @(Resolve-DependencyFiles -Dependencies @("($appFile)") -DestinationPath $destFolder)

        $result | Should -HaveCount 1
        $result[0] | Should -Be "($appFile)"
    }

    It 'Extracts .app files from zip archives' {
        $appFile = Join-Path $testFolder "Foundation_1.0.0.0.app"
        Set-Content -Path $appFile -Value "fake app content"
        $zipFile = Join-Path $testFolder "Foundation-main-Apps-1.0.0.0.zip"
        Compress-Archive -Path $appFile -DestinationPath $zipFile

        $result = @(Resolve-DependencyFiles -Dependencies @($zipFile) -DestinationPath $destFolder)

        $result | Should -HaveCount 1
        $result[0] | Should -BeLike "*Foundation_1.0.0.0.app"
        Test-Path $result[0] | Should -Be $true
    }

    It 'Removes source zip after extraction' {
        $appFile = Join-Path $testFolder "app.app"
        Set-Content -Path $appFile -Value "fake"
        $zipFile = Join-Path $testFolder "deps.zip"
        Compress-Archive -Path $appFile -DestinationPath $zipFile

        Resolve-DependencyFiles -Dependencies @($zipFile) -DestinationPath $destFolder

        Test-Path $zipFile | Should -Be $false
    }

    It 'Preserves test app markers when extracting zips' {
        $appFile = Join-Path $testFolder "testlib.app"
        Set-Content -Path $appFile -Value "fake test lib"
        $zipFile = Join-Path $testFolder "TestApps-1.0.0.0.zip"
        Compress-Archive -Path $appFile -DestinationPath $zipFile

        $result = @(Resolve-DependencyFiles -Dependencies @("($zipFile)") -DestinationPath $destFolder)

        $result | Should -HaveCount 1
        $result[0] | Should -Match '^\('
        $result[0] | Should -Match '\)$'
        $result[0].Trim('()') | Should -BeLike "*testlib.app"
    }

    It 'Handles mixed .app and .zip dependencies' {
        $appFile = Join-Path $testFolder "direct.app"
        Set-Content -Path $appFile -Value "direct app"

        $zippedApp = Join-Path $testFolder "zipped.app"
        Set-Content -Path $zippedApp -Value "zipped app"
        $zipFile = Join-Path $testFolder "deps.zip"
        Compress-Archive -Path $zippedApp -DestinationPath $zipFile

        $result = @(Resolve-DependencyFiles -Dependencies @($appFile, $zipFile) -DestinationPath $destFolder)

        $result | Should -HaveCount 2
        $result[0] | Should -Be $appFile
        $result[1] | Should -BeLike "*zipped.app"
    }

    It 'Passes through non-existent paths unchanged' {
        $nonExistentZipFile = Join-Path $testFolder "nonexistent-fake.zip"

        $result = @(Resolve-DependencyFiles -Dependencies @($nonExistentZipFile) -DestinationPath $destFolder)

        $result | Should -HaveCount 1
        $result[0] | Should -Be $nonExistentZipFile
    }
}
