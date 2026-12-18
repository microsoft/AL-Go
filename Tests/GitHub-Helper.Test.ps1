Get-Module Github-Helper | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot '..\Actions\Github-Helper.psm1' -Resolve)

Describe "FindLatestSuccessfulCICDRun" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
    }

    BeforeEach {
        $script:responses = [System.Collections.Queue]::new()
        Mock Start-Sleep -ModuleName Github-Helper {}
        Mock Write-Host -ModuleName Github-Helper {}
        Mock CheckBuildJobsInWorkflowRun -ModuleName Github-Helper { $false }
        Mock InvokeWebRequest -ModuleName Github-Helper {
            @{
                Content = @{ workflow_runs = @($script:responses.Dequeue()) } | ConvertTo-Json -Depth 10
            }
        }
    }

    It 'returns only the ID and SHA immediately on success and logs counts' {
        $script:responses.Enqueue(@(@{ id = 42; head_sha = 'baseline-sha'; name = ' CI/CD'; conclusion = 'success' }))

        $result = @(FindLatestSuccessfulCICDRun -repository 'test/repo' -branch 'releases/29.x' -token 'secret-token' -retention 7)

        $result | Should -HaveCount 2
        $result[0] | Should -Be 42
        $result[1] | Should -BeExactly 'baseline-sha'
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 0 -Exactly
        Should -Invoke CheckBuildJobsInWorkflowRun -ModuleName Github-Helper -Times 0 -Exactly
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter {
            $uri -like '*per_page=100&page=1&exclude_pull_requests=true&status=completed&branch=releases%2F29.x&created=%3E*%3A*%3A*'
        }
        Should -Invoke Write-Host -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter {
            $Object -like '*attempt 1/3, page 1: 1 workflow runs, 1 CI/CD runs.'
        }
        Should -Invoke Write-Host -ModuleName Github-Helper -Times 0 -Exactly -ParameterFilter { $Object -like '*secret-token*' }
    }

    It 'retries empty listings and restarts pagination after an ineligible listing' {
        $script:responses.Enqueue(@())
        $script:responses.Enqueue(@(@{ id = 41; head_sha = 'failed'; name = 'CI/CD'; conclusion = 'failure' }))
        $script:responses.Enqueue(@())
        $script:responses.Enqueue(@(@{ id = 42; head_sha = 'baseline-sha'; name = 'CI/CD'; conclusion = 'success' }))

        $result = @(FindLatestSuccessfulCICDRun -repository 'test/repo' -branch 'main' -token 'dummy' -retention 7)

        $result | Should -HaveCount 2
        $result[0] | Should -Be 42
        $result[1] | Should -BeExactly 'baseline-sha'
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 3 -Exactly -ParameterFilter { $uri -like '*&page=1&*' }
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $uri -like '*&page=2&*' }
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $Seconds -eq 5 }
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $Seconds -eq 10 }
    }

    It 'returns zero and an empty SHA after three exhausted attempts without an extra sleep' {
        1..3 | ForEach-Object { $script:responses.Enqueue(@()) }

        $result = @(FindLatestSuccessfulCICDRun -repository 'test/repo' -branch 'main' -token 'dummy' -retention 7)

        $result | Should -HaveCount 2
        $result[0] | Should -Be 0
        $result[1] | Should -BeExactly ''
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 3 -Exactly -ParameterFilter { $uri -like '*&page=1&*' }
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 2 -Exactly
    }

    It 'propagates request failures after retries rather than returning a missing baseline' {
        Mock InvokeWebRequest -ModuleName Github-Helper { throw 'Request failed' }

        { FindLatestSuccessfulCICDRun -repository 'test/repo' -branch 'main' -token 'dummy' -retention 7 } | Should -Throw 'Request failed'

        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 3 -Exactly
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 2 -Exactly
    }

    It 'paginates past unrelated and cancelled runs and accepts successful build jobs in a failed run' {
        $script:responses.Enqueue(@(
            @{ id = 45; head_sha = 'unrelated'; name = 'Other'; conclusion = 'success' }
            @{ id = 44; head_sha = 'cancelled'; name = ' CI/CD'; conclusion = 'cancelled' }
            @{ id = 43; head_sha = 'failed'; name = 'CI/CD'; conclusion = 'failure' }
        ))
        $script:responses.Enqueue(@(@{ id = 42; head_sha = 'baseline-sha'; name = ' CI/CD '; conclusion = 'failure' }))
        Mock CheckBuildJobsInWorkflowRun -ModuleName Github-Helper { $true } -ParameterFilter { $workflowRunId -eq '42' }

        $result = @(FindLatestSuccessfulCICDRun -repository 'test/repo' -branch 'main' -token 'dummy' -retention 7)

        $result | Should -HaveCount 2
        $result[0] | Should -Be 42
        $result[1] | Should -BeExactly 'baseline-sha'
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $uri -like '*&page=2&*' }
        Should -Invoke CheckBuildJobsInWorkflowRun -ModuleName Github-Helper -Times 2 -Exactly
        Should -Invoke CheckBuildJobsInWorkflowRun -ModuleName Github-Helper -Times 0 -Exactly -ParameterFilter { $workflowRunId -in @('44', '45') }
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 0 -Exactly
    }

    It 'uses the specified api_url instead of GITHUB_API_URL for runs and jobs (e.g. local development environment)' {
        $originalApiUrl = $ENV:GITHUB_API_URL
        try {
            Remove-Item Env:GITHUB_API_URL -ErrorAction SilentlyContinue
            $script:responses.Enqueue(@(@{ id = 42; head_sha = 'baseline-sha'; name = 'CI/CD'; conclusion = 'failure' }))
            Mock CheckBuildJobsInWorkflowRun -ModuleName Github-Helper { $true }

            $result = @(FindLatestSuccessfulCICDRun -repository 'test/repo' -branch 'main' -token 'dummy' -retention 7 -api_url 'https://api.contoso.ghe.com')

            $result[0] | Should -Be 42
            Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $uri -like 'https://api.contoso.ghe.com/repos/test/repo/actions/runs?*' }
            Should -Invoke CheckBuildJobsInWorkflowRun -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $api_url -eq 'https://api.contoso.ghe.com' }
        }
        finally {
            $ENV:GITHUB_API_URL = $originalApiUrl
        }
    }
}

Describe "FindSuccessfulMergeQueueRun" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
    }

    It 'requests event, success, SHA and retention filters while retaining completion, workflow and repository checks' {
        $script:queuePage = 0
        Mock InvokeWebRequest -ModuleName Github-Helper {
            if (!$uri.Contains('?')) { return @{ Content = '{"workflow_id":7}' } }
            $script:queuePage++
            $run = @{ id = 42; event = 'merge_group'; status = 'completed'; conclusion = 'success'; head_sha = 'parent'; workflow_id = 7; repository = @{ full_name = 'test/repo' } }
            if ($script:queuePage -eq 1) {
                $runs = @('incomplete', 'wrong-workflow', 'wrong-repository') | ForEach-Object {
                    $invalid = $run.Clone()
                    switch ($_) {
                        'incomplete' { $invalid.status = 'in_progress' }
                        'wrong-workflow' { $invalid.workflow_id = 8 }
                        'wrong-repository' { $invalid.repository = @{ full_name = 'fork/repo' } }
                    }
                    $invalid
                }
            }
            else { $runs = @($run) }
            @{ Content = @{ workflow_runs = @($runs) } | ConvertTo-Json -Depth 10 }
        }
        $run = FindSuccessfulMergeQueueRun -token 'dummy' -headSHA 'parent' -retention 7 -repository 'test/repo' -api_url 'https://api.github.com'
        $run | Should -BeOfType ([PSCustomObject])
        $run.id | Should -Be 42
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 2 -Exactly -ParameterFilter {
            $uri -like 'https://api.github.com/repos/test/repo/actions/workflows/7/runs?event=merge_group&status=success&head_sha=parent&created=%3E*&per_page=100&page=*'
        }
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter {
            $uri -like '*/workflows/7/runs?event=merge_group&status=success&head_sha=parent&created=*&per_page=100&page=2'
        }
    }

    It 'returns no baseline for an empty listing and does not hide request errors' {
        Mock InvokeWebRequest -ModuleName Github-Helper {
            if (!$uri.Contains('?')) { return @{ Content = '{"workflow_id":7}' } }
            @{ Content = '{"workflow_runs":[]}' }
        }
        FindSuccessfulMergeQueueRun -token 'dummy' -headSHA 'parent' -retention 7 -repository 'test/repo' -api_url 'https://api.github.com' | Should -BeNullOrEmpty
        Mock Invoke-CommandWithRetry -ModuleName Github-Helper { throw 'Request failed' }
        { FindSuccessfulMergeQueueRun -token 'dummy' -headSHA 'parent' -retention 7 -repository 'test/repo' -api_url 'https://api.github.com' } | Should -Throw 'Request failed'
    }
}

Describe "GetArtifactsFromWorkflowRun page reuse" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
    }
    BeforeEach {
        InModuleScope Github-Helper { $script:WorkflowRunBranchCache = @{} }
        Mock Write-Host -ModuleName Github-Helper {}
        Mock InvokeWebRequest -ModuleName Github-Helper {
            if ($uri -notlike '*/artifacts?*') { return @{ Content = '{"head_branch":"queue/branch"}' } }
            $page = [int]([regex]::Match($uri, '&page=(\d+)').Groups[1].Value)
            $pageArtifacts = @()
            if ($page -le $script:artifactResponses.Count) { $pageArtifacts = @($script:artifactResponses[$page - 1]) }
            @{ Content = @{ artifacts = $pageArtifacts } | ConvertTo-Json -Depth 5 }
        }
        $script:artifactResponses = @(
            @(
                @{ id = 1; name = 'P_Sub-queue_branch-Apps-1.0.0.1'; expired = $false }
                @{ id = 2; name = 'P_Sub-queue_branch-Apps-1.0.0.2'; expired = $false }
                @{ id = 3; name = 'P_Sub-queue_branch-TestApps-1.0.0.1'; expired = $false }
                @{ id = 4; name = 'P_Sub-queue_branch-TestApps-1.0.0.2'; expired = $true; expired_at = 'yesterday' }
                @{ id = 6; name = 'P_Sub-queue_branch-BuildOutput-PR-1'; expired = $false }
                @{ id = 7; name = 'P_Sub-queue_branch-BuildOutput-PR-2'; expired = $false }
                @{ id = 8; name = 'P_Sub-queue_branch-CleanApps-1.0.0.1'; expired = $false }
                @{ id = 9; name = 'P_Sub-other_branch-Apps-1.0.0.1'; expired = $false }
                @{ id = 10; name = 'Other-queue_branch-Apps-1.0.0.1'; expired = $false }
            ),
            @(@{ id = 5; name = 'P_Sub-queue_branch-Apps-1.0.0.3'; expired = $false }),
            @()
        )
    }

    It 'preserves matching, per-page version grouping, expiration and ambiguity without refetching shared pages' {
        $pages = @{}
        foreach ($case in @(
            @{ mask = 'Apps'; ids = @(2, 5); expired = @() },
            @{ mask = 'TestApps'; ids = @(); expired = @(4) },
            @{ mask = 'BuildOutput'; ids = @(6, 7); expired = @() },
            @{ mask = 'CleanApps'; ids = @(8); expired = @() },
            @{ mask = 'Missing'; ids = @(); expired = @() }
        )) {
            $parameters = @{ workflowRun = '42'; token = 'dummy'; api_url = 'https://api.github.com'; repository = 'test/repo'; mask = $case.mask; projects = 'P/Sub' }
            $uncachedExpired = @()
            $cachedExpired = @()
            $uncached = @(GetArtifactsFromWorkflowRun @parameters -expiredArtifacts ([ref]$uncachedExpired))
            $cached = @(GetArtifactsFromWorkflowRun @parameters -expiredArtifacts ([ref]$cachedExpired) -artifactPages $pages)
            (@($uncached | ForEach-Object id) -join ',') | Should -Be ($case.ids -join ',')
            (@($cached | ForEach-Object id) -join ',') | Should -Be ($case.ids -join ',')
            (@($uncachedExpired | ForEach-Object id) -join ',') | Should -Be ($case.expired -join ',')
            (@($cachedExpired | ForEach-Object id) -join ',') | Should -Be ($case.expired -join ',')
        }
        # Five ordinary calls still fetch three pages each; all shared calls together fetch three.
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 18 -Exactly -ParameterFilter { $uri -like '*/artifacts?*' }
        $pages.Count | Should -Be 3
    }

    It 'reuses an empty inventory but does not share it with another run or another invocation' {
        $script:artifactResponses = @()
        $pages = @{}
        foreach ($mask in @('Apps', 'TestApps')) {
            @(GetArtifactsFromWorkflowRun -workflowRun '42' -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -mask $mask -projects 'P/Sub' -artifactPages $pages) | Should -HaveCount 0
        }
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $uri -like '*/artifacts?*' }
        GetArtifactsFromWorkflowRun -workflowRun '43' -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -mask 'Apps' -projects 'P/Sub' -artifactPages $pages
        GetArtifactsFromWorkflowRun -workflowRun '42' -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -mask 'Apps' -projects 'P/Sub' -artifactPages @{}
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 3 -Exactly -ParameterFilter { $uri -like '*/artifacts?*' }
    }
}

Describe "CheckBuildJobsInWorkflowRun" {
    It 'uses the specified api_url instead of GITHUB_API_URL' {
        $originalApiUrl = $ENV:GITHUB_API_URL
        try {
            Remove-Item Env:GITHUB_API_URL -ErrorAction SilentlyContinue
            Mock Write-Host -ModuleName Github-Helper {}
            Mock InvokeWebRequest -ModuleName Github-Helper {
                if ($uri -like '*&page=1') { @{ Content = '{"jobs":[{"name":"Build Project1","conclusion":"success"}]}' } }
                else { @{ Content = '{"jobs":[]}' } }
            }

            CheckBuildJobsInWorkflowRun -headers @{} -repository 'test/repo' -workflowRunId '42' -api_url 'https://api.contoso.ghe.com' | Should -BeTrue

            Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 2 -Exactly -ParameterFilter { $uri -like 'https://api.contoso.ghe.com/repos/test/repo/actions/runs/42/jobs?*' }
        }
        finally {
            $ENV:GITHUB_API_URL = $originalApiUrl
        }
    }
}

Describe "GetReleaseNotes" {
    It 'returns the response content so that non-ASCII characters survive ConvertFrom-Json' {
        # Build the text from code points so the test does not depend on the encoding of this file
        $expectedBody = "Pr$([char]0xFC)fung f$([char]0xFC)r Gr$([char]0xF6)$([char]0xDF)e $([char]0xC4)$([char]0xD6)$([char]0xDC) $([char]0x201E)Test$([char]0x201C)"
        $json = @{ name = 'v1.0.0'; body = $expectedBody } | ConvertTo-Json -Compress
        Mock Write-Host -ModuleName Github-Helper {}
        Mock InvokeWebRequest -ModuleName Github-Helper {
            # Emulates Windows PowerShell 5.1: converting the response object to a string replaces non-ASCII characters with '?'
            $response = [pscustomobject]@{ Content = $json }
            $response | Add-Member -MemberType ScriptMethod -Name ToString -Value { $this.Content -replace '[^\u0000-\u007F]', '?' } -Force
            $response
        }

        $releaseNotes = GetReleaseNotes -token 'token' -repository 'test/repo' -api_url 'https://api.github.com' -tag_name '1.0.0' | ConvertFrom-Json

        $releaseNotes.body | Should -BeExactly $expectedBody
        Should -Invoke InvokeWebRequest -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $method -eq 'POST' -and $uri -eq 'https://api.github.com/repos/test/repo/releases/generate-notes' }
    }
}

Describe "GetGitHubAppAuthToken" {
    BeforeEach {
        $script:installationResponses = [System.Collections.Queue]::new()
        $script:tokenResponses = [System.Collections.Queue]::new()
        Mock Start-Sleep -ModuleName Github-Helper {}
        Mock Write-Host -ModuleName Github-Helper {}
        Mock Write-Warning -ModuleName Github-Helper {}
        Mock GenerateJwtForTokenRequest -ModuleName Github-Helper { 'jwt' }
        Mock Invoke-RestMethod -ModuleName Github-Helper -ParameterFilter { $Method -eq 'GET' } {
            $response = $script:installationResponses.Dequeue()
            if ($response -is [System.Exception]) { throw $response }
            $response
        }
        Mock Invoke-RestMethod -ModuleName Github-Helper -ParameterFilter { $Method -eq 'POST' } {
            $response = $script:tokenResponses.Dequeue()
            if ($response -is [System.Exception]) { throw $response }
            $response
        }
    }

    It 'retries a transient failure of the installation lookup' {
        $script:installationResponses.Enqueue([System.Exception]::new('Response status code does not indicate success: 404 (Not Found).'))
        $script:installationResponses.Enqueue(@{ access_tokens_url = 'https://api.github.com/app/installations/1/access_tokens' })
        $script:tokenResponses.Enqueue(@{ token = 'installation-token' })

        GetGitHubAppAuthToken -gitHubAppClientId 'clientId' -privateKey 'key' -api_url 'https://api.github.com' -repository 'test/repo' | Should -BeExactly 'installation-token'

        Should -Invoke Invoke-RestMethod -ModuleName Github-Helper -Times 2 -Exactly -ParameterFilter { $Method -eq 'GET' -and $Uri -eq 'https://api.github.com/repos/test/repo/installation' }
        Should -Invoke Invoke-RestMethod -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $Method -eq 'POST' }
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 1 -Exactly
    }

    It 'retries a transient failure of the token request' {
        $script:installationResponses.Enqueue(@{ access_tokens_url = 'https://api.github.com/app/installations/1/access_tokens' })
        $script:tokenResponses.Enqueue([System.Exception]::new('Response status code does not indicate success: 502 (Bad Gateway).'))
        $script:tokenResponses.Enqueue(@{ token = 'installation-token' })

        GetGitHubAppAuthToken -gitHubAppClientId 'clientId' -privateKey 'key' -api_url 'https://api.github.com' -repository 'test/repo' | Should -BeExactly 'installation-token'

        Should -Invoke Invoke-RestMethod -ModuleName Github-Helper -Times 1 -Exactly -ParameterFilter { $Method -eq 'GET' }
        Should -Invoke Invoke-RestMethod -ModuleName Github-Helper -Times 2 -Exactly -ParameterFilter { $Method -eq 'POST' -and $Uri -eq 'https://api.github.com/app/installations/1/access_tokens' }
    }

    It 'propagates the installation lookup failure after three attempts' {
        1..3 | ForEach-Object { $script:installationResponses.Enqueue([System.Exception]::new('Response status code does not indicate success: 404 (Not Found).')) }

        { GetGitHubAppAuthToken -gitHubAppClientId 'clientId' -privateKey 'key' -api_url 'https://api.github.com' -repository 'test/repo' } | Should -Throw '*404 (Not Found)*'

        Should -Invoke Invoke-RestMethod -ModuleName Github-Helper -Times 3 -Exactly -ParameterFilter { $Method -eq 'GET' }
        Should -Invoke Invoke-RestMethod -ModuleName Github-Helper -Times 0 -Exactly -ParameterFilter { $Method -eq 'POST' }
        Should -Invoke Start-Sleep -ModuleName Github-Helper -Times 2 -Exactly
    }
}

Describe "GitHub-Helper Tests" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1')
    }

    It 'Get-ContentLF reads a literal path containing wildcard characters' {
        $literalFile = Join-Path $TestDrive 'settings[1].json'
        $wildcardMatch = Join-Path $TestDrive 'settings1.json'
        Set-Content -LiteralPath $literalFile -Value "correct content"
        Set-Content -LiteralPath $wildcardMatch -Value "wrong content"

        Get-ContentLF -path $literalFile | Should -Be "correct content"
    }

    It 'Set-ContentLF writes to a literal path containing wildcard characters' {
        $literalFile = Join-Path $TestDrive 'settings[1].json'
        $wildcardMatch = Join-Path $TestDrive 'settings1.json'
        Set-Content -LiteralPath $literalFile -Value "unchanged content"
        Set-Content -LiteralPath $wildcardMatch -Value "unchanged content"

        Set-ContentLF -path $literalFile -content "changed content"

        Get-ContentLF -path $literalFile | Should -Be "changed content"
        Get-ContentLF -path $wildcardMatch | Should -Be "unchanged content"
    }

    It 'SemVerStrToSemVerObj/SemVerObjToSemVerStr' {
        { SemVerStrToSemVerObj -semVerStr 'not semver' } | Should -Throw
        { SemVerStrToSemVerObj -semVerStr '' } | Should -Throw
        { SemVerStrToSemVerObj -semVerStr 'v1.2' } | Should -Throw
        { SemVerStrToSemVerObj -semVerStr '1.2' } | Should -Throw

        SemVerStrToSemVerObj -semVerStr 'v1.2.3' | SemVerObjToSemVerStr | Should -Be 'v1.2.3'
        SemVerStrToSemVerObj -semVerStr '1.2.3' | SemVerObjToSemVerStr | Should -Be '1.2.3'
        SemVerStrToSemVerObj -semVerStr '1.2.0' | SemVerObjToSemVerStr | Should -Be '1.2.0'
        SemVerStrToSemVerObj -semVerStr 'v1.2' -allowMajorMinorOnly | SemVerObjToSemVerStr | Should -Be 'v1.2.0'
        SemVerStrToSemVerObj -semVerStr '1.2' -allowMajorMinorOnly | SemVerObjToSemVerStr | Should -Be '1.2.0'
        SemVerStrToSemVerObj -semVerStr 'v1.2.3-alpha.1' -allowMajorMinorOnly | SemVerObjToSemVerStr | Should -Be 'v1.2.3-alpha.1'
        SemVerStrToSemVerObj -semVerStr 'v1.2.3-alpha.1.2.3.beta' -allowMajorMinorOnly | SemVerObjToSemVerStr | Should -Be 'v1.2.3-alpha.1.2.3.beta'
        SemVerStrToSemVerObj -semVerStr 'v1.2-beta' -allowMajorMinorOnly | SemVerObjToSemVerStr | Should -Be 'v1.2.0-beta'
        SemVerStrToSemVerObj -semVerStr 'v1.2-beta-1' -allowMajorMinorOnly | SemVerObjToSemVerStr | Should -Be 'v1.2.0-beta-1'

        { SemVerStrToSemVerObj -semVerStr 'v1.2.3-alpha.1.2.3.beta.5' } | Should -Throw
        { SemVerStrToSemVerObj -semVerStr 'v1.2.3-alpha.1.2.zzzz.beta.5' } | Should -Throw

        CompareSemVerStrs -semVerStr1 '1.0.0' -semVerStr2 '1.0.0' | Should -Be 0
        CompareSemVerStrs -semVerStr1 'v3.2.1' -semVerStr2 '3.2.1' | Should -Be 0
        CompareSemVerStrs -semVerStr1 '1.0.0' -semVerStr2 '1.0.0' | Should -Be 0
        CompareSemVerStrs -semVerStr1 '1.0.0' -semVerStr2 '1.0.1' | Should -Be -1
        CompareSemVerStrs -semVerStr1 '1.0.0' -semVerStr2 '1.1.0' | Should -Be -1
        CompareSemVerStrs -semVerStr1 '1.0.0' -semVerStr2 '2.0.0' | Should -Be -1
        CompareSemVerStrs -semVerStr1 '2.0.1' -semVerStr2 '2.0.0' | Should -Be 1
        CompareSemVerStrs -semVerStr1 '2.1.0' -semVerStr2 '2.0.0' | Should -Be 1
        CompareSemVerStrs -semVerStr1 '2.0.0' -semVerStr2 '20.0.0' | Should -Be -1
        CompareSemVerStrs -semVerStr1 '2.10.0' -semVerStr2 '2.1.0' | Should -Be 1
        CompareSemVerStrs -semVerStr1 '2.10.2' -semVerStr2 '2.10.20' | Should -Be -1
        CompareSemVerStrs -semVerStr1 '2.0.0' -semVerStr2 '2.0.0-alpha' | Should -Be 1
        CompareSemVerStrs -semVerStr1 '2.0.0-alpha' -semVerStr2 '2.0.0-beta' | Should -Be -1
        CompareSemVerStrs -semVerStr1 '1.2.3-alpha.1.2.3.beta' -semVerStr2 'v1.2.3-alpha.1.2.3.alpha' | Should -Be 1
    }

    It 'GetLatestRelease handles releases/26.x branch' {
        # Mock GetReleases to return a list of releases (using -ModuleName to mock within the module)
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '26.3.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '26.2.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.1.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.0.0'; prerelease = $false; draft = $false }
            )
        }

        # Test releases/26.x branch - should find the latest 26.x release (26.3.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26.x'
        $result.tag_name | Should -Be '26.3.0'

        # Test releases/26 branch - should find the latest 26.x release (26.3.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26'
        $result.tag_name | Should -Be '26.3.0'

        # Test releases/25 branch - should find the latest 25.x release (25.1.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/25'
        $result.tag_name | Should -Be '25.1.0'
    }

    It 'GetLatestRelease handles releases/26.3 branch (major.minor)' {
        # Mock GetReleases to return a list of releases
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '26.3.5'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '26.3.4'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '26.2.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.1.0'; prerelease = $false; draft = $false }
            )
        }

        # Test releases/26.3 branch - should find the latest 26.3.x release (26.3.5)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26.3'
        $result.tag_name | Should -Be '26.3.5'
    }

    It 'GetLatestRelease handles main branch (non-release branch)' {
        # Mock GetReleases to return a list of releases
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '26.3.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.1.0'; prerelease = $false; draft = $false }
            )
        }

        # Test main branch - should return the latest overall release
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'main'
        $result.tag_name | Should -Be '26.3.0'
    }

    It 'GetLatestRelease returns null when no matching release found' {
        # Mock GetReleases to return a list of releases
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '25.0.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '24.0.0'; prerelease = $false; draft = $false }
            )
        }

        # Test releases/26.x branch - no 26.x releases exist
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26.x'
        $result | Should -Be $null
    }

    It 'GetLatestRelease handles release/26.x branch (singular form)' {
        # Mock GetReleases to return a list of releases
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '26.3.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.1.0'; prerelease = $false; draft = $false }
            )
        }

        # Test release/26.x branch (singular form) - should also work
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'release/26.x'
        $result.tag_name | Should -Be '26.3.0'
    }

    It 'GetLatestRelease falls back to overall latest release for invalid version format' {
        # Mock GetReleases to return a list of releases
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '26.3.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.1.0'; prerelease = $false; draft = $false }
            )
        }

        # Test with invalid version format - should fall back to overall latest release
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/abc'
        $result.tag_name | Should -Be '26.3.0'

        # Test with just ".x" - should fall back to overall latest release
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/.x'
        $result.tag_name | Should -Be '26.3.0'
    }

    It 'GetLatestRelease ignores prerelease and draft releases when filtering by major version' {
        # Mock GetReleases to return a list of releases including prereleases and drafts
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '26.5.0'; prerelease = $true; draft = $false }  # prerelease - should be ignored
                [PSCustomObject]@{ tag_name = '26.4.0'; prerelease = $false; draft = $true }  # draft - should be ignored
                [PSCustomObject]@{ tag_name = '26.3.0'; prerelease = $false; draft = $false } # valid - should be selected
                [PSCustomObject]@{ tag_name = '26.2.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.1.0'; prerelease = $false; draft = $false }
            )
        }

        # Test releases/26.x branch - should find the latest non-prerelease, non-draft 26.x release (26.3.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26.x'
        $result.tag_name | Should -Be '26.3.0'

        # Test releases/26 branch - should also find 26.3.0, ignoring prerelease and draft
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26'
        $result.tag_name | Should -Be '26.3.0'
    }

    It 'GetLatestRelease handles v-prefixed tags correctly' {
        # Mock GetReleases to return a list of releases with 'v' prefixed tags
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = 'v26.3.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = 'v26.2.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = 'v25.1.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = 'v25.0.0'; prerelease = $false; draft = $false }
            )
        }

        # Test releases/26.x branch - should find the latest v26.x release (v26.3.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26.x'
        $result.tag_name | Should -Be 'v26.3.0'

        # Test releases/26 branch - should find the latest v26.x release (v26.3.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26'
        $result.tag_name | Should -Be 'v26.3.0'

        # Test releases/25 branch - should find the latest v25.x release (v25.1.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/25'
        $result.tag_name | Should -Be 'v25.1.0'
    }

    It 'GetLatestRelease handles mixed prefixed and non-prefixed tags' {
        # Mock GetReleases to return a mix of 'v' prefixed and non-prefixed tags
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = 'v26.3.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '26.2.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = 'v25.1.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '25.0.0'; prerelease = $false; draft = $false }
            )
        }

        # Test releases/26.x branch - should find the latest 26.x release (v26.3.0, which is first)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/26.x'
        $result.tag_name | Should -Be 'v26.3.0'

        # Test releases/25.x branch - should find the latest 25.x release (v25.1.0)
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/25.x'
        $result.tag_name | Should -Be 'v25.1.0'
    }

    It 'GetLatestRelease handles alternative branch naming formats' {
        # Mock GetReleases to return a list of releases
        Mock GetReleases -ModuleName Github-Helper {
            return @(
                [PSCustomObject]@{ tag_name = '27.2.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '27.1.0'; prerelease = $false; draft = $false }
                [PSCustomObject]@{ tag_name = '26.3.0'; prerelease = $false; draft = $false }
            )
        }

        # Test releases/27x branch (without dot) - should find the latest 27.x release
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/27x'
        $result.tag_name | Should -Be '27.2.0'

        # Test releases/v27 branch (with v prefix) - should find the latest 27.x release
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/v27'
        $result.tag_name | Should -Be '27.2.0'

        # Test releases/v27.x branch (with v prefix and .x suffix) - should find the latest 27.x release
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/v27.x'
        $result.tag_name | Should -Be '27.2.0'

        # Test releases/v26x branch (with v prefix and x suffix without dot) - should find the latest 26.x release
        $result = GetLatestRelease -token 'dummy' -api_url 'https://api.github.com' -repository 'test/repo' -ref 'releases/v26x'
        $result.tag_name | Should -Be '26.3.0'
    }

    It 'GetDependencies resolves .app files when the dependency folder path contains a glob metacharacter (])' {
        # A branch name may contain ']' (git forbids '[' but allows ']'), which ends up in the
        # downloaded dependency folder name. GetDependencies must enumerate that folder with
        # -LiteralPath; using -Path would treat ']' as a wildcard and return the folder itself
        # instead of the .app files inside it.
        $saveToPath = (New-Item -ItemType Directory -Path (Join-Path $([System.IO.Path]::GetTempPath()) $([System.IO.Path]::GetRandomFileName()))).FullName
        try {
            $branch = 'bugs_Bug-638182--master]-Postserviceorder'
            $depFolder = New-Item -ItemType Directory -Path (Join-Path $saveToPath "MyProj-$branch-Apps-PR1-20260709")
            [System.IO.File]::WriteAllBytes((Join-Path $depFolder "App1.app"), [byte[]](1, 2, 3))
            [System.IO.File]::WriteAllBytes((Join-Path $depFolder "App2.app"), [byte[]](4, 5, 6))

            $probingPath = [PSCustomObject]@{
                release_status = 'thisBuild'
                buildMode      = 'Default'
                projects       = 'MyProj'
                branch         = $branch
                repo           = 'https://github.com/test/repo'
            }

            $result = @(GetDependencies -probingPathsJson $probingPath -saveToPath $saveToPath -masks @('Apps'))

            $result | Should -HaveCount 2
            $result | ForEach-Object { $_ | Should -BeLike '*.app' }
            $result | Should -Contain (Join-Path $depFolder "App1.app")
            $result | Should -Contain (Join-Path $depFolder "App2.app")
        }
        finally {
            Remove-Item -Path $saveToPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
