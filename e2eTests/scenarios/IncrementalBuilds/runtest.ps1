[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'Global vars used for local test execution only.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'All scenario tests have equal parameter set.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '', Justification = 'Secrets are transferred as plain text.')]
Param(
    [switch] $github,
    [switch] $linux,
    [string] $githubOwner = $global:E2EgithubOwner,
    [string] $repoName = [System.IO.Path]::GetFileNameWithoutExtension([System.IO.Path]::GetTempFileName()),
    [string] $e2eAppId,
    [string] $e2eAppKey,
    [string] $algoauthapp = ($global:SecureALGOAUTHAPP | Get-PlainText),
    [string] $pteTemplate = $global:pteTemplate,
    [string] $appSourceTemplate = $global:appSourceTemplate,
    [string] $adminCenterApiCredentials = ($global:SecureadminCenterApiCredentials | Get-PlainText),
    [string] $azureCredentials = ($global:SecureAzureCredentials | Get-PlainText),
    [string] $githubPackagesToken = ($global:SecureGitHubPackagesToken | Get-PlainText)
)

Write-Host -ForegroundColor Yellow @'
#  _____                                          _        _   _           _ _     _
# |_   _|                                        | |      | | | |         (_) |   | |
#   | |  _ __   ___ _ __ ___ _ __ ___   ___ _ __ | |_ __ _| | | |__  _   _ _| | __| |___
#   | | | '_ \ / __| '__/ _ \ '_ ` _ \ / _ \ '_ \| __/ _` | | | '_ \| | | | | |/ _` / __|
#  _| |_| | | | (__| | |  __/ | | | | |  __/ | | | || (_| | | | |_) | |_| | | | (_| \__ \
# |_____|_| |_|\___|_|  \___|_| |_| |_|\___|_| |_|\__\__,_|_| |_.__/ \__,_|_|_|\__,_|___/
#
# This test tests incremental builds with mode = modifiedApps (default):
#
#  - Set x to 5
#  - Create a new repository based on the PTE template with one project (P1) and 4 apps. app4 doesn't have any dependencies, app3 is dependent on app2 and app2 is dependent on app1
#  - Enable incremental builds, useCompilerFolder and doNotPublishApps in settings
#  - Enable concurrency check in CI/CD
#  - Run the "CI/CD" workflow
#  - Check artifacts generated all have the same version number
#  - Modify app1 in a commit and wait for CI/CD workflow to finish
#  - Check artifacts generated - app4 should come from previous build, app1, app2 and app3 should have a new version number
#  - Modify app2 in a commit, wait 30 seconds for CI/CD workflow to start
#  - Modify app4 in a commit and wait for CI/CD workflow to finish
#  - Check that CI/CD started when modifying app2 was cancelled
#  - Check that app2, app3 and app4 were rebuilt in the latest CI/CD run and app1 was taken from the previous run
#  - Create another project (P2) with x*3 apps, x with dependency on app1, x with dependency on app2 and x with dependencies on app3. None with dependencies on app4.
#  - Wait for CI/CD to complete
#  - Check artifacts generated - all apps in the new project should have a new version number
#  - Modify app4 in a commit and wait for CI/CD workflow to finish
#  - Check artifacts generated - app4 should have a new version number, all other apps should come from previous build
#  - Modify app2 in a commit and wait for CI/CD workflow to finish
#  - Check artifacts generated - app2, app3 and x*2 apps in P2 should have a new version number. app4 should come from previous build, app1 and x apps in P2 should come from the build before that
#  - Modify x*2 apps in P2 in a commit and wait for CI/CD workflow to finish
#  - Check artifacts generated - the x*2 modified apps in P2 should have a new version number - the rest should be from previous builds
#  - Cleanup repositories
#
# Incremental builds with mode = modifiedProjects and mode = onlyModifiedApps are tested in the
# IncrementalBuildsModifiedProjects and IncrementalBuildsOnlyModifiedApps scenarios.
#
'@

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0
$prevLocation = Get-Location

Remove-Module e2eTestHelper -ErrorAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot "..\..\e2eTestHelper.psm1") -DisableNameChecking
. (Join-Path $PSScriptRoot "..\..\IncrementalBuildsHelper.ps1")

$repository = "$githubOwner/$repoName"
$branch = "main"
$template = "https://github.com/$pteTemplate"

# Number of apps to create in the second project will be x*3 (tested this with 450 apps - i.e. x=150)
$x = 5

# Login
SetTokenAndRepository -github:$github -githubOwner $githubOwner -appId $e2eAppId -appKey $e2eAppKey -repository $repository -ghTokenWorkflow $algoauthapp

# Create the repository with P1 and wait for CI/CD to complete
$repo = New-IncrementalBuildsRepository -github:$github -linux:$linux -repository $repository -template $template -algoauthapp $algoauthapp
$repoPath = $repo.repoPath
$run = $repo.run

# Check artifacts generated all have the same version number
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P1-main-Apps-*_app1_1.0.2.0.app" = 1
    "P1-main-Apps-*_app2_1.0.2.0.app" = 1
    "P1-main-Apps-*_app3_1.0.2.0.app" = 1
    "P1-main-Apps-*_app4_1.0.2.0.app" = 1
}

# Modify app1 in a commit and wait for CI/CD workflow to finish
Pull
$run = ModifyAppInFolder -folder 'P1/app1' -name 'app1' -commit -wait

# Check artifacts generated - app4 should come from previous build, app1, app2 and app3 should have a new version number
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P1-main-Apps-*_app1_1.0.3.0.app" = 1
    "P1-main-Apps-*_app2_1.0.3.0.app" = 1
    "P1-main-Apps-*_app3_1.0.3.0.app" = 1
    "P1-main-Apps-*_app4_1.0.2.0.app" = 1
}

# Modify app2 in a commit, wait 30 seconds for CI/CD workflow to start
ModifyAppInFolder -folder 'P1/app2' -name 'app2' -commit
Start-Sleep -Seconds 30

# Modify app4 in a commit and wait for CI/CD workflow to finish
$run = ModifyAppInFolder -folder 'P1/app4' -name 'app4' -commit -wait

$runs = invoke-gh api /repos/$repository/actions/runs -silent -returnValue | ConvertFrom-Json
$workflowRuns = $runs.workflow_runs | Select-Object -First 2

# Check that the latest CI/CD is the first in the list
if ($run.id -ne $workflowRuns[0].id) {
    throw "Expected run id $($run.id) to be the first in the list"
}

# Check that CI/CD started when modifying app2 was cancelled
if ($workflowRuns[1].status -ne 'completed' -and $workflowRuns[1].conclusion -ne 'cancelled') {
    throw "Expected second run to be cancelled"
}

# Check that app2, app3 and app4 were rebuilt in the latest CI/CD run and app1 was taken from the previous run
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P1-main-Apps-*_app1_1.0.3.0.app" = 1
    "P1-main-Apps-*_app2_1.0.5.0.app" = 1
    "P1-main-Apps-*_app3_1.0.5.0.app" = 1
    "P1-main-Apps-*_app4_1.0.5.0.app" = 1
}

# Create another project with x*3 apps, x with dependency on app1, x with dependency on app2 and x with dependencies on app3. None with dependencies on app4.
Pull
New-P2Project -path $repoPath -x $x -appIds $repo.appIds
CommitAndPush -commitMessage "Add $($x*3) apps"

# Run Update AL-Go System Files with direct commit
RunUpdateAlGoSystemFiles -directCommit -wait -templateUrl $template -ghTokenWorkflow $algoauthapp -repository $repository -branch $branch | Out-Null

# Wait for CI/CD to complete
$run = Wait-LatestWorkflowRun -repository $repository

# Check artifacts generated - all apps in P2 should have a new version number - apps in P1 wasn't touched
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_app1_1.0.3.0.app" = 1
    "P1-main-Apps-*_app2_1.0.5.0.app" = 1
    "P1-main-Apps-*_app3_1.0.5.0.app" = 1
    "P1-main-Apps-*_app4_1.0.5.0.app" = 1
    "P2-main-Apps-*_1.0.7.0.app" = ($x*3)
}

# Modify app4 in a commit and wait for CI/CD workflow to finish
Pull
$run = ModifyAppInFolder -folder 'P1/app4' -name 'app4' -commit -wait

# Check artifacts generated - app4 should have a new version number, all other apps should come from previous build
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_app1_1.0.3.0.app" = 1
    "P1-main-Apps-*_app2_1.0.5.0.app" = 1
    "P1-main-Apps-*_app3_1.0.5.0.app" = 1
    "P1-main-Apps-*_app4_1.0.8.0.app" = 1
    "P2-main-Apps-*_1.0.7.0.app" = ($x*3)
}

# Modify app2 in a commit and wait for CI/CD workflow to finish
Pull
$run = ModifyAppInFolder -folder 'P1/app2' -name 'app2' -commit -wait

# Check artifacts generated - app2, app3 and x*2 apps in P2 should have a new version number. app4 should come from previous build, app1 and x apps in P2 should come from the build before that
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_app1_1.0.3.0.app" = 1
    "P1-main-Apps-*_app2_1.0.9.0.app" = 1
    "P1-main-Apps-*_app3_1.0.9.0.app" = 1
    "P1-main-Apps-*_app4_1.0.8.0.app" = 1
    "P2-main-Apps-*_1.0.7.0.app" = $x
    "P2-main-Apps-*_1.0.9.0.app" = ($x*2)
}

# Modify x*2 apps in P2 in a commit and wait for CI/CD workflow to finish
Pull
1..$x | ForEach-Object {
    ModifyAppInFolder -folder ("P2/appx{0:D3}-1" -f $_) -name ("appx{0:D3}-1" -f $_)
    ModifyAppInFolder -folder ("P2/appx{0:D3}-2" -f $_) -name ("appx{0:D3}-2" -f $_)
}
$run = CommitAndPush -commitMessage "Modify $($x*2) apps in P2" -wait

# Check artifacts generated - the x*2 modified apps in P2 should have a new version number - the rest should be from previous builds
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_app1_1.0.3.0.app" = 1
    "P1-main-Apps-*_app2_1.0.9.0.app" = 1
    "P1-main-Apps-*_app3_1.0.9.0.app" = 1
    "P1-main-Apps-*_app4_1.0.8.0.app" = 1
    "P2-main-Apps-*_appx???-1_1.0.10.0.app" = $x
    "P2-main-Apps-*_appx???-2_1.0.10.0.app" = $x
    "P2-main-Apps-*_appx???-3_1.0.9.0.app" = $x
}

# Cleanup repositories
Set-Location $prevLocation
RemoveRepository -repository $repository -path $repoPath
