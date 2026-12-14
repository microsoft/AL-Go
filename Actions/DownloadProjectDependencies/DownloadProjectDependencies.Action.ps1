Param(
    [Parameter(HelpMessage = "The project for which to download dependencies", Mandatory = $true)]
    [string] $project,
    [string] $baseFolder,
    [string] $buildMode = 'Default',
    [string] $projectDependenciesJson,
    [string] $baselineWorkflowRunID = '0',
    [string] $destinationPath,
    [string] $token
)

Import-Module (Join-Path -Path $PSScriptRoot -ChildPath "DownloadProjectDependencies.psm1" -Resolve) -DisableNameChecking

function DownloadDependenciesFromProbingPaths {
    param(
        $baseFolder,
        $project,
        $destinationPath,
        $token
    )

    $settings = $env:Settings | ConvertFrom-Json | ConvertTo-HashTable -recurse
    $settings = AnalyzeRepo -settings $settings -baseFolder $baseFolder -project $project -doNotCheckArtifactSetting -doNotIssueWarnings
    $settings = CheckAppDependencyProbingPaths -settings $settings -token $token -baseFolder $baseFolder -project $project
    if ($settings.ContainsKey('appDependencyProbingPaths') -and $settings.appDependencyProbingPaths) {
        $dependencies = GetDependencies -probingPathsJson $settings.appDependencyProbingPaths -saveToPath $destinationPath | Where-Object { $_ }

        # GetDependencies may return .zip files (from DownloadArtifact/DownloadRelease).
        # Extract .app files from any zips so downstream consumers receive clean .app paths.
        return Resolve-DependencyFiles -Dependencies $dependencies -DestinationPath $destinationPath
    }
}

function DownloadDependenciesFromCurrentBuild {
    param(
        $baseFolder,
        $project,
        $projectDependencies,
        $buildMode,
        $baselineWorkflowRunID,
        $destinationPath,
        $token
    )

    Write-Host "Downloading dependencies for project '$project'"

    $dependencyProjects = @()
    if ($projectDependencies.Keys -contains $project) {
        $dependencyProjects = @($projectDependencies."$project")
    }

    Write-Host "Dependency projects: $($dependencyProjects -join ', ')"

    # For each dependency project, calculate the corresponding probing path
    $dependenciesProbingPaths = @()
    foreach($dependencyProject in $dependencyProjects) {
        Write-Host "Reading settings for project '$dependencyProject'"
        $dependencyProjectSettings = ReadSettings -baseFolder $baseFolder -project $dependencyProject

        $dependencyBuildMode = $buildMode
        if ($dependencyBuildMode -ne 'Default' -and !($dependencyProjectSettings.buildModes -contains $dependencyBuildMode)) {
            # Download the default build mode if the specified build mode is not supported for the dependency project
            Write-Host "Build mode '$dependencyBuildMode' is not supported for project '$dependencyProject'. Using the default build mode."
            $dependencyBuildMode = 'Default';
        }

        $headBranch = $ENV:GITHUB_HEAD_REF
        # $ENV:GITHUB_HEAD_REF is specified only for pull requests, so if it is not specified, use GITHUB_REF_NAME
        if (!$headBranch) {
            $headBranch = $ENV:GITHUB_REF_NAME
        }

        $baseBranch = $ENV:GITHUB_BASE_REF
        # $ENV:GITHUB_BASE_REF is specified only for pull requests, so if it is not specified, use GITHUB_REF_NAME
        if (!$baseBranch) {
            $baseBranch = $ENV:GITHUB_REF_NAME
        }

        $dependenciesProbingPaths += @(@{
            "release_status"  = "thisBuild"
            "version"         = "latest"
            "buildMode"       = $dependencyBuildMode
            "projects"        = $dependencyProject
            "repo"            = "$ENV:GITHUB_SERVER_URL/$ENV:GITHUB_REPOSITORY"
            "branch"          = $headBranch
            "baseBranch"      = $baseBranch
            "baselineWorkflowID" = $baselineWorkflowRunID
            "authTokenSecret" = $token
        })
    }

    # For each probing path, download the dependencies
    $downloadedDependencies = @()
    foreach($probingPath in $dependenciesProbingPaths) {
        $buildMode = $probingPath.buildMode
        $project = $probingPath.projects
        $branch = $probingPath.branch
        $baseBranch = $probingPath.baseBranch
        $baselineWorkflowRunID = $probingPath.baselineWorkflowID

        Write-Host "Downloading dependencies for project '$project'. BuildMode: $buildMode, Branch: $branch, Base Branch: $baseBranch, Baseline Workflow ID: $baselineWorkflowRunID"
        GetDependencies -probingPathsJson $probingPath -saveToPath $destinationPath | Where-Object { $_ } | ForEach-Object {
            $dependencyFileName = [System.IO.Path]::GetFileName($_.Trim('()'))
            if ($downloadedDependencies | Where-Object { [System.IO.Path]::GetFileName($_.Trim('()')) -eq $dependencyFileName }) {
                Write-Host "Dependency app '$dependencyFileName' already downloaded"
            }
            else {
                Write-Host "Dependency app '$dependencyFileName' downloaded"
                $downloadedDependencies += $_
            }
        }
    }

    return Resolve-DependencyFiles -Dependencies $downloadedDependencies -DestinationPath $destinationPath
}

. (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)

Write-Host "Downloading dependencies for project '$project'. BuildMode: $buildMode, Base Folder: $baseFolder, Destination Path: $destinationPath"

$downloadedDependencies = @()

Write-Host "::group::Downloading project dependencies from current build"
$projectDependencies = $projectDependenciesJson | ConvertFrom-Json | ConvertTo-HashTable
$settings = $env:Settings | ConvertFrom-Json | ConvertTo-HashTable -recurse
if ($env:GITHUB_EVENT_NAME -eq 'pull_request' -and $settings.incrementalBuilds['useMergeQueueBaseline']) {
    $mergeQueueBaselineJson = ''
    if ($settings.incrementalBuilds.onPull_Request -and $settings.incrementalBuilds.mode -eq 'modifiedApps') {
        $ghEvent = Get-Content $env:GITHUB_EVENT_PATH -Encoding UTF8 | ConvertFrom-Json | ConvertTo-HashTable -recurse
        $mergeSHA = RunAndCheck git -C $baseFolder rev-parse HEAD
        # cat-file retains parent identities even in actions/checkout's shallow checkout.
        $parents = @(RunAndCheck git -C $baseFolder cat-file -p HEAD | Where-Object { $_ -match '^parent ' } | ForEach-Object { $_.Substring(7) })
        if ($mergeSHA -eq $env:GITHUB_SHA -and $parents.Count -eq 2 -and $parents[1] -eq $ghEvent.pull_request.head.sha) {
            $candidate = FindSuccessfulMergeQueueRun -token $token -headSHA $parents[0] -retention $settings.incrementalBuilds.retentionDays
            if ($candidate) {
                if (Test-MergeQueueBaselineArtifacts -candidate $candidate -token $token -baseFolder $baseFolder -project $project -buildMode $buildMode -projectDependencies $projectDependencies -settings $settings) {
                    $baselineWorkflowRunID = "$($candidate.id)"
                    $mergeQueueBaselineJson = @{ runId = $baselineWorkflowRunID; sha = $candidate.head_sha; mergeSHA = $mergeSHA } | ConvertTo-Json -Compress
                    OutputNotice "Using merge-group run $baselineWorkflowRunID at $($candidate.head_sha) as the PR app baseline for $project ($buildMode)."
                }
                else {
                    OutputNotice "Merge-group run $($candidate.id) has ineligible artifacts; keeping CI/CD baseline."
                }
            }
        }
        else {
            OutputNotice "Checkout is not the event's PR test merge; keeping CI/CD baseline."
        }
    }
    Add-Content -Encoding UTF8 -Path $env:GITHUB_ENV -Value "_ALGoMergeQueueBaseline=$mergeQueueBaselineJson"
}
$downloadedDependencies += DownloadDependenciesFromCurrentBuild -baseFolder $baseFolder -project $project -projectDependencies $projectDependencies -buildMode $buildMode -baselineWorkflowRunID $baselineWorkflowRunID -destinationPath $destinationPath -token $token
Write-Host "::endgroup::"

Write-Host "::group::Downloading project dependencies from probing paths"
$downloadedDependencies += DownloadDependenciesFromProbingPaths -baseFolder $baseFolder -project $project -destinationPath $destinationPath -token $token
Write-Host "::endgroup::"

Write-Host "::group::Downloading dependencies from settings (installApps and installTestApps)"
Push-Location -Path (Join-Path $baseFolder $project)  #Change to the project folder because installApps paths are relative to the project folder
try {
    $settingsDependencies = Get-DependenciesFromInstallApps -DestinationPath $destinationPath
} finally {
    Pop-Location
    Write-Host "::endgroup::"
}

$downloadedApps = @()
$downloadedTestApps = @()

# Split the downloaded dependencies into apps and test apps
$downloadedDependencies | ForEach-Object {
    # naming convention: app, (testapp)
    if ($_.startswith('(')) {
        $downloadedTestApps += $_
    }
    else {
        $downloadedApps += $_
    }
}

# Add dependencies from settings (these are already resolved to .app files)
$downloadedApps += $settingsDependencies.Apps
$downloadedTestApps += $settingsDependencies.TestApps

Write-DependencyFileWarnings -Dependencies ($downloadedApps + $downloadedTestApps)

OutputMessageAndArray -message "Downloaded dependencies (Apps)" -arrayOfStrings $downloadedApps
OutputMessageAndArray -message "Downloaded dependencies (Test Apps)" -arrayOfStrings $downloadedTestApps

# Write the downloaded apps and test apps to temporary JSON files and set them as GitHub Action outputs
$tempPath = NewTemporaryFolder
$downloadedAppsJson = Join-Path $tempPath "DownloadedApps.json"
$downloadedTestAppsJson = Join-Path $tempPath "DownloadedTestApps.json"
ConvertTo-Json $downloadedApps -Depth 99 -Compress | Out-File -Encoding UTF8 -FilePath $downloadedAppsJson
ConvertTo-Json $downloadedTestApps -Depth 99 -Compress | Out-File -Encoding UTF8 -FilePath $downloadedTestAppsJson

Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "DownloadedApps=$downloadedAppsJson"
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "DownloadedTestApps=$downloadedTestAppsJson"
