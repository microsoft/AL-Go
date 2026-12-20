Param(
    [Parameter(HelpMessage = "The GitHub token running the action", Mandatory = $false)]
    [string] $token,
    [Parameter(HelpMessage = "Artifacts version to download (current, prerelease, draft, latest or version number)", Mandatory = $true)]
    [string] $artifactsVersion,
    [Parameter(HelpMessage = "Folder in which the artifacts will be downloaded", Mandatory = $true)]
    [string] $artifactsFolder,
    [Parameter(HelpMessage = "Build mode used when building the artifacts", Mandatory = $false)]
    [string] $buildMode = 'Default',
    [Parameter(HelpMessage = "Projects to download", Mandatory = $false)]
    [string] $projects = '*'
)

Import-Module (Join-Path -Path $PSScriptRoot "GetArtifactsForDeployment.psm1")
. (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)
DownloadAndImportBcContainerHelper

$settings = $env:Settings | ConvertFrom-Json | ConvertTo-HashTable -recurse
$projects = ($projects.Split(',') | ForEach-Object {
    if ($_ -eq '.') {
        $settings.repoName
    }
    else {
        $_
    }
}) -join ','

# If buildMode is 'Default', set it to empty string (no prefix in artifact names)
$buildModePrefix = $buildMode
if ($buildMode -eq 'Default') {
    $buildModePrefix = ''
}

# Default artifact types (used for releases which only support default buildMode)
$defaultArtifactTypes = @("Apps","TestApps","Dependencies","PowerPlatformSolution")

# Artifact types with buildMode prefix (used for workflow artifacts)
# PowerPlatformSolution is always built with 'default' buildMode, so it never has a prefix
$buildModeArtifactTypes = @("$($buildModePrefix)Apps","$($buildModePrefix)TestApps","$($buildModePrefix)Dependencies","PowerPlatformSolution")

Write-Host "Get artifacts for version: '$artifactsVersion' (build mode: $buildMode) for these projects: '$projects' to folder: '$artifactsFolder'"

$artifactsFolder = Join-Path $ENV:GITHUB_WORKSPACE $artifactsFolder
if (!(Test-Path $artifactsFolder)) {
    New-Item $artifactsFolder -ItemType Directory | Out-Null
}
$searchArtifacts = $false
if ($artifactsVersion -eq "current" -or $artifactsVersion -eq "prerelease" -or $artifactsVersion -eq "draft") {
    Write-Host "Getting $artifactsVersion release artifacts"
    $releases = GetReleases -token $token -api_url $ENV:GITHUB_API_URL -repository $ENV:GITHUB_REPOSITORY
    if ($releases) {
        if ($artifactsVersion -eq "current") {
            $release = $releases | Where-Object { -not ($_.prerelease -or $_.draft) } | Select-Object -First 1
        }
        elseif ($artifactsVersion -eq "prerelease") {
            $release = $releases | Where-Object { -not ($_.draft) } | Select-Object -First 1
        }
        elseif ($artifactsVersion -eq "draft") {
            $release = $releases | Select-Object -First 1
        }
        if (!($release)) {
            throw "Unable to locate $artifactsVersion release"
        }
        # Releases only contain default buildMode artifacts
        $defaultArtifactTypes | ForEach-Object {
            DownloadRelease -token $token -projects $projects -api_url $ENV:GITHUB_API_URL -repository $ENV:GITHUB_REPOSITORY -release $release -path $artifactsFolder -mask $_ -unpack
        }
    }
    else {
        if ($artifactsVersion -eq "current") {
            Write-Host "::Warning::Current release was specified, but no releases were found. Searching for latest build artifacts instead."
            $artifactsVersion = "latest"
            $searchArtifacts = $true
        }
        else {
            throw "Artifact $artifactsVersion was not found on any release."
        }
    }
}
elseif ($artifactsVersion -like "PR_*") {
    $prId = $artifactsVersion.Substring(3)
    if (!($prId -as [int])) {
        throw "Invalid PR id: $prId"
    }
    $prLatestCommitSha = GetLatestCommitShaFromPRId -repository $ENV:GITHUB_REPOSITORY -prId $prId -token $token
    if (!($prLatestCommitSha)) {
        throw "Unable to locate commit sha for PR $prId"
    }
    $latestPRBuildId, $lastKnownGoodBuildId = FindLatestPRRun -repository $ENV:GITHUB_REPOSITORY -commitSha $prLatestCommitSha -token $token
    if ($latestPRBuildId -eq 0) {
        $prLink = "$($ENV:GITHUB_SERVER_URL)/$($ENV:GITHUB_REPOSITORY)/pull/$prId"
        throw "Latest PR build for PR $prId not found, not completed or not successful - Please re-run this workflow when you have a successful build on PR_$prId ($prLink)"
    }

    $prArtifacts = @()
    $expiredArtifacts = @()
    $lastKnownGoodBuildArtifacts = @()
    # Get PR artifacts
    $buildModeArtifactTypes | ForEach-Object {
        $prArtifacts += GetArtifactsFromWorkflowRun -workflowRun $latestPRBuildId -token $token -api_url $ENV:GITHUB_API_URL -repository $ENV:GITHUB_REPOSITORY -mask $_ -projects $projects -expiredArtifacts ([ref]$expiredArtifacts)
    }
    # Get last known good build artifacts referenced from PR
    if ($lastKnownGoodBuildId -ne 0) {
        Write-Host "Last known good build id: $lastKnownGoodBuildId"
        $buildModeArtifactTypes | ForEach-Object {
            $lastKnownGoodBuildArtifacts += GetArtifactsFromWorkflowRun -workflowRun $lastKnownGoodBuildId -token $token -api_url $ENV:GITHUB_API_URL -repository $ENV:GITHUB_REPOSITORY -mask $_ -projects $projects -expiredArtifacts ([ref]$expiredArtifacts)
        }
    }
    else {
        Write-Host "No last known good build found."
    }

    if ($expiredArtifacts) {
        $prBuildLink = "$($ENV:GITHUB_SERVER_URL)/$($ENV:GITHUB_REPOSITORY)/actions/runs/$latestPRBuildId"
        $shortLivedRetentionSettingLink = "https://aka.ms/algosettings#shortLivedArtifactsRetentionDays"
        throw "Build artifacts are expired, please re-run the pull request build ($prBuildLink). Note that you can control the retention days of short-lived artifacts using the AL-Go setting ShortLivedArtifactsRetentionDays. See $shortLivedRetentionSettingLink"
    }

    if ($prArtifacts) {
        OutputMessageAndArray -message "Artifacts from pr build" -arrayOfStrings $prArtifacts.Name
    }
    if ($lastKnownGoodBuildArtifacts) {
        OutputMessageAndArray -message "Artifacts from last known good build" -arrayOfStrings $lastKnownGoodBuildArtifacts.Name
    }
    DownloadPRArtifacts -token $token -path $artifactsFolder -prArtifacts $prArtifacts -lastKnownGoodBuildArtifacts $lastKnownGoodBuildArtifacts -prRunId $latestPRBuildId -lastKnownGoodBuildRunId $lastKnownGoodBuildId
}
else {
    $searchArtifacts = $true
}

if ($searchArtifacts) {
    $allArtifacts = @()
    $buildModeArtifactTypes | ForEach-Object {
        $allArtifacts += @(GetArtifacts -token $token -api_url $ENV:GITHUB_API_URL -repository $ENV:GITHUB_REPOSITORY -mask $_ -projects $projects -version $artifactsVersion -branch $ENV:GITHUB_REF_NAME)
    }
    if ($allArtifacts) {
        $allArtifacts | ForEach-Object {
            $folder = DownloadArtifact -token $token -artifact $_ -path $artifactsFolder -unpack
            if (!(Test-Path $folder)) {
                throw "Unable to download artifact $($_.name)"
            }
        }
    }
    else {
        throw "Could not find any artifacts for projects: '$projects', version: '$artifactsVersion'"
    }
}
