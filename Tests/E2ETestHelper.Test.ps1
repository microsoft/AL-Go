$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Describe 'E2E private repository support' {
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\e2eTests\e2eTestHelper.psm1') -Force -DisableNameChecking
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $script:originalLocation = Get-Location
    $script:originalEnvironment = @{}
    foreach ($name in @('TEMP', 'TMP', 'TMPDIR', 'GH_TOKEN', 'GITHUB_WORKSPACE', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY', '_scenariosFilter', '_gitHubPackagesTokenAvailable', 'TestUpgradesFromVersion')) {
        $script:originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
    }
}

AfterAll {
    Set-Location $script:originalLocation
    foreach ($name in $script:originalEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $script:originalEnvironment[$name])
    }
}

AfterEach {
    Set-Location $script:originalLocation
    foreach ($name in $script:originalEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $script:originalEnvironment[$name])
    }
}

Describe 'Private E2E repository initialization' {
    BeforeEach {
        $testDirectory = Join-Path $TestDrive ([Guid]::NewGuid().ToString())
        New-Item -Path $testDirectory -ItemType Directory | Out-Null
        Set-Location $testDirectory
        $env:TEMP = $testDirectory
        $env:TMP = $testDirectory
        $env:TMPDIR = $testDirectory
        $env:GH_TOKEN = 'fixture-token'
        $script:operations = [System.Collections.Generic.List[string]]::new()
        $script:downloadPath = ''

        $archiveRoot = Join-Path $testDirectory 'archive'
        foreach ($folder in @('repo-sha', 'repo-sha\Templates\PTE')) {
            $settingsFolder = Join-Path (Join-Path $archiveRoot $folder) '.github'
            New-Item -Path $settingsFolder -ItemType Directory -Force | Out-Null
            '{"type":"PTE"}' | Set-Content -Path (Join-Path $settingsFolder 'AL-Go-Settings.json') -Encoding UTF8
        }
        $script:templateZip = Join-Path $testDirectory 'template.zip'
        [System.IO.Compression.ZipFile]::CreateFromDirectory($archiveRoot, $script:templateZip)

        Mock Start-Sleep -ModuleName e2eTestHelper {}
        Mock Get-Random -ModuleName e2eTestHelper { 0 }
        Mock Write-Host -ModuleName e2eTestHelper {}
        Mock RefreshToken -ModuleName e2eTestHelper {}
        Mock invoke-git -ModuleName e2eTestHelper {
            $script:operations.Add($command)
        }
        Mock invoke-gh -ModuleName e2eTestHelper {
            if ($command -ne 'repo' -or $remaining[0] -ne 'create') {
                throw 'Unexpected GitHub CLI operation'
            }
            $repoName = ($remaining[1] -split '/')[-1]
            New-Item -Path $repoName -ItemType Directory | Out-Null
        }
        Mock InvokeWebRequest -ModuleName e2eTestHelper {
            $script:downloadPath = $outFile
            Copy-Item -LiteralPath $script:templateZip -Destination $outFile
        }
        Mock SetRepositorySecret -ModuleName e2eTestHelper {
            $script:operations.Add("secret:$name")
        }

        SetTokenAndRepository -github -githubOwner 'fixture-org' -repository 'fixture-org/test' -appId '123' -appKey 'fixture-key' -ghTokenWorkflow 'workflow-credential'
        $script:operations.Clear()
    }

    It 'creates a private repository and authenticates a branch archive before provisioning the workflow secret and pushing' {
        CreateAlGoRepository -github -template 'https://github.com/fixture-org/template@feature/test'

        Should -Invoke invoke-gh -ModuleName e2eTestHelper -Times 1 -Exactly -ParameterFilter {
            $command -eq 'repo' -and $remaining[1] -eq 'fixture-org/test' -and '--private' -in $remaining
        }
        Should -Invoke InvokeWebRequest -ModuleName e2eTestHelper -Times 1 -Exactly -ParameterFilter {
            $uri -eq 'https://api.github.com/repos/fixture-org/template/zipball/feature%2Ftest' -and
            $headers.Authorization -eq 'token fixture-token'
        }
        Should -Invoke SetRepositorySecret -ModuleName e2eTestHelper -Times 1 -Exactly -ParameterFilter {
            $repository -eq 'fixture-org/test' -and $name -eq 'GHTOKENWORKFLOW' -and $value -eq 'workflow-credential'
        }
        $script:operations.IndexOf('secret:GHTOKENWORKFLOW') | Should -BeLessThan $script:operations.IndexOf('push')
        Test-Path -LiteralPath $script:downloadPath | Should -BeFalse
    }

    It 'retains public historical template references and explicit visibility overrides' {
        CreateAlGoRepository -github -private:$false -template 'https://github.com/microsoft/AL-Go-PTE@v8.0'

        Should -Invoke invoke-gh -ModuleName e2eTestHelper -Times 1 -Exactly -ParameterFilter {
            $command -eq 'repo' -and '--public' -in $remaining
        }
        Should -Invoke InvokeWebRequest -ModuleName e2eTestHelper -Times 1 -Exactly -ParameterFilter {
            $uri -eq 'https://api.github.com/repos/microsoft/AL-Go-PTE/zipball/v8.0'
        }
    }

    It 'extracts a direct-source template subfolder' {
        CreateAlGoRepository -github -template 'https://github.com/source/AL-Go@main|Templates/PTE'

        Test-Path -LiteralPath '.github\AL-Go-Settings.json' | Should -BeTrue
        Test-Path -LiteralPath 'Templates' | Should -BeFalse
        Should -Invoke InvokeWebRequest -ModuleName e2eTestHelper -Times 1 -Exactly -ParameterFilter {
            $uri -eq 'https://api.github.com/repos/source/AL-Go/zipball/main'
        }
    }

    It 'provisions a configured secret alias before the first push' {
        CreateAlGoRepository -github -template 'https://github.com/fixture-org/template' -addRepoSettings @{ ghTokenWorkflowSecretName = 'E2EWORKFLOW' }

        Should -Invoke SetRepositorySecret -ModuleName e2eTestHelper -Times 1 -Exactly -ParameterFilter {
            $name -eq 'E2EWORKFLOW' -and $value -eq 'workflow-credential'
        }
        $script:operations.IndexOf('secret:E2EWORKFLOW') | Should -BeLessThan $script:operations.IndexOf('push')
    }

    It 'does not provision an explicitly disabled workflow secret' {
        CreateAlGoRepository -github -template 'https://github.com/fixture-org/template' -addRepoSettings @{ ghTokenWorkflowSecretName = '' }

        Should -Invoke SetRepositorySecret -ModuleName e2eTestHelper -Times 0 -Exactly
    }

    It 'fails before creating a repository when workflow credentials are missing' {
        SetTokenAndRepository -github -githubOwner 'fixture-org' -repository 'fixture-org/test' -appId '123' -appKey 'fixture-key'

        { CreateAlGoRepository -github -template 'https://github.com/fixture-org/template' } | Should -Throw '*ALGOAUTHAPP is required*'

        Should -Invoke invoke-gh -ModuleName e2eTestHelper -Times 0 -Exactly
    }

    It 'propagates download failures and removes incomplete archives without pushing' {
        Mock InvokeWebRequest -ModuleName e2eTestHelper {
            $script:downloadPath = $outFile
            'incomplete archive' | Set-Content -LiteralPath $outFile -Encoding UTF8
            throw '404 repository not accessible'
        }

        { CreateAlGoRepository -github -template 'https://github.com/fixture-org/template' } | Should -Throw '*404 repository not accessible*'

        Test-Path -LiteralPath $script:downloadPath | Should -BeFalse
        Should -Invoke SetRepositorySecret -ModuleName e2eTestHelper -Times 0 -Exactly
        Should -Invoke invoke-git -ModuleName e2eTestHelper -Times 0 -Exactly -ParameterFilter { $command -eq 'push' }
    }

    It 'does not push workflows when secret provisioning fails' {
        Mock SetRepositorySecret -ModuleName e2eTestHelper { throw 'Secret access denied' }

        { CreateAlGoRepository -github -template 'https://github.com/fixture-org/template' } | Should -Throw '*Secret access denied*'

        Should -Invoke invoke-git -ModuleName e2eTestHelper -Times 0 -Exactly -ParameterFilter { $command -eq 'push' }
    }
}

Describe 'E2E secret failure propagation' {
    It 'reports a failed GitHub CLI secret write' {
        Mock gh -ModuleName e2eTestHelper { $global:LASTEXITCODE = 1 }
        try {
            { SetRepositorySecret -repository 'fixture-org/test' -name 'GHTOKENWORKFLOW' -value 'fixture-credential' } | Should -Throw '*Failed to set secret GHTOKENWORKFLOW*'
        }
        finally {
            $global:LASTEXITCODE = 0
        }
    }
}

Describe 'E2E scenario selection' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\Actions\CheckForUpdates\yamlclass.ps1')
        $workflow = [Yaml]::Load((Join-Path $PSScriptRoot '..\.github\workflows\E2E.yaml'))
        $analyzeScript = $workflow.Get('jobs:/Analyze:/steps:/- name: Analyze/run: |/').content -join "`n"
        $analyzeScript = $analyzeScript.Replace('${{ needs.Check.outputs.maxParallel }}', '2')
    }

    BeforeEach {
        $env:GITHUB_WORKSPACE = Join-Path $TestDrive ([Guid]::NewGuid().ToString())
        foreach ($scenario in @('GitHubPackages', 'ReferenceDocumentation', 'DisabledScenario')) {
            $scenarioPath = Join-Path $env:GITHUB_WORKSPACE "e2eTests\scenarios\$scenario"
            New-Item -Path $scenarioPath -ItemType Directory -Force | Out-Null
            New-Item -Path (Join-Path $scenarioPath 'runtest.ps1') -ItemType File | Out-Null
        }
        '[{"scenario":"DisabledScenario","reason":"fixture"}]' |
            Set-Content -Path (Join-Path $env:GITHUB_WORKSPACE 'e2eTests\disabled-scenarios.json') -Encoding UTF8
        $env:GITHUB_OUTPUT = Join-Path $env:GITHUB_WORKSPACE 'output'
        $env:GITHUB_STEP_SUMMARY = Join-Path $env:GITHUB_WORKSPACE 'summary'
        $env:TestUpgradesFromVersion = 'v9.0'
        Mock Import-Module {}
        Mock gh { "v9.0`tLatest" }
        Mock Write-Host {}
    }

    It 'selects <expected> with filter <filter> and PAT availability <available>' -TestCases @(
        @{ filter = '*'; available = 'false'; expected = 'ReferenceDocumentation'; skipped = $true }
        @{ filter = '*'; available = 'true'; expected = 'GitHubPackages,ReferenceDocumentation'; skipped = $false }
        @{ filter = 'GitHubPackages'; available = 'false'; expected = ''; skipped = $true }
        @{ filter = 'ReferenceDocumentation'; available = 'false'; expected = 'ReferenceDocumentation'; skipped = $false }
        @{ filter = 'NoMatch'; available = 'true'; expected = ''; skipped = $false }
    ) {
        Param($filter, $available, $expected, $skipped)
        $env:_scenariosFilter = $filter
        $env:_gitHubPackagesTokenAvailable = $available

        & ([scriptblock]::Create($analyzeScript))

        $output = Get-Content -Path $env:GITHUB_OUTPUT -Encoding UTF8
        $matrix = ($output | Where-Object { $_ -like 'scenarios=*' }).Substring(10) | ConvertFrom-Json | ConvertTo-HashTable -recurse
        $selected = @($matrix.matrix.include | ForEach-Object { $_.Scenario })
        ($selected | Sort-Object) -join ',' | Should -Be $expected
        $output | Should -Contain "scenarioCount=$($selected.Count)"
        Test-Path -LiteralPath $env:GITHUB_STEP_SUMMARY | Should -Be $skipped
        if ($skipped) {
            Get-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Raw | Should -Match 'Skipping GitHubPackages.*missing or empty'
            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -like '::Notice::Skipping GitHubPackages*' }
        }
    }
}

Describe 'Reference documentation Pages setup' {
    BeforeAll {
        $scenario = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\e2eTests\scenarios\ReferenceDocumentation\runtest.ps1') -Raw -Encoding UTF8
        $start = $scenario.IndexOf('# Set GitHub Pages in repository')
        $end = $scenario.IndexOf('# Add setting to deploy to GitHub Pages', $start)
        $pagesSetup = [scriptblock]::Create($scenario.Substring($start, $end - $start))
    }

    BeforeEach {
        $repository = 'fixture-org/documentation'
        $script:originalExitCode = $global:LASTEXITCODE
        Mock gh {
            $global:LASTEXITCODE = 0
            if ($args.Count -eq 2) {
                if ($args[1] -like '*/pages') { '{"public":false}' }
                else { '{"private":true}' }
            }
        }
    }

    AfterEach {
        $global:LASTEXITCODE = $script:originalExitCode
    }

    It 'creates Pages without changing visibility and verifies both site and repository stay private' {
        & $pagesSetup

        Should -Invoke gh -Times 3 -Exactly
        Should -Invoke gh -Times 0 -Exactly -ParameterFilter { $args.Count -gt 2 -and $args[2] -eq 'PUT' }
        Should -Invoke gh -Times 1 -Exactly -ParameterFilter {
            $args.Count -eq 2 -and $args[1] -eq "/repos/$repository"
        }
    }

    It 'fails explicitly when Pages cannot be enabled' {
        Mock gh { $global:LASTEXITCODE = 1 } -ParameterFilter { $args.Count -gt 2 -and $args[2] -eq 'POST' }

        { & $pagesSetup } | Should -Throw '*Failed to enable GitHub Pages*'
        Should -Invoke gh -Times 1 -Exactly
    }

    It 'fails setup if the repository is not private' {
        Mock gh {
            $global:LASTEXITCODE = 0
            '{"private":false}'
        } -ParameterFilter { $args.Count -eq 2 -and $args[1] -eq "/repos/$repository" }

        { & $pagesSetup } | Should -Throw '*the source repository must remain private*'
    }

    It 'fails setup if the Pages site is public' {
        Mock gh {
            $global:LASTEXITCODE = 0
            '{"public":true}'
        } -ParameterFilter { $args.Count -eq 2 -and $args[1] -like '*/pages' }

        { & $pagesSetup } | Should -Throw '*the Pages site must remain private*'
    }
}

Describe 'Reference documentation deployment artifacts' {
    BeforeAll {
        $scenario = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\e2eTests\scenarios\ReferenceDocumentation\runtest.ps1') -Raw -Encoding UTF8
        $start = $scenario.IndexOf('$testDocumentation = {')
        $end = $scenario.IndexOf('$appName =', $start)
        Invoke-Expression $scenario.Substring($start, $end - $start)
    }

    BeforeEach {
        $repository = 'fixture-org/documentation'
        $testDirectory = Join-Path $TestDrive ([Guid]::NewGuid().ToString())
        $site = Join-Path $testDirectory 'site'
        $artifactFolder = Join-Path $testDirectory 'artifacts\github-pages'
        New-Item -Path $site, $artifactFolder -ItemType Directory -Force | Out-Null
        Set-Location $testDirectory
        $script:originalExitCode = $global:LASTEXITCODE
        Mock invoke-gh {
            '{"conclusion":"success","jobs":[{"name":"Deploy Reference Documentation","steps":[{"name":"Deploy to GitHub Pages","conclusion":"success"}]}]}'
        }
        Mock Test-ArtifactsFromRun {}
    }

    AfterEach {
        $global:LASTEXITCODE = $script:originalExitCode
    }

    It 'checks the generated root HTML for <header> from the exact deployment run' -TestCases @(
        @{ header = 'Documentation for fixture-org/documentation' }
        @{ header = 'Documentazione per fixture-org/documentation' }
    ) {
        Param($header)
        "<html><body>$header</body></html>" | Set-Content -Path (Join-Path $site 'index.html') -Encoding UTF8
        tar -cf (Join-Path $artifactFolder 'artifact.tar') -C $site .
        $LASTEXITCODE | Should -Be 0

        & $testDocumentation -runid '42' -header $header

        Should -Invoke invoke-gh -Times 1 -Exactly -ParameterFilter {
            $command -eq 'run' -and $remaining[0] -eq 'view' -and $remaining[1] -eq '42' -and $remaining[3] -eq $repository
        }
        Should -Invoke Test-ArtifactsFromRun -Times 1 -Exactly -ParameterFilter {
            $runid -eq '42' -and $folder -eq 'artifacts' -and $expectedArtifacts['github-pages'] -eq 1
        }
    }

    It 'rejects a <conclusion> Pages step even when the workflow succeeds' -TestCases @(
        @{ conclusion = 'skipped' }
        @{ conclusion = 'failure' }
        @{ conclusion = 'cancelled' }
    ) {
        Param($conclusion)
        Mock invoke-gh {
            @{ conclusion = 'success'; jobs = @(@{ name = 'Deploy Reference Documentation'; steps = @(@{ name = 'Deploy to GitHub Pages'; conclusion = $conclusion }) }) } |
                ConvertTo-Json -Depth 10
        }

        { & $testDocumentation -runid '42' -header 'expected' } | Should -Throw '*Pages deployment must succeed*'
        Should -Invoke Test-ArtifactsFromRun -Times 0 -Exactly
    }

    It 'does not accept a header found only in source markdown or another HTML page' {
        '<html>old header</html>' | Set-Content -Path (Join-Path $site 'index.html') -Encoding UTF8
        'expected new header' | Set-Content -Path (Join-Path $site 'index.md') -Encoding UTF8
        '<html>expected new header</html>' | Set-Content -Path (Join-Path $site 'other.html') -Encoding UTF8
        tar -cf (Join-Path $artifactFolder 'artifact.tar') -C $site .
        $LASTEXITCODE | Should -Be 0

        { & $testDocumentation -runid '42' -header 'expected new header' } | Should -Throw
    }

    It 'rejects a missing Pages deployment step' {
        Mock invoke-gh { '{"conclusion":"success","jobs":[]}' }

        { & $testDocumentation -runid '42' -header 'expected' } | Should -Throw '*must include a Pages deployment*'
        Should -Invoke Test-ArtifactsFromRun -Times 0 -Exactly
    }

    It 'reports an unreadable generated homepage rather than using stale HTML' {
        Mock tar { $global:LASTEXITCODE = 1 }

        { & $testDocumentation -runid '42' -header 'expected' } | Should -Throw '*Failed to read the generated homepage*'
    }
}

Describe 'Private E2E template deployment' {
        BeforeAll {
        $env:TEMP = $TestDrive
        $env:TMP = $TestDrive
        $env:TMPDIR = $TestDrive
            Import-Module (Join-Path $PSScriptRoot 'TestActionsHelper.psm1') -DisableNameChecking
            $deploymentScript = GetActionScript -scriptRoot (Join-Path $PSScriptRoot '..\Internal') -scriptName 'Deploy.ps1'
            Invoke-Expression $deploymentScript
        }

        BeforeEach {
            $testDirectory = Join-Path $TestDrive ([Guid]::NewGuid().ToString())
            New-Item -Path $testDirectory -ItemType Directory | Out-Null
            $env:TEMP = $testDirectory
            $env:TMP = $testDirectory
            $env:TMPDIR = $testDirectory
            $env:GITHUB_WORKSPACE = Join-Path $testDirectory 'source'
            foreach ($template in @('Per Tenant Extension', 'AppSource App')) {
                New-Item -Path (Join-Path $env:GITHUB_WORKSPACE "Templates\$template") -ItemType Directory -Force | Out-Null
            }
            Mock Import-Module {}
            Mock Start-Sleep {}
            Mock Write-Host {}
            Mock invoke-git {
                switch ($command) {
                    'clone' { throw 'Fixture repository does not exist yet' }
                    'branch' { 'main' }
                    'rev-parse' { 'fixture-sha' }
                    'config' {
                        if ($remaining[0] -eq '--get') {
                            'https://github.com/source/AL-Go'
                        }
                    }
                }
            }
            Mock invoke-gh {
                if ($command -eq 'auth') {
                    return
                }
                if ($command -ne 'repo' -or $remaining[0] -ne 'create') {
                    throw 'Unexpected GitHub CLI operation'
                }
                New-Item -Path (($remaining[1] -split '/')[-1]) -ItemType Directory | Out-Null
            }
        }

        It 'creates missing templates with <visibility> without changing normal publication' -TestCases @(
            @{ private = $true; visibility = '--private' }
            @{ private = $false; visibility = '--public' }
        ) {
            Param($private, $visibility)

            $expectedVisibility = $visibility
            $parameters = @{
                config = @{
                    githubOwner = 'fixture-org'
                    perTenantExtensionRepo = 'template-PTE'
                    appSourceAppRepo = 'template-AppSource'
                    branch = 'main'
                }
                directCommit = $true
            }
            if ($private) {
                $parameters.private = $true
            }
            Deploy @parameters

            Should -Invoke invoke-gh -Times 2 -Exactly -ParameterFilter {
                $command -eq 'repo' -and $expectedVisibility -in $remaining -and '--clone' -in $remaining
            }
            Should -Invoke invoke-gh -Times 0 -Exactly -ParameterFilter {
                $remaining[1] -like '*Actions'
            }
        }

        Describe 'Private E2E Actions access' {
            BeforeAll {
                $setupRoot = Join-Path $TestDrive 'setup'
                $setupScripts = Join-Path $setupRoot 'e2eTests'
                $deploymentScripts = Join-Path $setupRoot 'Internal'
                New-Item -Path $setupScripts, $deploymentScripts -ItemType Directory | Out-Null
                Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\e2eTests\SetupRepositories.ps1') -Destination $setupScripts
                'Param($config, $DirectCommit, [switch] $private)' |
                    Set-Content -LiteralPath (Join-Path $deploymentScripts 'Deploy.ps1') -Encoding UTF8
                Invoke-Expression (GetActionScript -scriptRoot $setupScripts -scriptName 'SetupRepositories.ps1')
            }

            BeforeEach {
                $env:GITHUB_OUTPUT = Join-Path $TestDrive "$([Guid]::NewGuid()).output"
                $script:originalExitCode = $global:LASTEXITCODE
                Mock Import-Module {}
                Mock Write-Host {}
                Mock gh { $global:LASTEXITCODE = 0 }
            }

            AfterEach {
                $global:LASTEXITCODE = $script:originalExitCode
            }

            It 'shares the private Actions repository with organization workflows' {
                SetupRepositories -githubOwner 'microsoft'

                Should -Invoke gh -Times 1 -Exactly -ParameterFilter {
                    $args[3] -like '/repos/microsoft/*-Actions/actions/permissions/access' -and
                    $args[5] -eq 'access_level=organization'
                }
                Should -Invoke gh -Times 3 -Exactly -ParameterFilter {
                    $args[3] -like '/repos/microsoft/*/actions/permissions' -and
                    $args[5] -eq 'enabled=false'
                }
            }

            It 'does not configure a nonexistent Actions repository for fork deployments' {
                SetupRepositories -githubOwner 'fixture-org'

                Should -Invoke gh -Times 2 -Exactly
                Should -Invoke gh -Times 0 -Exactly -ParameterFilter {
                    $args[3] -like '*-Actions/*'
                }
            }

            It 'fails setup if organization Actions access cannot be enabled' {
                Mock gh { $global:LASTEXITCODE = 1 }

                { SetupRepositories -githubOwner 'microsoft' } | Should -Throw '*Failed to enable organization Actions access*'

                Should -Invoke gh -Times 1 -Exactly
                Test-Path -LiteralPath $env:GITHUB_OUTPUT | Should -BeFalse
            }
        }
    }
}
