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
# This test tests incremental builds with mode = onlyModifiedApps:
#
#  - Set x to 5
#  - Create a new repository based on the PTE template with one project (P1) and 4 apps. app4 doesn't have any dependencies, app3 is dependent on app2 and app2 is dependent on app1
#  - Create another project (P2) with x*3 apps, x with dependency on app1, x with dependency on app2 and x with dependencies on app3. None with dependencies on app4.
#  - Enable incremental builds (mode = onlyModifiedApps), useCompilerFolder and doNotPublishApps in settings
#  - Enable concurrency check in CI/CD
#  - Run the "CI/CD" workflow
#  - Check artifacts generated all have the same version number
#  - Modify app2 in a commit and wait for CI/CD workflow to finish
#  - Check artifacts generated - only app2 should have a new version number, dependent apps (app3 and apps in P2) should come from previous build
#  - Modify one app in P2 in a commit and wait for CI/CD workflow to finish
#  - Check artifacts generated - only the modified app in P2 should have a new version number
#  - Disable incremental builds
#  - Modify app2 in a commit and wait for CI/CD workflow to finish
#  - Check artifacts generated - all apps should have a new version number
#  - Cleanup repositories
#
'@

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0
$prevLocation = Get-Location

Remove-Module e2eTestHelper -ErrorAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot "..\..\e2eTestHelper.psm1") -DisableNameChecking
. (Join-Path $PSScriptRoot "..\..\IncrementalBuildsHelper.ps1")

$repository = "$githubOwner/$repoName"
$template = "https://github.com/$pteTemplate"

# Number of apps to create in the second project will be x*3
$x = 5

# Login
SetTokenAndRepository -github:$github -githubOwner $githubOwner -appId $e2eAppId -appKey $e2eAppKey -repository $repository -ghTokenWorkflow $algoauthapp

# Create the repository with P1 and P2 and wait for CI/CD to complete
$repo = New-IncrementalBuildsRepository -github:$github -linux:$linux -repository $repository -template $template -algoauthapp $algoauthapp -mode 'onlyModifiedApps' -p2AppCount $x
$repoPath = $repo.repoPath
$run = $repo.run

# Check artifacts generated all have the same version number
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_1.0.2.0.app" = 4
    "P2-main-Apps-*_1.0.2.0.app" = ($x*3)
}

# Modify app2 in a commit and wait for CI/CD workflow to finish
Pull
$run = ModifyAppInFolder -folder 'P1/app2' -name 'app2' -message "mode=onlyModifiedApps" -commit -wait

# Check artifacts generated - only app2 should have a new version number. Dependent apps (app3 and apps in P2) should come from previous build
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_app1_1.0.2.0.app" = 1
    "P1-main-Apps-*_app2_1.0.3.0.app" = 1
    "P1-main-Apps-*_app3_1.0.2.0.app" = 1
    "P1-main-Apps-*_app4_1.0.2.0.app" = 1
    "P2-main-Apps-*_1.0.2.0.app" = ($x*3)
}

# Modify one app in P2 in a commit and wait for CI/CD workflow to finish
$run = ModifyAppInFolder -folder 'P2/appx001-2' -name 'appx001-2' -commit -wait

# Check artifacts generated - only the modified app in P2 should have a new version number - the rest should be from previous builds
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_app1_1.0.2.0.app" = 1
    "P1-main-Apps-*_app2_1.0.3.0.app" = 1
    "P1-main-Apps-*_app3_1.0.2.0.app" = 1
    "P1-main-Apps-*_app4_1.0.2.0.app" = 1
    "P2-main-Apps-*_appx001-2_1.0.4.0.app" = 1
    "P2-main-Apps-*_1.0.2.0.app" = ($x*3-1)
}

# Turn off incremental builds
$null = Add-PropertiesToJsonFile -path '.github/AL-Go-Settings.json' -properties @{ "incrementalBuilds" = @{ "onPush" = $false; "mode" = "onlyModifiedApps" } } -commit -wait

# Modify app2 in a commit and wait for CI/CD workflow to finish
$run = ModifyAppInFolder -folder 'P1/app2' -name 'app2' -commit -wait -message "incrementalBuilds=off"

# Check artifacts generated - all apps should have a new version number
Test-ArtifactsFromRun -runid $run.id -folder '.artifacts' -expectedArtifacts @{
    "P1-main-*.app" = 4
    "P2-main-*.app" = ($x*3)
    "P1-main-Apps-*_1.0.6.0.app" = 4
    "P2-main-Apps-*_1.0.6.0.app" = ($x*3)
}

# Cleanup repositories
Set-Location $prevLocation
RemoveRepository -repository $repository -path $repoPath
