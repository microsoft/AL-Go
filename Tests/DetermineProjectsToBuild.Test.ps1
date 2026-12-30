Import-Module (Join-Path $PSScriptRoot 'TestActionsHelper.psm1') -Force

Describe "Merge-queue artifact coverage for a build plan" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
        Import-Module (Join-Path $PSScriptRoot '../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1') -DisableNameChecking
    }
    BeforeEach {
        $savedEnvironment = @{}
        foreach ($name in @('GITHUB_API_URL', 'GITHUB_REPOSITORY')) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_API_URL = 'https://api.github.com'
        $env:GITHUB_REPOSITORY = 'test/repo'
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'parameters', Justification = 'Pester fixture shared with test cases.')]
        $parameters = @{
            candidate = @{ id = 42 }; token = 'dummy'; baseFolder = $TestDrive
            buildOrder = @(@{ buildDimensions = @(@{ project = 'P'; buildMode = 'Clean' }, @{ project = 'Q'; buildMode = 'Default' }) })
            projectDependencies = @{ P = @('Dependency', 'Transitive'); Q = @('Dependency', 'Transitive'); Unrelated = @('Absent') }
        }
        Mock ReadSettings -ModuleName DetermineProjectsToBuild {
            @{ appFolders = @('App'); testFolders = @(); bcptTestFolders = @(); buildModes = @('Default'); doNotBuildTests = $false; generateDependencyArtifact = $false }
        }
        Mock ResolveProjectFolders -ModuleName DetermineProjectsToBuild {}
        Mock GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild { @{ id = 1 } }
        Mock DownloadArtifact -ModuleName DetermineProjectsToBuild { throw 'Availability must not download packages' }
    }
    AfterEach {
        foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
    }

    It 'checks only planned dimensions and transitive dependencies, deduplicating Default-mode fallback' {
        Test-MergeQueueBaselineArtifacts @parameters | Should -BeTrue
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 6 -Exactly
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $projects -eq 'P' -and $mask -eq 'CleanBuildOutput' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $projects -eq 'Dependency' -and $mask -eq 'Apps' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $projects -eq 'Transitive' -and $mask -eq 'Apps' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 0 -Exactly -ParameterFilter { $projects -in @('Unrelated', 'Absent') -or $mask -like '*TestApps' }
        Should -Invoke DownloadArtifact -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
    }

    It 'also requires warning output when a dependency is itself a planned build dimension' {
        $parameters.buildOrder[0].buildDimensions += @{ project = 'Dependency'; buildMode = 'Default' }
        Test-MergeQueueBaselineArtifacts @parameters | Should -BeTrue
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $projects -eq 'Dependency' -and $mask -eq 'Apps' }
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $projects -eq 'Dependency' -and $mask -eq 'BuildOutput' }
    }

    It 'rejects missing, expired or ambiguous required artifacts: <project>/<mask>' -TestCases @(
        @{ project = 'P'; mask = 'CleanApps'; count = 0 },
        @{ project = 'P'; mask = 'CleanBuildOutput'; count = 2 },
        @{ project = 'Transitive'; mask = 'Apps'; count = 0 }
    ) {
        param($project, $mask, $count)
        $script:missingProject = $project
        $script:missingMask = $mask
        $script:artifactCount = $count
        Mock GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild {
            if ($projects -eq $script:missingProject -and $mask -eq $script:missingMask) {
                if ($script:artifactCount -eq 2) { @(@{ id = 1 }, @{ id = 2 }) }
            }
            else { @{ id = 1 } }
        }
        Test-MergeQueueBaselineArtifacts @parameters | Should -BeFalse
    }

    It 'uses test-only/root project naming and requires generated dependency artifacts' {
        $parameters.buildOrder = @(@{ buildDimensions = @(@{ project = '.'; buildMode = 'Default' }) })
        $parameters.projectDependencies = @{}
        Mock ReadSettings -ModuleName DetermineProjectsToBuild {
            @{ appFolders = @(); testFolders = @('Tests'); bcptTestFolders = @(); buildModes = @('Default'); doNotBuildTests = $false; generateDependencyArtifact = $true }
        }
        Test-MergeQueueBaselineArtifacts @parameters | Should -BeTrue
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 3 -Exactly -ParameterFilter { $projects -eq 'repo' -and $mask -in @('TestApps', 'Dependencies', 'BuildOutput') }
    }

    It 'accepts an empty build plan without checking unrelated artifacts and propagates lookup errors otherwise' {
        $parameters.buildOrder = @(@{ buildDimensions = @() })
        Test-MergeQueueBaselineArtifacts @parameters | Should -BeTrue
        Should -Invoke GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
        $parameters.buildOrder = @(@{ buildDimensions = @(@{ project = 'P'; buildMode = 'Default' }) })
        Mock GetArtifactsFromWorkflowRun -ModuleName DetermineProjectsToBuild { throw 'Artifact lookup failed' }
        { Test-MergeQueueBaselineArtifacts @parameters } | Should -Throw 'Artifact lookup failed'
    }
}

Describe "Merge-queue artifact inventory request count" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
        # Earlier suites reload Github-Helper; refresh the parent so its nested calls use the mocked instance.
        Import-Module (Join-Path $PSScriptRoot '../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1') -DisableNameChecking -Force
    }
    It 'lists 300 artifacts once for <dimensionCount> dimensions rather than once per mask' -TestCases @(
        @{ dimensionCount = 1 }, @{ dimensionCount = 100 }
    ) {
        param($dimensionCount)
        $savedApi = $env:GITHUB_API_URL
        $savedRepository = $env:GITHUB_REPOSITORY
        try {
            $env:GITHUB_API_URL = 'https://api.github.com'
            $env:GITHUB_REPOSITORY = 'test/repo'
            InModuleScope Github-Helper { $script:WorkflowRunBranchCache = @{} }
            $script:inventory = @(foreach ($number in 1..100) {
                foreach ($mask in @('Apps', 'TestApps', 'BuildOutput')) {
                    @{ id = "$number-$mask"; name = "P$number-queue_main-$mask-PR-1"; expired = $false }
                }
            })
            Mock Write-Host -ModuleName Github-Helper {}
            Mock ReadSettings -ModuleName DetermineProjectsToBuild {
                @{ appFolders = @('App'); testFolders = @('Tests'); bcptTestFolders = @(); buildModes = @('Default'); doNotBuildTests = $false; generateDependencyArtifact = $false }
            }
            Mock ResolveProjectFolders -ModuleName DetermineProjectsToBuild {}
            Mock InvokeWebRequest -ModuleName Github-Helper {
                if ($uri -notlike '*/artifacts?*') { return @{ Content = '{"head_branch":"queue/main"}' } }
                $page = [int]([regex]::Match($uri, '&page=(\d+)').Groups[1].Value)
                $artifacts = @($script:inventory | Select-Object -Skip (($page - 1) * 100) -First 100)
                @{ Content = @{ artifacts = $artifacts } | ConvertTo-Json -Depth 5 }
            }
            $buildOrder = @(@{ buildDimensions = @(1..$dimensionCount | ForEach-Object { @{ project = "P$_"; buildMode = 'Default' } }) })
            Test-MergeQueueBaselineArtifacts -candidate @{ id = 42 } -token 'dummy' -baseFolder $TestDrive -buildOrder $buildOrder -projectDependencies @{} | Should -BeTrue
            Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 4 -Exactly -ParameterFilter { $uri -like '*/artifacts?*' }
            Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $uri -like '*/actions/runs/42' }
            # A second validator invocation gets its own fresh inventory, not persistent cached state.
            Test-MergeQueueBaselineArtifacts -candidate @{ id = 42 } -token 'dummy' -baseFolder $TestDrive -buildOrder $buildOrder -projectDependencies @{} | Should -BeTrue
            Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 8 -Exactly -ParameterFilter { $uri -like '*/artifacts?*' }
        }
        finally {
            $env:GITHUB_API_URL = $savedApi
            $env:GITHUB_REPOSITORY = $savedRepository
        }
    }
}

Describe "Workflow baseline selection outputs" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
        Import-Module (Join-Path $PSScriptRoot '../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1') -DisableNameChecking
        Import-Module (Join-Path $PSScriptRoot '../Actions/TelemetryHelper.psm1') -DisableNameChecking
        $actionPath = Join-Path $PSScriptRoot '../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.Action.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($actionPath, [ref]$null, [ref]$null)
        $start = ($ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('$settings =') }).Extent.StartOffset
        # Execute the real planning/output body, excluding only module/dependency setup.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'runAction', Justification = 'Executed by Pester test cases.')]
        $runAction = [scriptblock]::Create(($ast.EndBlock.Statements | Where-Object { $_.Extent.StartOffset -ge $start }).Extent.Text -join "`n")
    }
    BeforeEach {
        $savedEnvironment = @{}
        foreach ($name in @('Settings', 'GITHUB_EVENT_NAME', 'GITHUB_EVENT_PATH', 'GITHUB_REF_NAME', 'GITHUB_BASE_REF', 'GITHUB_REPOSITORY', 'GITHUB_SERVER_URL', 'GITHUB_OUTPUT', 'GITHUB_SHA', 'GITHUB_API_URL')) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'baseFolder', Justification = 'Consumed by the actual action body.')]
        $baseFolder = $TestDrive
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'maxBuildDepth', Justification = 'Consumed by the actual action body.')]
        $maxBuildDepth = 0
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'token', Justification = 'Consumed by the actual action body.')]
        $token = 'dummy'
        $env:GITHUB_EVENT_NAME = 'pull_request'
        $env:GITHUB_EVENT_PATH = Join-Path $TestDrive 'event.json'
        '{"pull_request":{"base":{"sha":"stale-event-base"},"head":{"sha":"pr-head"}}}' | Set-Content $env:GITHUB_EVENT_PATH -Encoding UTF8
        $env:GITHUB_SHA = 'tested-merge'
        $env:GITHUB_API_URL = 'https://api.github.com'
        $env:GITHUB_REF_NAME = '2/merge'
        $env:GITHUB_BASE_REF = 'main'
        $env:GITHUB_REPOSITORY = 'test/repo'
        $env:GITHUB_SERVER_URL = 'https://github.com'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive "$([guid]::NewGuid()).out"
        $repoSettings = @{ incrementalBuilds = @{ onPull_Request = $true; onPush = $true; onSchedule = $true; onMerge_Group = $true; useMergeQueueBaseline = $true; mode = 'modifiedApps'; retentionDays = 7 }; fullBuildPatterns = @('shared/*') }
        $env:Settings = $repoSettings | ConvertTo-Json -Depth 5 -Compress
        Mock InvokeWebRequest -ModuleName DetermineProjectsToBuild {
            @{ Content = '{"parents":[{"sha":"queue-sha"},{"sha":"pr-head"}]}' }
        }
        Mock FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild { [PSCustomObject]@{ id = 42; head_sha = 'queue-sha' } }
        Mock FindLatestSuccessfulCICDRun { 123, 'cicd-sha' }
        Mock Get-ModifiedFiles -ModuleName DetermineProjectsToBuild { if ($baselineSHA -eq 'queue-sha') { @('P/app.al') } else { @('Q/app.al') } }
        Mock Get-ModifiedFiles { if ($baselineSHA -eq 'queue-sha') { @('P/app.al') } else { @('Q/app.al') } }
        Mock Get-ProjectsToBuild -ModuleName DetermineProjectsToBuild {
            $all = @('P', 'Q', 'Unrelated')
            $modified = @($modifiedFiles | ForEach-Object { ($_ -split '/')[0] } | Select-Object -Unique)
            $selected = if ($buildAllProjects) { $all } else { $modified }
            $dependencies = @{ P = @('Dependency'); Q = @('OtherDependency') }
            $order = @(@{ buildDimensions = @($selected | ForEach-Object { @{ project = $_; buildMode = 'Default' } }) })
            return $all, $modified, @($selected), $dependencies, $order
        }
        Mock Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild { $true }
        Mock Get-ProjectsToBuild {
            $all = @('P', 'Q', 'Unrelated')
            $modified = @($modifiedFiles | ForEach-Object { ($_ -split '/')[0] } | Select-Object -Unique)
            $selected = if ($buildAllProjects) { $all } else { $modified }
            return $all, $modified, @($selected), @{ P = @('Dependency'); Q = @('OtherDependency') }, @(@{ buildDimensions = @($selected | ForEach-Object { @{ project = $_; buildMode = 'Default' } }) })
        }
        Mock Trace-Information {}
    }
    AfterEach {
        foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
    }

    It 'publishes the selected queue pair through the common planning flow for <mode>' -TestCases @(
        @{ mode = 'modifiedApps' }, @{ mode = 'modifiedProjects' }
    ) {
        param($mode)
        $repoSettings.incrementalBuilds.mode = $mode
        $env:Settings = $repoSettings | ConvertTo-Json -Depth 5 -Compress
        . $runAction
        $output = Get-Content $env:GITHUB_OUTPUT -Encoding UTF8
        $output | Should -Contain 'BaselineWorkflowRunId=42'
        $output | Should -Contain 'BaselineWorkflowSHA=queue-sha'
        $projectsToBuild | Should -Be @('P')
        Should -Invoke FindLatestSuccessfulCICDRun -Times 0 -Exactly
        Should -Invoke Get-ModifiedFiles -Times 1 -Exactly -ParameterFilter { $baselineSHA -eq 'queue-sha' }
        Should -Invoke Get-ProjectsToBuild -Times 1 -Exactly -ParameterFilter { $modifiedFiles -contains 'P/app.al' }
        Should -Invoke Get-ModifiedFiles -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $baselineSHA -eq 'queue-sha' }
        Should -Invoke Get-ProjectsToBuild -ModuleName DetermineProjectsToBuild -Times 1 -Exactly
        Should -Invoke FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $headSHA -eq 'queue-sha' -and $retention -eq 7 }
        Should -Invoke InvokeWebRequest -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $uri -eq 'https://api.github.com/repos/test/repo/commits/tested-merge' }
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $buildOrder[0].buildDimensions[0].project -eq 'P' -and $projectDependencies.P -contains 'Dependency' }
    }

    It 'recomputes the entire diff/project plan on CI/CD fallback for <mode>' -TestCases @(
        @{ mode = 'modifiedApps' }, @{ mode = 'modifiedProjects' }
    ) {
        param($mode)
        $repoSettings.incrementalBuilds.mode = $mode
        $env:Settings = $repoSettings | ConvertTo-Json -Depth 5 -Compress
        Mock Get-ModifiedFiles -ModuleName DetermineProjectsToBuild { if ($baselineSHA -eq 'queue-sha') { @('shared/file.ps1') } else { @('Q/app.al') } }
        Mock Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild { $false }
        . $runAction
        $projectsToBuild | Should -Be @('Q')
        $buildAllProjects | Should -BeFalse
        Get-Content $env:GITHUB_OUTPUT -Encoding UTF8 | Should -Contain 'BaselineWorkflowRunId=123'
        Get-Content $env:GITHUB_OUTPUT -Encoding UTF8 | Should -Contain 'BaselineWorkflowSHA=cicd-sha'
        Should -Invoke Get-ModifiedFiles -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $baselineSHA -eq 'queue-sha' }
        Should -Invoke Get-ModifiedFiles -Times 1 -Exactly -ParameterFilter { $baselineSHA -eq 'cicd-sha' }
        Should -Invoke Get-ProjectsToBuild -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $buildAllProjects }
        Should -Invoke Get-ProjectsToBuild -Times 1 -Exactly -ParameterFilter { !$buildAllProjects -and $modifiedFiles -contains 'Q/app.al' }
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $buildOrder[0].buildDimensions.Count -eq 3 }
    }

    It 'keeps existing full-build behavior when neither baseline exists' {
        Mock FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild {}
        Mock FindLatestSuccessfulCICDRun { 0, '' }
        . $runAction
        $buildAllProjects | Should -BeTrue
        $projectsToBuild | Should -HaveCount 3
        Get-Content $env:GITHUB_OUTPUT -Encoding UTF8 | Should -Contain 'BaselineWorkflowRunId=0'
        Should -Invoke Get-ModifiedFiles -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
    }

    It 'uses the CI/CD plan when no queue candidate exists' {
        Mock FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild {}
        . $runAction
        $projectsToBuild | Should -Be @('Q')
        $baselineWorkflowRunId | Should -Be 123
        $baselineWorkflowSHA | Should -Be 'cicd-sha'
        Should -Invoke Get-ModifiedFiles -Times 1 -Exactly -ParameterFilter { $baselineSHA -eq 'cicd-sha' }
        Should -Invoke Get-ProjectsToBuild -Times 1 -Exactly -ParameterFilter { $modifiedFiles -contains 'Q/app.al' }
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
    }

    It 'accepts a fully covered full-build-pattern plan without a CI/CD baseline' {
        Mock FindLatestSuccessfulCICDRun { 0, '' }
        Mock Get-ModifiedFiles -ModuleName DetermineProjectsToBuild { @('shared/file.ps1') }
        Mock Get-ModifiedFiles { @('shared/file.ps1') }
        . $runAction
        $buildAllProjects | Should -BeTrue
        $projectsToBuild | Should -HaveCount 3
        $baselineWorkflowRunId | Should -Be 42
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 1 -Exactly -ParameterFilter { $buildOrder[0].buildDimensions.Count -eq 3 }
        Should -Invoke FindLatestSuccessfulCICDRun -Times 0 -Exactly
    }

    It 'discards the candidate plan and builds everything if fallback has no CI/CD run' {
        Mock Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild { $false }
        Mock FindLatestSuccessfulCICDRun { 0, '' }
        . $runAction
        $baselineWorkflowRunId | Should -Be 0
        $baselineWorkflowSHA | Should -Be ''
        $buildAllProjects | Should -BeTrue
        $projectsToBuild | Should -HaveCount 3
        $modifiedFiles | Should -BeNullOrEmpty
        $skippedProjects | Should -BeNullOrEmpty
    }

    It 'does not try queue selection for <case>' -TestCases @(
        @{ case = 'disabled' }, @{ case = 'omitted' }, @{ case = 'full-build' }, @{ case = 'unknown-mode' },
        @{ case = 'push' }, @{ case = 'schedule' }, @{ case = 'merge_group' }, @{ case = 'pull_request_target' }
    ) {
        param($case)
        switch ($case) {
            'disabled' { $repoSettings.incrementalBuilds.useMergeQueueBaseline = $false }
            'omitted' { $repoSettings.incrementalBuilds.Remove('useMergeQueueBaseline') }
            'full-build' { $repoSettings.incrementalBuilds.onPull_Request = $false }
            'unknown-mode' { $repoSettings.incrementalBuilds.mode = $case }
            default { $env:GITHUB_EVENT_NAME = $case }
        }
        $env:Settings = $repoSettings | ConvertTo-Json -Depth 5 -Compress
        Mock Get-MergeQueueBaseline { throw 'Ineligible events must not call the getter' }
        . $runAction
        Should -Invoke Get-MergeQueueBaseline -Times 0 -Exactly
        Should -Invoke FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
    }

    It 'falls back without a commit lookup if the merge SHA is missing' {
        $env:GITHUB_SHA = ''
        . $runAction
        $baselineWorkflowRunId | Should -Be 123
        Should -Invoke InvokeWebRequest -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
        Should -Invoke FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
    }

    It 'falls back without queue lookup if the first parent SHA is missing: <response>' -TestCases @(
        @{ response = '{}' }, @{ response = '{"parents":[]}' }, @{ response = '{"parents":[{}]}' }
    ) {
        param($response)
        $script:commitResponse = $response
        Mock InvokeWebRequest -ModuleName DetermineProjectsToBuild { @{ Content = $script:commitResponse } }
        . $runAction
        $baselineWorkflowRunId | Should -Be 123
        Should -Invoke FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
    }

    It 'propagates <stage> errors without publishing a successful fallback' -TestCases @(
        @{ stage = 'commit' }, @{ stage = 'lookup' }, @{ stage = 'availability' }
    ) {
        param($stage)
        if ($stage -eq 'commit') {
            Mock Invoke-CommandWithRetry -ModuleName DetermineProjectsToBuild { & $ScriptBlock }
            Mock InvokeWebRequest -ModuleName DetermineProjectsToBuild { throw 'Commit lookup failed' }
        }
        elseif ($stage -eq 'lookup') { Mock FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild { throw 'Lookup failed' } }
        else { Mock Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild { throw 'Availability failed' } }
        { . $runAction } | Should -Throw '*failed'
        Test-Path $env:GITHUB_OUTPUT | Should -BeFalse
    }

    It 'returns only the queue pair after validating its internal plan' {
        $selected = Get-MergeQueueBaseline -token 'dummy' -baseFolder $TestDrive -settings ($env:Settings | ConvertFrom-Json)
        $selected.runId | Should -Be 42
        $selected.sha | Should -Be 'queue-sha'
        $selected.Keys | Should -HaveCount 2
        $selected.ContainsKey('plan') | Should -BeFalse
        Test-Path $env:GITHUB_OUTPUT | Should -BeFalse
        Should -Invoke FindLatestSuccessfulCICDRun -Times 0 -Exactly
        Should -Invoke Get-ProjectsToBuild -ModuleName DetermineProjectsToBuild -Times 1 -Exactly
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 1 -Exactly
    }

    It 'retains the existing full-plan fallback when calculating modified files fails' {
        Mock FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild {}
        Mock Get-ModifiedFiles { throw 'Git diff failed' }
        . $runAction
        $buildAllProjects | Should -BeTrue
        $projectsToBuild | Should -HaveCount 3
    }

    It 'includes skipped projects for republishing without changing the incremental full-build decision' {
        $env:GITHUB_EVENT_NAME = 'push'
        $maxBuildDepth = 4
        . $runAction
        $buildAllProjects | Should -BeFalse
        $modifiedProjects | Should -Be @('Q')
        $projectsToBuild | Should -HaveCount 3
        Should -Invoke Get-ProjectsToBuild -Times 1 -Exactly -ParameterFilter { $buildAllProjects -and $maxBuildDepth -eq 4 }
    }

    It 'tests feature eligibility without I/O for <mode>' -TestCases @(
        @{ mode = 'modifiedApps' }, @{ mode = 'modifiedProjects' }
    ) {
        param($mode)
        $repoSettings.incrementalBuilds.mode = $mode
        $env:Settings = $repoSettings | ConvertTo-Json -Depth 5 -Compress
        Mock Get-Content -ModuleName DetermineProjectsToBuild { throw 'Predicate must not read files' }
        Mock FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild { throw 'Predicate must not discover runs' }
        Mock Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild { throw 'Predicate must not inspect artifacts' }
        $settings = $env:Settings | ConvertFrom-Json
        Test-UseMergeQueueBaseline -ghEventName 'pull_request' -settings $settings -buildAllProjects $false | Should -BeTrue
        Test-UseMergeQueueBaseline -ghEventName 'pull_request' -settings $settings -buildAllProjects $true | Should -BeFalse
        Test-UseMergeQueueBaseline -ghEventName 'pull_request_target' -settings $settings -buildAllProjects $false | Should -BeFalse
        $settings.incrementalBuilds.useMergeQueueBaseline = $false
        Test-UseMergeQueueBaseline -ghEventName 'pull_request' -settings $settings -buildAllProjects $false | Should -BeFalse
        Should -Invoke Get-Content -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
        Should -Invoke FindSuccessfulMergeQueueRun -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
        Should -Invoke Test-MergeQueueBaselineArtifacts -ModuleName DetermineProjectsToBuild -Times 0 -Exactly
    }
}

Describe "Get-ProjectsToBuild" {
    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
        DownloadAndImportBcContainerHelper -baseFolder $([System.IO.Path]::GetTempPath())

        Import-Module (Join-Path $PSScriptRoot "../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1" -Resolve) -DisableNameChecking
    }

    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'baseFolder', Justification = 'False positive.')]
        $baseFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
    }

    It 'selects projects using <settingsSource> settings' -TestCases @(
        @{ settingsSource = 'explicit'; expectedProject = 'Project2' }
        @{ settingsSource = 'environment'; expectedProject = 'Project1' }
    ) {
        param($settingsSource, $expectedProject)

        $originalSettings = $env:Settings
        try {
            New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
            New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

            $environmentSettings = @{ fullBuildPatterns = @(); projects = @('Project1'); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
            $env:Settings = ConvertTo-Json $environmentSettings -Depth 99 -Compress
            $expectedEnvironmentSettings = $env:Settings
            $parameters = @{ baseFolder = $baseFolder }
            if ($settingsSource -eq 'explicit') {
                $parameters.settings = @{ projects = @('Project2') }
            }

            $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild @parameters

            $allProjects | Should -BeExactly @($expectedProject)
            $projectsToBuild | Should -BeExactly @($expectedProject)
            $env:Settings | Should -BeExactly $expectedEnvironmentSettings
        }
        finally {
            $env:Settings = $originalSettings
        }
    }

    It 'loads a single project in the root folder' {
        New-Item -Path "$baseFolder/.AL-Go/settings.json" -type File -Force

        # Add AL-Go settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @(".")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @(".")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['.'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "."
        #    ],
        #    "projectsCount":  1,
        #    "buildDimensions":  [
        #       {
    #             "buildMode": "Default",
        #         "project": "."
        #       }
        #    ]
        #  }
        #]
        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @(".")
        $buildOrder[0].projectsCount | Should -BeExactly 1
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "."
    }

    It 'returns default values when no projects are found' {
        # Empty repository: no .AL-Go/settings.json in the base folder or any sub-folder
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @()
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @()

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies.Count | Should -BeExactly 0

        # Build order should contain a single default entry with no projects and no build dimensions
        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @()
        $buildOrder[0].projectsCount | Should -BeExactly 0
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 0
    }

    It 'loads two independent projects with no build modes set' {
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        # Add AL-Go settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Default",
        #         "project": "Project2"
        #    ]
        #  }
        #]
        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"
    }

    It 'loads two independent projects with build modes set' {
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -Value $(@{ buildModes = @("Default", "Clean") } | ConvertTo-Json ) -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -Value $(@{ buildModes = @("Translated") } | ConvertTo-Json ) -type File -Force

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Clean",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Translated",
        #         "project": "Project2"
        #       },
        #    ]
        #  }
        #]
        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 3
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Clean"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[2].buildMode | Should -BeExactly "Translated"
        $buildOrder[0].buildDimensions[2].project | Should -BeExactly "Project2"
    }

    It 'loads correct projects, based on the modified files: single modified file in Project1' {
        # Setup project structure
        $appJson = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'My app'; publisher = 'Contoso'; version = '1.0.0.0' }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appJson) -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        $modifiedFiles = @('Project1/.AL-Go/settings.json')
        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -modifiedFiles $modifiedFiles -buildAllProjects $false

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @("Project1")
        $projectsToBuild | Should -BeExactly @("Project1")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #    ],
        #    "projectsCount":  1,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       }
        #    ]
        #  }
        #]
        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[0].projectsCount | Should -BeExactly 1
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
    }

    It 'loads correct projects, based on the modified files: multiple modified files in Project1 and Project2' {
        # Setup project structure
        $appJson = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'My app'; publisher = 'Contoso'; version = '1.0.0.0' }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appJson) -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        $modifiedFiles = @('Project1/.AL-Go/settings.json', 'Project2/.AL-Go/settings.json')
        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -modifiedFiles $modifiedFiles -buildAllProjects $false

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @("Project1", "Project2")
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Default",
        #         "project": "Project2"
        #       }
        #    ]
        #  }
        #]
        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"
    }

    It 'loads correct projects, based on the modified files: multiple modified files only in Project1' {
        # Setup project structure
        $appJson = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'My app'; publisher = 'Contoso'; version = '1.0.0.0' }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appJson) -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        $modifiedFiles = @('Project1/.AL-Go/settings.json', 'Project1/app/app.json')
        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -modifiedFiles $modifiedFiles -buildAllProjects $false

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @("Project1")
        $projectsToBuild | Should -BeExactly @("Project1")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #    ],
        #    "projectsCount":  1,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       }
        #    ]
        #  }
        #]

        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[0].projectsCount | Should -BeExactly 1
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
    }

    It 'loads correct projects, based on the modified files: no modified files' {
        # Setup project structure
        $appJson = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'My app'; publisher = 'Contoso'; version = '1.0.0.0' }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appJson) -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        $modifiedFiles = @()
        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -modifiedFiles $modifiedFiles -buildAllProjects $true

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Default",
        #         "project": "Project2"
        #       }
        #    ]
        #  }
        #]
        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"
    }

    It 'loads correct projects, based on the modified files: Project1 is modified, fullBuildPatterns is set to .github' {
        # Setup project structure
        $appJson = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'My app'; publisher = 'Contoso'; version = '1.0.0.0' }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appJson) -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        # Add AL-Go settings file
        $alGoSettings = @{ projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false; fullBuildPatterns = @('.github') }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $modifiedFiles = @('Project1/.AL-Go/settings.json')
        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -modifiedFiles $modifiedFiles -buildAllProjects $false

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @("Project1")
        $projectsToBuild | Should -BeExactly @("Project1")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[0].projectsCount | Should -BeExactly 1
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
    }

    It 'loads correct projects, based on the modified files: Project1 is modified, fullBuildPatterns is set to Project1/*' {
        # Setup project structure
        $appJson = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'My app'; publisher = 'Contoso'; version = '1.0.0.0' }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appJson) -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        # Add AL-Go settings file
        $alGoSettings = @{ projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false; fullBuildPatterns = @('Project1/*') }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $modifiedFiles = @('Project1/.AL-Go/settings.json')
        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -modifiedFiles $modifiedFiles

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @("Project1")
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"
    }

    It 'loads independent projects correctly, if useProjectDependencies is set to false' {
        # Two independent projects, no dependencies
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        #Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       }
        #    ]
        #  }
        #]

        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"
    }

    It 'loads independent projects correctly, if useProjectDependencies is set to true' {
        # Two independent projects, no dependencies
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force

        #Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $true }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       }
        #    ]
        #  }
        #]

        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"
    }

    It 'loads dependent projects correctly, if useProjectDependencies is set to false' {
        # Two dependent projects
        $dependencyAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $dependencyAppFile -Depth 10) -type File -Force

        $dependantAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/app/app.json" -Value (ConvertTo-Json $dependantAppFile -Depth 10) -type File -Force

        # Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Default",
        #         "project": "Project2"
        #       }
        #    ]
        #  }
        #]

        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"

        # Test that setting postponeProjectInBuildOrder to true doesn't have any effect when useProjectDependencies is false
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; postponeProjectInBuildOrder = $true; useProjectDependencies = $false }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1",
        #      "Project2"
        #    ],
        #    "projectsCount":  2,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       },
        #       {
        #         "buildMode": "Default",
        #         "project": "Project2"
        #       }
        #    ]
        #  }
        #]

        $buildOrder.Count | Should -BeExactly 1
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project2")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project2"
    }

    It 'loads dependent projects correctly, if useProjectDependencies is set to true' {
        # Two dependent projects
        $dependencyAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $dependencyAppFile -Depth 10) -type File -Force

        $dependantAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/app/app.json" -Value (ConvertTo-Json $dependantAppFile -Depth 10) -type File -Force

        # Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $true }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        # Add settings as environment variable to simulate we've run ReadSettings
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @("Project1")

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1"
        #    ],
        #    "projectsCount":  1,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       }
        #    ]
        #  },
        #  {
        #    "projects":  [
        #      "Project2"
        #    ],
        #    "projectsCount":  1,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project2"
        #       }
        #    ]
        #  }
        #]

        $buildOrder.Count | Should -BeExactly 2
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[0].projectsCount | Should -BeExactly 1
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"

        $buildOrder[1] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[1].projects | Should -BeExactly @("Project2")
        $buildOrder[1].projectsCount | Should -BeExactly 1
        $buildOrder[1].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[1].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[1].buildDimensions[0].project | Should -BeExactly "Project2"

        # Test that setting postponeProjectInBuildOrder to true in the last project in the build order doesn't fail or change anything
        $projectSettings = @{ "postponeProjectInBuildOrder" = $true }
        Set-Content -Path "$baseFolder/Project2/.AL-Go/settings.json" -Value (ConvertTo-Json $projectSettings -Depth 10)

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @("Project1", "Project2")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @("Project1")

        # Build order should have the following structure:
        #[
        #  {
        #    "projects":  [
        #      "Project1"
        #    ],
        #    "projectsCount":  1,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project1"
        #       }
        #    ]
        #  },
        #  {
        #    "projects":  [
        #      "Project2"
        #    ],
        #    "projectsCount":  1,
        #    "buildDimensions":  [
        #       {
        #         "buildMode": "Default",
        #         "project": "Project2"
        #       }
        #    ]
        #  }
        #]

        $buildOrder.Count | Should -BeExactly 2
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[0].projectsCount | Should -BeExactly 1
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"

        $buildOrder[1] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[1].projects | Should -BeExactly @("Project2")
        $buildOrder[1].projectsCount | Should -BeExactly 1
        $buildOrder[1].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[1].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[1].buildDimensions[0].project | Should -BeExactly "Project2"
    }

    It 'loads dependent projects correctly, if useProjectDependencies is set to false in a project setting' {
        # Add three dependent projects
        # Project 1
        # Project 2 depends on Project 1 - useProjectDependencies is set to true from the repo settings
        # Project 3 depends on Project 1, but has useProjectDependencies set to false in the project settings
        $dependencyAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $dependencyAppFile -Depth 10) -type File -Force

        $dependantAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/app/app.json" -Value (ConvertTo-Json $dependantAppFile -Depth 10) -type File -Force

        # Third project that also depends on the first project, but has useProjectDependencies set to false
        $dependantAppFile3 = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd3'; name = 'Third App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project3/.AL-Go/settings.json" -type File -Force
        @{ useProjectDependencies = $false } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "Project3/.AL-Go/settings.json") -Encoding UTF8
        New-Item -Path "$baseFolder/Project3/app/app.json" -Value (ConvertTo-Json $dependantAppFile3 -Depth 10) -type File -Force

        #Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $true }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        # Add settings as environment variable to simulate we've run ReadSettings
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2", "Project3")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @('Project1', 'Project2', 'Project3')

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @("Project1")
        $projectDependencies['Project3'] | Should -BeExactly @()

        # Build order should have the following structure:
        #[
        #{
        #    "buildDimensions": [
        #    {
        #        "projectName": "Project1",
        #        "buildMode": "Default",
        #        "project": "Project1",
        #        "githubRunnerShell": "powershell",
        #        "gitHubRunner": "\"windows-latest\""
        #    },
        #    {
        #        "projectName": "Project3",
        #        "buildMode": "Default",
        #        "project": "Project3",
        #        "githubRunnerShell": "powershell",
        #        "gitHubRunner": "\"windows-latest\""
        #    }
        #    ],
        #    "projectsCount": 2,
        #    "projects": [
        #    "Project1",
        #    "Project3"
        #    ]
        #},
        #{
        #    "buildDimensions": [
        #    {
        #        "projectName": "Project2",
        #        "buildMode": "Default",
        #        "project": "Project2",
        #        "githubRunnerShell": "powershell",
        #        "gitHubRunner": "\"windows-latest\""
        #    }
        #    ],
        #    "projectsCount": 1,
        #    "projects": [
        #    "Project2"
        #    ]
        #}
        #]
        $buildOrder.Count | Should -BeExactly 2
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1", "Project3")
        $buildOrder[0].projectsCount | Should -BeExactly 2
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"
        $buildOrder[0].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[1].project | Should -BeExactly "Project3"

        $buildOrder[1] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[1].projects | Should -BeExactly @("Project2")
        $buildOrder[1].projectsCount | Should -BeExactly 1
        $buildOrder[1].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[1].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[1].buildDimensions[0].project | Should -BeExactly "Project2"
    }

    It 'throws if the calculated build depth is more than the maximum supported' {
        # Two dependent projects
        $dependencyAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $dependencyAppFile -Depth 10) -type File -Force

        $dependantAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/app/app.json" -Value (ConvertTo-Json $dependantAppFile -Depth 10) -type File -Force

        #Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $true }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        # Add settings as environment variable to simulate we've run ReadSettings
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        { Get-ProjectsToBuild -baseFolder $baseFolder -maxBuildDepth 1 } | Should -Throw "The build depth is too deep, the maximum build depth is 1. You need to run 'Update AL-Go System Files' to update the workflows"
    }

    It 'postpones projects if postponeProjectInBuildOrder is set to true' {
        # Add three dependent projects
        # Project 1
        # Project 2 depends on Project 1, has postponeProjectInBuildOrder set to true
        # Project 3 depends on Project 1, has postponeProjectInBuildOrder set to true
        # Project 4 depends on Project 2
        $dependencyAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $dependencyAppFile -Depth 10) -type File -Force

        $dependantAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force
        @{ postponeProjectInBuildOrder = $true } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "Project2/.AL-Go/settings.json") -Encoding UTF8
        New-Item -Path "$baseFolder/Project2/app/app.json" -Value (ConvertTo-Json $dependantAppFile -Depth 10) -type File -Force

        $dependantAppFile3 = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd3'; name = 'Third App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project3/.AL-Go/settings.json" -type File -Force
        @{ postponeProjectInBuildOrder = $true } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "Project3/.AL-Go/settings.json") -Encoding UTF8
        New-Item -Path "$baseFolder/Project3/app/app.json" -Value (ConvertTo-Json $dependantAppFile3 -Depth 10) -type File -Force

        $dependantAppFile4 = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd4'; name = 'Fourth App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project4/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project4/app/app.json" -Value (ConvertTo-Json $dependantAppFile4 -Depth 10) -type File -Force

        #Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $true }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        # Add settings as environment variable to simulate we've run ReadSettings
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2", "Project3", "Project4")
        $modifiedProjects | Should -BeExactly @()
        $projectsToBuild | Should -BeExactly @('Project1', 'Project2', 'Project3', 'Project4')

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @("Project1")
        $projectDependencies['Project3'] | Should -BeExactly @("Project1")
        $projectDependencies['Project4'] | Should -BeExactly @("Project2", "Project1")

        # Build order should have the following structure:
        #[
        #{
        #    "buildDimensions": [
        #    {
        #        "projectName": "Project1",
        #        "buildMode": "Default",
        #        "project": "Project1",
        #        "githubRunnerShell": "powershell",
        #        "gitHubRunner": "\"windows-latest\""
        #    },
        #    ],
        #    "projectsCount": 1,
        #    "projects": [
        #    "Project1"
        #    ]
        #},
        #{
        #    "buildDimensions": [
        #    {
        #        "projectName": "Project2",
        #        "buildMode": "Default",
        #        "project": "Project2",
        #        "githubRunnerShell": "powershell",
        #        "gitHubRunner": "\"windows-latest\""
        #    }
        #    ],
        #    "projectsCount": 1,
        #    "projects": [
        #    "Project2"
        #    ]
        #}
        #{
        #    "buildDimensions": [
        #    {
        #        "projectName": "Project3",
        #        "buildMode": "Default",
        #        "project": "Project3",
        #        "githubRunnerShell": "powershell",
        #        "gitHubRunner": "\"windows-latest\""
        #    },
        #    {
        #        "projectName": "Project4",
        #        "buildMode": "Default",
        #        "project": "Project4",
        #        "githubRunnerShell": "powershell",
        #        "gitHubRunner": "\"windows-latest\""
        #    }
        #    ],
        #    "projectsCount": 2,
        #    "projects": [
        #    "Project3",
        #    "Project4"
        #    ]
        #}
        #]
        $buildOrder.Count | Should -BeExactly 3
        $buildOrder[0] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[0].projectsCount | Should -BeExactly 1
        $buildOrder[0].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[0].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[0].buildDimensions[0].project | Should -BeExactly "Project1"

        $buildOrder[1] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[1].projects | Should -BeExactly @("Project2")
        $buildOrder[1].projectsCount | Should -BeExactly 1
        $buildOrder[1].buildDimensions.Count | Should -BeExactly 1
        $buildOrder[1].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[1].buildDimensions[0].project | Should -BeExactly "Project2"

        $buildOrder[2] | Should -BeOfType System.Collections.Hashtable
        $buildOrder[2].projects | Should -BeExactly @("Project4", "Project3")
        $buildOrder[2].projectsCount | Should -BeExactly 2
        $buildOrder[2].buildDimensions.Count | Should -BeExactly 2
        $buildOrder[2].buildDimensions[0].buildMode | Should -BeExactly "Default"
        $buildOrder[2].buildDimensions[0].project | Should -BeExactly "Project4"
        $buildOrder[2].buildDimensions[1].buildMode | Should -BeExactly "Default"
        $buildOrder[2].buildDimensions[1].project | Should -BeExactly "Project3"
    }

    It 'resolves test project dependencies from projectsToTest setting' {
        # Project1 has an app
        $project1AppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $project1AppFile -Depth 10) -type File -Force

        # TestProject is a test-only project that depends on Project1 via projectsToTest setting
        New-Item -Path "$baseFolder/TestProject/.AL-Go/settings.json" -type File -Force
        @{ projectsToTest = @("Project1") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject/.AL-Go/settings.json") -Encoding UTF8

        # Add settings file
        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "TestProject")
        $projectsToBuild | Should -BeExactly @("Project1", "TestProject")

        $projectDependencies | Should -BeOfType System.Collections.Hashtable
        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['TestProject'] | Should -BeExactly @("Project1")

        # Build order: Project1 first, then TestProject
        $buildOrder.Count | Should -BeExactly 2
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[1].projects | Should -BeExactly @("TestProject")
    }

    It 'resolves test project with transitive dependencies' {
        # Project1 (base) -> Project2 depends on Project1 -> TestProject depends on Project2
        $project1AppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $project1AppFile -Depth 10) -type File -Force

        $project2AppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @(@{id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'} ) }
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/app/app.json" -Value (ConvertTo-Json $project2AppFile -Depth 10) -type File -Force

        # TestProject depends on Project2 (which transitively depends on Project1)
        New-Item -Path "$baseFolder/TestProject/.AL-Go/settings.json" -type File -Force
        @{ projectsToTest = @("Project2") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject/.AL-Go/settings.json") -Encoding UTF8

        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $true }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $allProjects | Should -BeExactly @("Project1", "Project2", "TestProject")

        $projectDependencies['Project1'] | Should -BeExactly @()
        $projectDependencies['Project2'] | Should -BeExactly @("Project1")
        # TestProject should depend on both Project2 AND Project1 (transitive)
        $projectDependencies['TestProject'] | Should -Contain "Project1"
        $projectDependencies['TestProject'] | Should -Contain "Project2"

        # Build order: Project1 first, Project2 second, TestProject last
        $buildOrder.Count | Should -BeExactly 3
        $buildOrder[0].projects | Should -BeExactly @("Project1")
        $buildOrder[1].projects | Should -BeExactly @("Project2")
        $buildOrder[2].projects | Should -BeExactly @("TestProject")
    }

    It 'throws error when test project has buildable app folders' {
        # TestProject has both projectsToTest setting AND an app folder - this should fail

        $appFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appFile -Depth 10) -type File -Force

        New-Item -Path "$baseFolder/TestProject/.AL-Go/settings.json" -type File -Force
        @{ projectsToTest = @("Project1") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject/.AL-Go/settings.json") -Encoding UTF8
        # Add an app folder to the test project - this should be forbidden
        $testAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Bad App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/TestProject/app/app.json" -Value (ConvertTo-Json $testAppFile -Depth 10) -type File -Force

        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        { Get-ProjectsToBuild -baseFolder $baseFolder } | Should -Throw "*must not contain buildable code*"
    }

    It 'throws error when test project has buildable test folders' {
        # TestProject has both projectsToTest setting AND a test folder - this should fail

        $appFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appFile -Depth 10) -type File -Force

        # Add a test folder with an app to the test project
        $testAppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd3'; name = 'Bad Test App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/TestProject/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/TestProject/test/app.json" -Value (ConvertTo-Json $testAppFile -Depth 10) -type File -Force
        @{ projectsToTest = @("Project1"); testFolders = @("test") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject/.AL-Go/settings.json") -Encoding UTF8

        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        { Get-ProjectsToBuild -baseFolder $baseFolder } | Should -Throw "*must not contain buildable code*"
    }

    It 'throws error when one test project depends on another test project' {
        # Project1 is a normal project, TestProject1 and TestProject2 are both test projects
        # TestProject2 tries to depend on TestProject1 - this should fail
        Mock OutputError {} -ModuleName DetermineProjectsToBuild

        $appFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $appFile -Depth 10) -type File -Force

        New-Item -Path "$baseFolder/TestProject1/.AL-Go/settings.json" -type File -Force
        @{ projectsToTest = @("Project1") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject1/.AL-Go/settings.json") -Encoding UTF8

        New-Item -Path "$baseFolder/TestProject2/.AL-Go/settings.json" -type File -Force
        @{ projectsToTest = @("TestProject1") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject2/.AL-Go/settings.json") -Encoding UTF8

        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        { Get-ProjectsToBuild -baseFolder $baseFolder } | Should -Throw
        Should -Invoke OutputError -ModuleName DetermineProjectsToBuild -ParameterFilter { $message -like "*cannot depend on another test project*" }
    }

    It 'throws error when projectsToTest references nonexistent project' {
        # Project1 exists
        Mock OutputError {} -ModuleName DetermineProjectsToBuild

        $project1AppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $project1AppFile -Depth 10) -type File -Force

        # TestProject references NonExistentProject
        New-Item -Path "$baseFolder/TestProject/.AL-Go/settings.json" -type File -Force
        @{ projectsToTest = @("NonExistentProject") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject/.AL-Go/settings.json") -Encoding UTF8

        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        { Get-ProjectsToBuild -baseFolder $baseFolder } | Should -Throw
        Should -Invoke OutputError -ModuleName DetermineProjectsToBuild -ParameterFilter { $message -like "*does not exist*" }
    }

    It 'test project can depend on multiple upstream projects' {
        # Project1 and Project2 are independent
        $project1AppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd1'; name = 'First App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project1/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project1/app/app.json" -Value (ConvertTo-Json $project1AppFile -Depth 10) -type File -Force

        $project2AppFile = @{ id = '83fb8305-4079-415d-a25d-8132f0436fd2'; name = 'Second App'; publisher = 'Contoso'; version = '1.0.0.0'; dependencies = @() }
        New-Item -Path "$baseFolder/Project2/.AL-Go/settings.json" -type File -Force
        New-Item -Path "$baseFolder/Project2/app/app.json" -Value (ConvertTo-Json $project2AppFile -Depth 10) -type File -Force

        # TestProject depends on both Project1 and Project2
        New-Item -Path "$baseFolder/TestProject/.AL-Go/settings.json" -type File -Force
        @{ projectsToTest = @("Project1", "Project2") } | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder "TestProject/.AL-Go/settings.json") -Encoding UTF8

        $alGoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false }
        New-Item -Path "$baseFolder/.github" -type Directory -Force
        $alGoSettings | ConvertTo-Json -Depth 99 -Compress | Out-File (Join-Path $baseFolder ".github/AL-Go-Settings.json") -Encoding UTF8

        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder

        $projectDependencies['TestProject'] | Should -Contain "Project1"
        $projectDependencies['TestProject'] | Should -Contain "Project2"

        # Build order: Project1 and Project2 in first layer (parallel), TestProject in second layer
        $buildOrder.Count | Should -BeExactly 2
        $buildOrder[0].projects | Should -Contain "Project1"
        $buildOrder[0].projects | Should -Contain "Project2"
        $buildOrder[1].projects | Should -BeExactly @("TestProject")
    }

    AfterEach {
        Remove-Item $baseFolder -Force -Recurse
    }
}

Describe "Get-BuildAllProjects" {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot "../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1" -Resolve) -DisableNameChecking
    }

    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'baseFolder', Justification = 'False positive.')]
        $baseFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
    }

    It ('returns false if there are no modified files') {
        # Add AL-Go settings
        $alGoSettings = @{ fullBuildPatterns = @() }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $buildAllProjects = Get-BuildAllProjects -baseFolder $baseFolder
        $buildAllProjects | Should -Be $false
    }

    It ('returns true if any of the modified files matches any of the patterns in fullBuildPatterns setting') {
        # Add AL-Go settings
        $alGoSettings = @{ fullBuildPatterns = @('Project1/*') }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $modifiedFiles = @('Project1/.AL-Go/settings.json', 'Project2/.AL-Go/settings.json')
        $buildAllProjects = Get-BuildAllProjects -baseFolder $baseFolder -modifiedFiles $modifiedFiles
        $buildAllProjects | Should -Be $true
    }

    It ('returns false if the modified files are less than 250 and none of them matches any of the patterns in fullBuildPatterns setting') {
        # Add AL-Go settings
        $alGoSettings = @{ fullBuildPatterns = @('Project1/*') }
        $env:Settings = ConvertTo-Json $alGoSettings -Depth 99 -Compress

        $modifiedFiles = @('Project2/.AL-Go/settings.json', 'Project3/.AL-Go/settings.json')
        $buildAllProjects = Get-BuildAllProjects -baseFolder $baseFolder -modifiedFiles $modifiedFiles
        $buildAllProjects | Should -Be $false
    }

    AfterEach {
        Remove-Item $baseFolder -Force -Recurse
    }
}

Describe "ConvertTo-RepoRelativePath" {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot "../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1" -Resolve) -DisableNameChecking -Force
    }

    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'baseFolder', Justification = 'False positive.')]
        $baseFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
    }

    It 'resolves a standard .\ prefixed folder to a repo-relative path' {
        New-Item -Path "$baseFolder/app" -ItemType Directory -Force | Out-Null
        $result = ConvertTo-RepoRelativePath -folder '.\app' -projectPath $baseFolder -baseFolder $baseFolder
        $result | Should -Be 'app'
    }

    It 'resolves a ../ relative folder to a repo-relative path' {
        # Simulate: baseFolder/src/Apps/MyApp/App exists, project is at baseFolder/build/projects/Proj
        New-Item -Path "$baseFolder/src/Apps/MyApp/App" -ItemType Directory -Force | Out-Null
        $projectPath = (New-Item -Path "$baseFolder/build/projects/Proj" -ItemType Directory -Force).FullName

        $result = ConvertTo-RepoRelativePath -folder '..\..\..\src\Apps\MyApp\App' -projectPath $projectPath -baseFolder $baseFolder
        $sep = [System.IO.Path]::DirectorySeparatorChar
        $result | Should -Be "src${sep}Apps${sep}MyApp${sep}App"
    }

    It 'returns $null for a folder that does not exist on disk' {
        $result = ConvertTo-RepoRelativePath -folder '.\nonexistent' -projectPath $baseFolder -baseFolder $baseFolder
        $result | Should -BeNullOrEmpty
    }

    It 'returns $null for a folder that resolves outside the base folder' {
        # Create a directory above baseFolder and try to reference it
        $parentDir = Split-Path $baseFolder -Parent
        $outsideDir = New-Item -Path (Join-Path $parentDir 'outside-repo') -ItemType Directory -Force
        try {
            $result = ConvertTo-RepoRelativePath -folder '..\outside-repo' -projectPath $baseFolder -baseFolder $baseFolder
            $result | Should -BeNullOrEmpty
        }
        finally {
            Remove-Item $outsideDir -Force -Recurse
        }
    }

    It 'handles baseFolder with trailing separator' {
        New-Item -Path "$baseFolder/app" -ItemType Directory -Force | Out-Null
        $baseFolderWithTrailing = $baseFolder + [System.IO.Path]::DirectorySeparatorChar
        $result = ConvertTo-RepoRelativePath -folder '.\app' -projectPath $baseFolder -baseFolder $baseFolderWithTrailing
        $result | Should -Be 'app'
    }

    It 'handles deeply nested project with multiple ../ segments' {
        New-Item -Path "$baseFolder/src/Common/Shared" -ItemType Directory -Force | Out-Null
        $projectPath = (New-Item -Path "$baseFolder/a/b/c/d/project" -ItemType Directory -Force).FullName

        $result = ConvertTo-RepoRelativePath -folder '..\..\..\..\..\src\Common\Shared' -projectPath $projectPath -baseFolder $baseFolder
        $sep = [System.IO.Path]::DirectorySeparatorChar
        $result | Should -Be "src${sep}Common${sep}Shared"
    }

    AfterEach {
        Remove-Item $baseFolder -Force -Recurse
    }
}

Describe "Get-UnmodifiedAppsFromBaselineWorkflowRun" {
    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
        DownloadAndImportBcContainerHelper -baseFolder $([System.IO.Path]::GetTempPath())

        Import-Module (Join-Path $PSScriptRoot "../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1" -Resolve) -DisableNameChecking -Force

        # Helper to extract the download entries from captured Write-Host output for a given section
        function script:Get-DownloadEntries {
            param([string] $section, [System.Collections.ArrayList] $output)
            $inSection = $false
            $entries = @()
            foreach ($line in $output) {
                if ($line -eq "Download ${section}:") {
                    $inSection = $true
                    continue
                }
                if ($inSection) {
                    if ($line -match '^Download ') { break }
                    $entries += $line
                }
            }
            return $entries
        }
    }

    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'baseFolder', Justification = 'False positive.')]
        $baseFolder = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName

        if (-not (Get-Command 'Trace-Information' -ErrorAction SilentlyContinue)) {
            function global:Trace-Information {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Message', Justification = 'Stub function for testing.')]
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'AdditionalData', Justification = 'Stub function for testing.')]
                param([string]$Message, $AdditionalData)
            }
        }
        $env:GITHUB_API_URL = 'https://api.github.com'
        $env:GITHUB_REPOSITORY = 'test/repo'

        Mock InvokeWebRequest {
            $uri = $args[0]
            if (-not $uri) { $uri = $Uri }
            $content = if ($uri -like '*/actions/runs/*/artifacts*') {
                '{"artifacts":[]}'
            } else {
                '{"head_branch":"main"}'
            }
            return [PSCustomObject]@{ Content = $content }
        } -ModuleName 'Github-Helper'

        $script:capturedOutput = [System.Collections.ArrayList]::new()
        Mock Write-Host { $null = $script:capturedOutput.Add($Object) } -ModuleName 'DetermineProjectsToBuild'
    }

    It 'identifies unmodified apps when appFolders reference paths above the project via ../' {
        $project = 'build/projects/MyProject'
        $projectPath = Join-Path $baseFolder $project

        $repoSettings = @{ fullBuildPatterns = @(); projects = @($project); powerPlatformSolutionFolder = ''; useProjectDependencies = $false; incrementalBuilds = @{ onPull_Request = $true; mode = 'modifiedApps' } }
        New-Item -Path "$baseFolder/.github/AL-Go-Settings.json" -Value (ConvertTo-Json $repoSettings -Depth 10) -type File -Force | Out-Null
        New-Item -Path "$projectPath/.AL-Go/settings.json" -Value (ConvertTo-Json @{ appFolders = @('../../../src/Apps/*/App'); testFolders = @(); bcptTestFolders = @() } -Depth 10) -type File -Force | Out-Null

        @('AppA', 'AppB', 'AppC') | ForEach-Object {
            $app = @{ id = [guid]::NewGuid().ToString(); name = $_; publisher = 'Test'; version = '1.0.0.0'; dependencies = @() }
            New-Item -Path "$baseFolder/src/Apps/$_/App/app.json" -Value (ConvertTo-Json $app -Depth 10) -type File -Force | Out-Null
        }

        $env:Settings = ConvertTo-Json $repoSettings -Depth 99 -Compress

        Push-Location $projectPath
        $resolvedAppFolders = @(Resolve-Path '../../../src/Apps/*/App' -Relative -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_ 'app.json') })
        Pop-Location

        $buildArtifactFolder = Join-Path $projectPath '.buildartifacts'
        New-Item -Path $buildArtifactFolder -ItemType Directory -Force | Out-Null

        $sep = [System.IO.Path]::DirectorySeparatorChar
        Get-UnmodifiedAppsFromBaselineWorkflowRun `
            -token 'fake-token' `
            -settings @{ appFolders = $resolvedAppFolders; testFolders = @(); bcptTestFolders = @() } `
            -baseFolder $baseFolder -project $project -baselineWorkflowRunId '12345' `
            -modifiedFiles @("src${sep}Apps${sep}AppA${sep}App${sep}MyCodeunit.al") `
            -buildArtifactFolder $buildArtifactFolder -buildMode 'Default' -projectPath $projectPath

        $entries = Get-DownloadEntries -section 'appFolders' -output $script:capturedOutput
        $entries | Should -Not -Contain '- None' -Because 'unmodified apps should be identified for download'
        ($entries | Where-Object { $_ -like '*AppB*' }) | Should -Not -BeNullOrEmpty -Because 'AppB is unmodified'
        ($entries | Where-Object { $_ -like '*AppC*' }) | Should -Not -BeNullOrEmpty -Because 'AppC is unmodified'
        ($entries | Where-Object { $_ -like '*AppA*' }) | Should -BeNullOrEmpty -Because 'AppA is modified'
    }

    It 'identifies unmodified apps in a standard layout with .\ prefixed folders' {
        $repoSettings = @{ fullBuildPatterns = @(); projects = @(); powerPlatformSolutionFolder = ''; useProjectDependencies = $false; incrementalBuilds = @{ onPull_Request = $true; mode = 'modifiedApps' } }
        New-Item -Path "$baseFolder/.github/AL-Go-Settings.json" -Value (ConvertTo-Json $repoSettings -Depth 10) -type File -Force | Out-Null
        New-Item -Path "$baseFolder/.AL-Go/settings.json" -Value (ConvertTo-Json @{} -Depth 10) -type File -Force | Out-Null

        @('app1', 'app2') | ForEach-Object {
            $app = @{ id = [guid]::NewGuid().ToString(); name = $_; publisher = 'Test'; version = '1.0.0.0'; dependencies = @() }
            New-Item -Path "$baseFolder/$_/app.json" -Value (ConvertTo-Json $app -Depth 10) -type File -Force | Out-Null
        }

        $env:Settings = ConvertTo-Json $repoSettings -Depth 99 -Compress

        $buildArtifactFolder = Join-Path $baseFolder '.buildartifacts'
        New-Item -Path $buildArtifactFolder -ItemType Directory -Force | Out-Null

        $sep = [System.IO.Path]::DirectorySeparatorChar
        Get-UnmodifiedAppsFromBaselineWorkflowRun `
            -token 'fake-token' `
            -settings @{ appFolders = @('.\app1', '.\app2'); testFolders = @(); bcptTestFolders = @() } `
            -baseFolder $baseFolder -project '' -baselineWorkflowRunId '12345' `
            -modifiedFiles @("app1${sep}MyCodeunit.al") `
            -buildArtifactFolder $buildArtifactFolder -buildMode 'Default' -projectPath $baseFolder

        $entries = Get-DownloadEntries -section 'appFolders' -output $script:capturedOutput
        $entries | Should -Not -Contain '- None' -Because 'unmodified app2 should be identified for download'
        ($entries | Where-Object { $_ -like '*app2*' }) | Should -Not -BeNullOrEmpty -Because 'app2 is unmodified'
        ($entries | Where-Object { $_ -like '*app1*' }) | Should -BeNullOrEmpty -Because 'app1 is modified'
    }

    AfterEach {
        Remove-Item $baseFolder -Force -Recurse
    }
}

Describe "Get-ModifiedFiles" {
    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
        Import-Module (Join-Path $PSScriptRoot "../Actions/DetermineProjectsToBuild/DetermineProjectsToBuild.psm1" -Resolve) -DisableNameChecking -Force
    }

    BeforeEach {
        $env:GITHUB_WORKSPACE = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
        $env:GITHUB_EVENT_PATH = Join-Path $env:GITHUB_WORKSPACE 'event.json'

        Push-Location $env:GITHUB_WORKSPACE
        try {
            Set-Content -Path $env:GITHUB_EVENT_PATH -Value (@{ ref = 'refs/heads/main' } | ConvertTo-Json -Compress) -Encoding UTF8

            git init --quiet | Out-Null
            git config user.email 'test@example.com' | Out-Null
            git config user.name 'Test User' | Out-Null
            git add -A | Out-Null
            git commit --quiet -m 'baseline' | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'baselineSha', Justification = 'False positive.')]
            $baselineSha = git rev-parse HEAD
        }
        finally {
            Pop-Location
        }

        # There is no 'origin' remote in this local-only test repo, so fetching must be skipped
        Mock Invoke-CommandWithRetry {} -ModuleName DetermineProjectsToBuild
    }

    AfterEach {
        Remove-Item $env:GITHUB_WORKSPACE -Force -Recurse -ErrorAction SilentlyContinue
        Remove-Item Env:\GITHUB_WORKSPACE -ErrorAction SilentlyContinue
        Remove-Item Env:\GITHUB_EVENT_PATH -ErrorAction SilentlyContinue
    }

    It 'invokes git diff with core.quotepath disabled and sets console encoding to UTF-8 during the call' {
        $originalEncoding = [Console]::OutputEncoding
        $script:capturedArgs = $null
        $script:capturedEncoding = $null
        Mock RunAndCheck {
            $script:capturedArgs = $args
            $script:capturedEncodingWebName = [Console]::OutputEncoding.WebName
            return @()
        } -ModuleName DetermineProjectsToBuild

        Get-ModifiedFiles -baselineSHA $baselineSha | Out-Null

        $script:capturedArgs -join ' ' | Should -BeLike 'git* -c core.quotepath=false *'
        $script:capturedEncodingWebName | Should -Be ([System.Text.Encoding]::UTF8.WebName)
        [Console]::OutputEncoding | Should -Be $originalEncoding
    }

    It 'restores the original console encoding even when the git diff command fails' {
        $originalEncoding = [Console]::OutputEncoding
        Mock RunAndCheck { throw 'Simulated git failure' } -ModuleName DetermineProjectsToBuild

        { Get-ModifiedFiles -baselineSHA $baselineSha } | Should -Throw

        [Console]::OutputEncoding | Should -Be $originalEncoding
    }

    It 'conservatively includes target-only changes for a diverged PR head with an exact-base queue baseline' {
        Push-Location $env:GITHUB_WORKSPACE
        $savedSettings = $env:Settings
        try {
            RunAndCheck git checkout --quiet -b feature
            New-Item 'PRApp' -ItemType Directory | Out-Null
            Set-Content 'PRApp\feature.al' 'PR change' -Encoding UTF8
            RunAndCheck git add -A
            RunAndCheck git commit --quiet -m 'PR change'
            $prHead = RunAndCheck git rev-parse HEAD
            RunAndCheck git checkout --quiet -b target $baselineSha
            New-Item 'TargetApp' -ItemType Directory | Out-Null
            Set-Content 'TargetApp\target.al' 'Target-only change' -Encoding UTF8
            RunAndCheck git add -A
            RunAndCheck git commit --quiet -m 'Target change'
            $queueSHA = RunAndCheck git rev-parse HEAD
            RunAndCheck git merge --quiet --no-ff feature -m 'Test merge'
            @{ pull_request = @{ head = @{ sha = $prHead }; base = @{ sha = $queueSHA } } } |
                ConvertTo-Json -Depth 4 | Set-Content $env:GITHUB_EVENT_PATH -Encoding UTF8
            $env:Settings = '{"fullBuildPatterns":["TargetApp/*"]}'

            $modifiedFiles = @(Get-ModifiedFiles -baselineSHA $queueSHA)
            $modifiedFiles | Should -Contain (Join-Path 'PRApp' 'feature.al')
            $modifiedFiles | Should -Contain (Join-Path 'TargetApp' 'target.al')
            Get-BuildAllProjects -baseFolder $env:GITHUB_WORKSPACE -modifiedFiles $modifiedFiles | Should -BeTrue
            $mergeDiff = @(RunAndCheck git diff --name-only $queueSHA HEAD)
            $mergeDiff | Should -Be @('PRApp/feature.al')
        }
        finally {
            $env:Settings = $savedSettings
            Pop-Location
        }
    }

    It 'returns umlaut filenames decoded correctly instead of octal-escaped' {
        $fileName = 'Sträuße.al'

        Push-Location $env:GITHUB_WORKSPACE
        try {
            New-Item -Path (Join-Path $env:GITHUB_WORKSPACE $fileName) -ItemType File -Force | Out-Null
            git add -A | Out-Null
            git commit --quiet -m 'add umlaut file' | Out-Null
        }
        finally {
            Pop-Location
        }

        $modifiedFiles = Get-ModifiedFiles -baselineSHA $baselineSha

        $modifiedFiles | Should -Contain $fileName
    }
}
