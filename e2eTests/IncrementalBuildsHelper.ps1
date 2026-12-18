<#
.SYNOPSIS
Creates the second project (P2) with x*3 apps.
.DESCRIPTION
Creates x apps with a dependency on app1, x apps with a dependency on app2 and x apps with a dependency on app3. None of the apps depend on app4.
.PARAMETER path
Path of the repository.
.PARAMETER x
Number of apps to create for each dependency.
.PARAMETER appIds
Hashtable with the ids of app1, app2 and app3 in P1.
#>
function New-P2Project {
    Param(
        [string] $path,
        [int] $x,
        [hashtable] $appIds
    )

    New-Item -Path (Join-Path $path 'P2') -ItemType Directory | Out-Null
    Copy-Item -Path (Join-Path $path 'P1/.AL-Go') -Destination (Join-Path $path 'P2') -Recurse -Force
    1..$x | ForEach-Object {
        CreateNewAppInFolder -folder (Join-Path $path 'P2') -name ("appx{0:D3}-1" -f $_) -objID (51000+$_*10) -dependencies @( @{ "id" = $appIds.app1; "name" = "app1"; "publisher" = (GetDefaultPublisher); "version" = "1.0.0.0" } ) | Out-Null
        CreateNewAppInFolder -folder (Join-Path $path 'P2') -name ("appx{0:D3}-2" -f $_) -objID (51000+$_*10) -dependencies @( @{ "id" = $appIds.app2; "name" = "app2"; "publisher" = (GetDefaultPublisher); "version" = "1.0.0.0" } ) | Out-Null
        CreateNewAppInFolder -folder (Join-Path $path 'P2') -name ("appx{0:D3}-3" -f $_) -objID (51000+$_*10) -dependencies @( @{ "id" = $appIds.app3; "name" = "app3"; "publisher" = (GetDefaultPublisher); "version" = "1.0.0.0" } ) | Out-Null
    }
}

<#
.SYNOPSIS
Waits for the latest workflow run in the repository to complete and returns it.
.PARAMETER repository
The repository (owner/name).
#>
function Wait-LatestWorkflowRun {
    Param(
        [string] $repository
    )

    Start-Sleep -Seconds 60
    $runs = invoke-gh api /repos/$repository/actions/runs -silent -returnValue | ConvertFrom-Json
    $run = $runs.workflow_runs | Select-Object -First 1
    WaitWorkflow -repository $repository -runid $run.id
    $run
}

<#
.SYNOPSIS
Creates the test repository for the incremental builds scenario and waits for the first CI/CD run.
.DESCRIPTION
Creates a new repository based on the PTE template with one project (P1) and 4 apps. app4 doesn't have any dependencies, app3 is dependent on app2 and app2 is dependent on app1.
Incremental builds, useCompilerFolder, doNotPublishApps and concurrency check in CI/CD are enabled.
Optionally, a second project (P2) with x*3 apps is created as well (see New-P2Project).
.PARAMETER mode
The incremental builds mode to use. If not specified, the default mode is used.
.PARAMETER p2AppCount
If specified, P2 is created with p2AppCount*3 apps.
.OUTPUTS
A hashtable with the repository path (repoPath), the ids of the apps in P1 (appIds) and the first CI/CD run (run).
#>
function New-IncrementalBuildsRepository {
    Param(
        [switch] $github,
        [switch] $linux,
        [string] $repository,
        [string] $template,
        [string] $algoauthapp,
        [string] $mode = '',
        [int] $p2AppCount = 0
    )

    if ($linux) {
        $githubRunner = "ubuntu-latest"
        $githubRunnerShell = "pwsh"
    }
    else {
        $githubRunner = "windows-latest"
        $githubRunnerShell = "powershell"
    }

    $incrementalBuilds = @{ "onPush" = $true }
    if ($mode) {
        $incrementalBuilds.mode = $mode
    }

    # The content script is invoked from within CreateAlGoRepository - the app ids are returned in this hashtable
    $appIds = @{}
    $p2Apps = $p2AppCount
    CreateAlGoRepository `
        -github:$github `
        -linux:$linux `
        -template $template `
        -repository $repository `
        -branch 'main' `
        -projects @('P1') `
        -addRepoSettings @{ "useCompilerFolder" = $true; "doNotPublishApps" = $true; "UseProjectDependencies" = $true; "useApproximateVersion" = $true; "incrementalBuilds" = $incrementalBuilds; "conditionalSettings"=@(@{"workflows"=@("CI/CD");"settings"=@{"workflowConcurrency"=@('group: ${{ github.workflow }}-${{ github.ref }}', 'cancel-in-progress: true')}}); "githubRunner" = $githubRunner; "githubRunnerShell" = $githubRunnerShell } `
        -contentScript {
            Param([string] $path)
            Add-PropertiesToJsonFile -path (Join-Path $path 'P1\.AL-Go\settings.json') -properties @{ "country" = "w1" }
            $appIds.app1 = CreateNewAppInFolder -folder (Join-Path $path 'P1') -name 'app1' -objID 50001
            $appIds.app2 = CreateNewAppInFolder -folder (Join-Path $path 'P1') -name 'app2' -objID 50002 -dependencies @( @{ "id" = $appIds.app1; "name" = "app1"; "publisher" = (GetDefaultPublisher); "version" = "1.0.0.0" } )
            $appIds.app3 = CreateNewAppInFolder -folder (Join-Path $path 'P1') -name 'app3' -objID 50003 -dependencies @( @{ "id" = $appIds.app2; "name" = "app2"; "publisher" = (GetDefaultPublisher); "version" = "1.0.0.0" } )
            $appIds.app4 = CreateNewAppInFolder -folder (Join-Path $path 'P1') -name 'app4' -objID 50004
            if ($p2Apps) {
                New-P2Project -path $path -x $p2Apps -appIds $appIds
            }
        } | Out-Null

    $repoPath = (Get-Location).Path

    # Run Update AL-Go System Files with direct commit
    RunUpdateAlGoSystemFiles -directCommit -wait -templateUrl $template -ghTokenWorkflow $algoauthapp -repository $repository -branch 'main' | Out-Null

    # Wait for CI/CD to complete
    $run = Wait-LatestWorkflowRun -repository $repository

    @{
        "repoPath" = $repoPath
        "appIds" = $appIds
        "run" = $run
    }
}
