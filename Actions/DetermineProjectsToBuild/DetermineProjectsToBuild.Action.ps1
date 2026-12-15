Param(
    [Parameter(HelpMessage = "The folder to scan for projects to build", Mandatory = $true)]
    [string] $baseFolder,
    [Parameter(HelpMessage = "The maximum depth to build the dependency tree", Mandatory = $false)]
    [int] $maxBuildDepth = 0,
    [Parameter(HelpMessage = "The GitHub token to use to fetch the modified files", Mandatory = $true)]
    [string] $token
)

#region Action: Setup
. (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)

DownloadAndImportBcContainerHelper -baseFolder $baseFolder
Import-Module (Join-Path -Path $PSScriptRoot -ChildPath "DetermineProjectsToBuild.psm1" -Resolve) -DisableNameChecking
#endregion

$settings = $env:Settings | ConvertFrom-Json

$targetBranch = $env:GITHUB_REF_NAME
if ($ENV:GITHUB_EVENT_NAME -eq 'pull_request') {
    $targetBranch = $env:GITHUB_BASE_REF
}

#region Action: Determine projects to build
Write-Host "$($ENV:GITHUB_EVENT_NAME) on $targetBranch"
$buildAllProjects, $publishSkippedProjects = Get-BuildAllProjectsBasedOnEventAndSettings -ghEventName $ENV:GITHUB_EVENT_NAME -settings $settings

$candidate = $null
if (!$buildAllProjects -and $env:GITHUB_EVENT_NAME -eq 'pull_request' -and
    $settings.incrementalBuilds.PSObject.Properties.Name -contains 'useMergeQueueBaseline' -and
    $settings.incrementalBuilds.useMergeQueueBaseline -and $settings.incrementalBuilds.mode -eq 'modifiedApps') {
    $ghEvent = Get-Content $env:GITHUB_EVENT_PATH -Encoding UTF8 | ConvertFrom-Json | ConvertTo-HashTable -recurse
    $targetCommitSHA = if ($ghEvent['pull_request'] -and $ghEvent['pull_request']['base']) { $ghEvent['pull_request']['base']['sha'] }
    if ([string]::IsNullOrWhiteSpace($targetCommitSHA)) {
        OutputNotice "PR event base SHA is missing; keeping CI/CD baseline."
    }
    else {
        $candidate = FindSuccessfulMergeQueueRun -token $token -headSHA $targetCommitSHA -retention $settings.incrementalBuilds.retentionDays
    }
}

$initialBuildAllProjects = $buildAllProjects
$baselineWorkflowRunId = 0 #default to 0, which means no baseline workflow run ID is set
$baselineWorkflowSHA = ''
do {
    $buildAllProjects = $initialBuildAllProjects
    $modifiedFiles = @()
    if(-not $buildAllProjects) {
        Write-Host "::group::Determine Baseline Workflow ID"
        if ($candidate) {
            $baselineWorkflowRunId, $baselineWorkflowSHA = $candidate.id, $candidate.head_sha
        }
        else {
            $baselineWorkflowRunId,$baselineWorkflowSHA = FindLatestSuccessfulCICDRun -repository $env:GITHUB_REPOSITORY -branch $targetBranch -token $token -retention $settings.incrementalBuilds.retentionDays
        }
        Write-Host "::endgroup::"

        if (-not ($baselineWorkflowSHA -and $baselineWorkflowRunId -ne '0')) {
            OutputNotice -message "Unable to locate a successful CI/CD run for branch $targetBranch, newer than $($settings.incrementalBuilds.retentionDays) days, building all projects"
            $buildAllProjects = $true
        }
        else {
            Write-Host "::group::Get Modified Files"
            try {
                $modifiedFiles = Get-ModifiedFiles -baselineSHA $baselineWorkflowSHA
                OutputMessageAndArray -message "Modified files" -arrayOfStrings $modifiedFiles
            }
            catch {
                OutputWarning -message "Failed to calculate modified files since $baselineWorkflowSHA, the Error was $($_.Exception.Message). Building all projects"
                $buildAllProjects = $true
            }
            Write-Host "::endgroup::"
        }
    }

    if (-not $buildAllProjects) {
        Write-Host "::group::Determine Incremental Build"
        $buildAllProjects = Get-BuildAllProjects -modifiedFiles $modifiedFiles -baseFolder $baseFolder
        Write-Host "::endgroup::"
    }

    # Include skipped projects when their artifacts must be republished, as in the existing CI/CD path.
    Write-Host "::group::Get Projects To Build"
    $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -buildAllProjects ($buildAllProjects -or $publishSkippedProjects) -modifiedFiles $modifiedFiles -maxBuildDepth $maxBuildDepth
    Write-Host "::endgroup::"

    if (!$candidate) { break }
    if (Test-MergeQueueBaselineArtifacts -candidate $candidate -token $token -baseFolder $baseFolder -buildOrder $buildOrder -projectDependencies $projectDependencies) { break }
    OutputNotice "Merge-group artifacts do not cover the build plan; recomputing with the CI/CD baseline."
    $candidate = $null
} while ($true)

if ($buildAllProjects) {
    $skippedProjects = @()
}
else {
    $skippedProjects = @($allProjects | Where-Object { $_ -notin $modifiedProjects })
}
#endregion

#region Action: Output
$skippedProjectsJson = ConvertTo-Json -InputObject $skippedProjects -Depth 99 -Compress
$projectsJson = ConvertTo-Json $projectsToBuild -Depth 99 -Compress
$projectDependenciesJson = ConvertTo-Json $projectDependencies -Depth 99 -Compress
$buildOrderJson = ConvertTo-Json $buildOrder -Depth 99 -Compress

$additionalDataForTelemetry = [System.Collections.Generic.Dictionary[[System.String], [System.String]]]::new()
$additionalDataForTelemetry.Add("Mode", $settings.incrementalBuilds.Mode)
$additionalDataForTelemetry.Add("Event", $ENV:GITHUB_EVENT_NAME)
$additionalDataForTelemetry.Add("Projects", $allProjects.Count)
$additionalDataForTelemetry.Add("ModifiedProjects", $modifiedProjects.Count)
$additionalDataForTelemetry.Add("ProjectsToBuild", $projectsToBuild.Count)

Trace-Information -Message "Incremental builds (projects)" -AdditionalData $additionalDataForTelemetry

# Add annotation for last known good build
if ($baselineWorkflowRunId) {
    Write-Host "::notice::Last known good build: $($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/actions/runs/$baselineWorkflowRunId"
}

# Set output variables
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "SkippedProjectsJson=$skippedProjectsJson"
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "ProjectsJson=$projectsJson"
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "ProjectDependenciesJson=$projectDependenciesJson"
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "BuildOrderJson=$buildOrderJson"
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "BuildAllProjects=$([int] $buildAllProjects)"
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "BaselineWorkflowRunId=$baselineWorkflowRunId"
Add-Content -Encoding UTF8 -Path $env:GITHUB_OUTPUT -Value "BaselineWorkflowSHA=$baselineWorkflowSHA"

Write-Host "SkippedProjectsJson=$skippedProjectsJson"
Write-Host "ProjectsJson=$projectsJson"
Write-Host "ProjectDependenciesJson=$projectDependenciesJson"
Write-Host "BuildOrderJson=$buildOrderJson"
Write-Host "BuildAllProjects=$buildAllProjects"
Write-Host "BaselineWorkflowRunId=$baselineWorkflowRunId"
Write-Host "BaselineWorkflowSHA=$baselineWorkflowSHA"
#endregion
