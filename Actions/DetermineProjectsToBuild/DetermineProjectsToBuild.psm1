. (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)

<#
    .Synopsis
        Gets the modified files in a GitHub pull request.
#>
function Get-ModifiedFiles {
    param(
        [Parameter(HelpMessage = "The baseline SHA", Mandatory = $true)]
        [string] $baselineSHA
    )

    Push-Location $ENV:GITHUB_WORKSPACE
    try {
        $ghEvent = Get-Content $env:GITHUB_EVENT_PATH -Encoding UTF8 | ConvertFrom-Json
        if ($ghEvent.PSObject.Properties.name -eq 'pull_request') {
            $headSHA = $ghEvent.pull_request.head.sha
            Write-Host "Using head SHA $headSHA from pull request"
            Invoke-CommandWithRetry -ScriptBlock { RunAndCheck git fetch origin $headSHA | Out-Host }
            if ($baselineSHA) {
                Write-Host "This is a pull request, but baseline SHA was specified to $baselineSHA"
            }
            else {
                $baselineSHA = $ghEvent.pull_request.base.sha
                Write-Host "This is a pull request, using baseline SHA $baselineSHA from pull request"
            }
            Invoke-CommandWithRetry -ScriptBlock { RunAndCheck git fetch origin $baselineSHA | Out-Host }
        }
        else {
            $headSHA = git rev-parse HEAD
            Write-Host "Current HEAD is $headSHA"
            Invoke-CommandWithRetry -ScriptBlock { RunAndCheck git fetch origin $baselineSHA | Out-Host }
            Write-Host "Not a pull request, using baseline SHA $baselineSHA and current HEAD $headSHA"
        }
        Write-Host "git -c core.quotepath=false diff --name-only $baselineSHA $headSHA"
        # -c core.quotepath=false prevents git from octal-escaping non-ASCII path characters (e.g. umlauts)
        $originalEncoding = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
            $modifiedFiles = @(RunAndCheck git -c core.quotepath=false diff --name-only $baselineSHA $headSHA | ForEach-Object { "$_".Replace('/', [System.IO.Path]::DirectorySeparatorChar) })
        }
        finally {
            [Console]::OutputEncoding = $originalEncoding
        }
        return $modifiedFiles
    }
    finally {
        Pop-Location
    }
}

<#
.Synopsis
    Determines whether a project should be built based on the modified files.
.Outputs
    A boolean indicating whether the project should be built.
#>
function ShouldBuildProject {
    param (
        [Parameter(HelpMessage = "An AL-Go project", Mandatory = $true)]
        $project,
        [Parameter(HelpMessage = "The base folder", Mandatory = $true)]
        $baseFolder,
        [Parameter(HelpMessage = "A list of modified files", Mandatory = $false)]
        $modifiedFiles = @()
    )

    if (-not $modifiedFiles) {
        Write-Host "No modified files found, not building project $project"
        return $false
    }

    Write-Host "Determining whether to build project $project based on modified files"
    $projectFolders = GetProjectFolders -baseFolder $baseFolder -project $project -includeAlGoFolder

    $modifiedProjectFolders = @()
    foreach($projectFolder in $projectFolders) {
        $projectFolder = Join-Path $baseFolder "$projectFolder/*"

        if ($modifiedFiles -like $projectFolder) {
            $modifiedProjectFolders += $projectFolder
        }
    }

    if ($modifiedProjectFolders.Count -gt 0) {
        Write-Host "Modified files found for project $project : $($modifiedProjectFolders -join ', ')"
        return $true
    }

    Write-Host "No modified files found for project $project. Not building project $project"
    return $false
}

<#
.Synopsis
    Creates buils dimensions for a list of projects.

.Outputs
    An array of build dimensions for the projects and their corresponding build modes.
    Each build dimension is a hashtable with the following keys:
    - project: The name of the AL-Go project
    - buildMode: The build mode to use for the project
#>
function CreateBuildDimensions {
    param(
        [Parameter(HelpMessage = "A list of AL-Go projects for which to generate build dimensions")]
        $projects = @(),
        $baseFolder
    )

    $buildDimensions = @()

    foreach($project in $projects) {
        $projectSettings = ReadSettings -project $project -baseFolder $baseFolder
        $gitHubRunner = $projectSettings.githubRunner.Split(',').Trim() | ConvertTo-Json -compress
        $githubRunnerShell = $projectSettings.githubRunnerShell
        $buildModes = @($projectSettings.buildModes)

        if(!$buildModes) {
            Write-Host "No build modes found for project $project, using default build mode 'Default'."
            $buildModes = @('Default')
        }

        foreach($buildMode in $buildModes) {
            $buildDimensions += @{
                project = $project
                projectName = $projectSettings.projectName
                buildMode = $buildMode
                gitHubRunner = $gitHubRunner
                githubRunnerShell = $githubRunnerShell
            }
        }
    }

    return @(, $buildDimensions) # force array
}

<#
.Synopsis
    Analyzes a folder for AL-Go projects and determines the build order of these projects.

.Description
    Analyzes a folder for AL-Go projects and determines the build order of these projects.
    The build order is determined by the project dependencies and the projects that have been modified.

.Parameter settings
    Settings used to select projects. Defaults to the deserialized Settings environment variable.

.Outputs
    The function returns the following values:
    - projects: An array of all projects found in the folder
    - modifiedProjects: An array of projects that have been modified
    - projectsToBuild: An array of projects that need to be built
    - projectDependencies: A hashtable with the project dependencies
    - projectsOrderToBuild: An array of build dimensions, each build dimension contains the following properties:
        - projects: An array of projects to build
        - projectsCount: The number of projects to build
        - buildDimensions: An array of build dimensions, to be used in a build matrix. Properties of the build dimension are:
            - project: The project to build
            - buildMode: The build mode to use
#>
function Get-ProjectsToBuild {
    param (
        [Parameter(HelpMessage = "The folder to scan for projects to build", Mandatory = $true)]
        $baseFolder,
        [Parameter(HelpMessage = "Whether a full build is required", Mandatory = $false)]
        [bool] $buildAllProjects = $true,
        [Parameter(HelpMessage = "An array of changed files paths, used to filter the projects to build", Mandatory = $false)]
        [string[]] $modifiedFiles = @(),
        [Parameter(HelpMessage = "The maximum depth to build the dependency tree", Mandatory = $false)]
        [int] $maxBuildDepth = 0,
        [Parameter(HelpMessage = "Settings used to select projects", Mandatory = $false)]
        [hashtable] $settings = ($env:Settings | ConvertFrom-Json | ConvertTo-HashTable -recurse)
    )

    . (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)

    Write-Host "Determining projects to build in $baseFolder"

    Push-Location $baseFolder
    try {
        $projects = @(GetProjectsFromRepository -baseFolder $baseFolder -projectsFromSettings $settings.projects)
        Write-Host "Found AL-Go Projects: $($projects -join ', ')"

        $modifiedProjects = @()
        $projectsToBuild = @()
        $projectsOrderToBuild = @()
        # Initialize in case no projects are found
        $projectBuildInfo = @{ projectDependencies = @{} }

        if ($projects) {
            # Calculate the full projects order
            $projectBuildInfo = AnalyzeProjectDependencies -baseFolder $baseFolder -projects $projects

            if ($modifiedFiles) {
                Write-Host "Calculating modified projects based on the modified files"

                #Include the base folder in the modified files
                $modifiedFilesFullPaths = @($modifiedFiles | ForEach-Object { return Join-Path $baseFolder $_ })
                $modifiedProjects = @($projects |
                                        Where-Object { ShouldBuildProject -baseFolder $baseFolder -project $_ -modifiedFiles $modifiedFilesFullPaths } |
                                        ForEach-Object { $_; if ($projectBuildInfo.AdditionalProjectsToBuild.Keys -contains $_) { $projectBuildInfo.AdditionalProjectsToBuild."$_" } } |
                                        Select-Object -Unique)
            }

            if($buildAllProjects) {
                Write-Host "Calculating full build matrix"
                $projectsToBuild = @($projects)
            }
            else {
                Write-Host "Calculating incremental build matrix"
                $projectsToBuild = @($modifiedProjects)
            }

            # Create a project order based on the projects to build
            foreach($depth in $projectBuildInfo.FullProjectsOrder) {
                $projectsOnDepth = @($depth.projects | Where-Object { $projectsToBuild -contains $_ })

                if ($projectsOnDepth) {
                    # Create build dimensions for the projects on the current depth
                    $buildDimensions = CreateBuildDimensions -baseFolder $baseFolder -projects $projectsOnDepth
                    $projectsOrderToBuild += @{
                        projects = $projectsOnDepth
                        projectsCount = $projectsOnDepth.Count
                        buildDimensions = $buildDimensions
                    }
                }
            }
        }

        if ($projectsOrderToBuild.Count -eq 0) {
            Write-Host "Did not find any projects to add to the build order, adding default values"
            $projectsOrderToBuild += @{
                projects = @()
                projectsCount = 0
                buildDimensions = @()
            }
        }
        Write-Host "Projects to build: $($projectsToBuild -join ', ')"

        if($maxBuildDepth -and ($projectsOrderToBuild.Count -gt $maxBuildDepth)) {
            throw "The build depth is too deep, the maximum build depth is $maxBuildDepth. You need to run 'Update AL-Go System Files' to update the workflows"
        }

        return $projects, $modifiedProjects, $projectsToBuild, $projectBuildInfo.projectDependencies, $projectsOrderToBuild
    }
    finally {
        Pop-Location
    }
}

<#
.Synopsis
    Determines whether a full build is required and whether to publish artifacts from skipped projects based on the event and settings.
.Outputs
    A boolean indicating whether a full build is required and a boolean indicating whether to publish artifacts from skipped projects.
.Description
    Determines whether a full build is required.
    A full build is required if:
    - Deprecated setting alwaysBuildAllProjects is set to true
    - property incrementalBuilds.onPull_Request is set to false for pull_request and pull_request_target events
    - property incrementalBuilds.onPush is set to false for push events
    - property incrementalBuilds.onSchedule is set to false for schedule events
    Skipped projects are published if:
    - The event is not a pull_request or pull_request_target event
#>
function Get-BuildAllProjectsBasedOnEventAndSettings {
    Param(
        [string] $ghEventName,
        [PSCustomObject] $settings
    )
    $buildAllProjects = $true
    $publishSkippedProjects = $true
    if ($ghEventName -eq 'pull_request' -or $ghEventName -eq 'pull_request_target') {
        # DEPRECATION: REMOVE AFTER October 1st 2025 --->
        if ($settings.PSObject.Properties.Name -eq 'alwaysBuildAllProjects' -and $settings.alwaysBuildAllProjects) {
            $buildAllProjects = $settings.alwaysBuildAllProjects
            Trace-DeprecationWarning -Message "alwaysBuildAllProjects is deprecated" -DeprecationTag "alwaysBuildAllProjects"
        }
        # <--- REMOVE AFTER October 1st 2025
        else {
            $buildAllProjects = !$settings.incrementalBuilds.onPull_Request
        }
        $publishSkippedProjects = $false
    }
    else {
        # onPush, onSchedule or onWorkflow_Dispatch
        if ($settings.incrementalBuilds.PSObject.Properties.Name -eq "on$GhEventName") {
            $buildAllProjects = !$settings.incrementalBuilds."on$GhEventName"
        }
    }
    return $buildAllProjects, $publishSkippedProjects
}

<#
.Synopsis
    Determines whether a full build is required.
.Outputs
    A boolean indicating whether a full build is required.
.Description
    Determines whether a full build is required.
    A full build is required if:
    - The modified files contain a file that matches one of the fullBuildPatterns
#>
function IsFullBuildRequired {
    param(
        [Parameter(HelpMessage = "The base folder", Mandatory = $true)]
        [string] $baseFolder,
        [Parameter(HelpMessage = "The modified files", Mandatory = $false)]
        [string[]] $modifiedFiles = @(),
        [Parameter(HelpMessage = "Full build patterns", Mandatory = $false)]
        [string[]] $fullBuildPatterns = @(),
        [string] $noticeMessage = ''
    )

    $settings = $env:Settings | ConvertFrom-Json

    if (!$modifiedFiles) {
        Write-Host "No modified files"
        return $false
    }

    $fullBuildPatterns += @(Join-Path '.github' '*.json')
    if($settings.fullBuildPatterns) {
        $fullBuildPatterns += $settings.fullBuildPatterns
    }

    #Include the base folder in the modified files
    $modifiedFiles = @($modifiedFiles | ForEach-Object { return Join-Path $baseFolder $_ })

    foreach($fullBuildFolder in $fullBuildPatterns) {
        # The Join-Path is needed to make sure the path has the correct slashes
        $fullBuildFolder = Join-Path $baseFolder $fullBuildFolder

        if ($modifiedFiles -like $fullBuildFolder) {
            if ($noticeMessage) {
                Write-Host "::notice::Changes to $fullBuildFolder detected, $noticeMessage"
            }
            else {
                Write-Host "Changes to $fullBuildFolder detected"
            }
            return $true
        }
    }
    Write-Host "No changes to full build patterns detected"
    return $false
}

<#
.Synopsis
    Determines whether all projects in a repository should be built
.Outputs
    A boolean indicating whether a full build is required.
.Description
    Determines whether a full build is required.
    A full build is required if:
    - The modified files contain a file that matches one of the fullBuildPatterns
#>
function Get-BuildAllProjects {
    param(
        [Parameter(HelpMessage = "The base folder", Mandatory = $true)]
        [string] $baseFolder,
        [Parameter(HelpMessage = "The modified files", Mandatory = $false)]
        [string[]] $modifiedFiles = @()
    )

    return (IsFullBuildRequired -baseFolder $baseFolder -modifiedFiles $modifiedFiles -noticeMessage "building everything")
}

<#
.Synopsis
    Determines whether all apps in a project should be built
.Outputs
    A boolean indicating whether all apps in a project should be built.
.Description
    Determines whether all apps in a project should be built.
    All apps should be built if:
    - The modified files contain a file that matches one of the fullBuildPatterns
    - The .AL-Go/settings.json file has been modified
#>
function Get-BuildAllApps {
    param(
        [Parameter(HelpMessage = "The base folder", Mandatory = $true)]
        [string] $baseFolder,
        [Parameter(HelpMessage = "The project", Mandatory = $false)]
        [string] $project = '',
        [Parameter(HelpMessage = "The modified files", Mandatory = $false)]
        [string[]] $modifiedFiles = @()
    )

    if (IsFullBuildRequired -baseFolder $baseFolder -modifiedFiles $modifiedFiles) {
        # Notice already given in Initialize
        return $true
    }
    if ($project) {
        $ALGoSettingsFile = @(Join-Path $project '.AL-Go/settings.json')
    }
    else {
        $ALGoSettingsFile = @('.AL-Go/settings.json')
    }
    return (IsFullBuildRequired -baseFolder $baseFolder -modifiedFiles $modifiedFiles -fullBuildPatterns @($ALGoSettingsFile) -noticeMessage "building all apps")
}

<#
.Synopsis
    Converts a project-relative folder path to a repo-relative path.
.Description
    Converts a project-relative folder path (from settings.appFolders etc.) to a repo-relative path
    that matches the format used by skipFolders (produced by GetFoldersFromAllProjects).
    Settings folders may use ../ to reference paths above the project folder,
    so the function resolves to an absolute path first, then strips the base folder prefix
    to produce a clean repo-relative path.
.Parameter folder
    The project-relative folder path to convert (e.g. '.\app' or '..\..\..\src\Apps\MyApp\App').
.Parameter projectPath
    The absolute path to the project directory.
.Parameter baseFolder
    The absolute path to the repository root.
.Outputs
    A repo-relative path string, or $null if the folder cannot be resolved or is outside the base folder.
#>
function ConvertTo-RepoRelativePath {
    param(
        [string] $folder,
        [string] $projectPath,
        [string] $baseFolder
    )
    $fullPath = Join-Path $projectPath $folder -Resolve -ErrorAction SilentlyContinue
    if (-not $fullPath) {
        return $null
    }
    $normalizedBase = $baseFolder.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    if ($fullPath.StartsWith($normalizedBase, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $fullPath.Substring($normalizedBase.Length)
    }
    return $null
}

<#
.Synopsis
    Downloads unmodified artifacts from the baseline workflow run
.Outputs
    An array of objects containing the type, mask and a list of downloaded app file names.
.Description
    Downloads unmodified artifacts from the baseline workflow run
    - Downloads the artifacts (apps, testapps and bcpttestapps) for the specified project and build mode from the last known good build.
    - Copies the downloaded artifacts to the build artifact folder.
#>
function Get-UnmodifiedAppsFromBaselineWorkflowRun {
    Param(
        [Parameter(HelpMessage = "The GitHub token to use for downloading artifacts", Mandatory = $true)]
        [String] $token,
        [Parameter(HelpMessage = "The resolved AL-Go Project Settings", Mandatory = $true)]
        [hashtable] $settings,
        [Parameter(HelpMessage = "The base folder", Mandatory = $true)]
        [string] $baseFolder,
        [Parameter(HelpMessage = "The current project", Mandatory = $false)]
        [string] $project = '',
        [Parameter(HelpMessage = "RunId of the baseline workflow run", Mandatory = $true)]
        [string] $baselineWorkflowRunId,
        [Parameter(HelpMessage = "Array of modified files in the repository (all projects)", Mandatory = $false)]
        [string[]] $modifiedFiles = @(),
        [Parameter(HelpMessage = "The build artifact folder", Mandatory = $true)]
        [string] $buildArtifactFolder,
        [Parameter(HelpMessage = "The build mode", Mandatory = $true)]
        [string] $buildMode,
        [Parameter(HelpMessage = "The project path", Mandatory = $true)]
        [string] $projectPath
    )

    $skipFolders = @()
    $unknownDependencies = @()
    $knownApps = @()
    $allFolders = @(GetFoldersFromAllProjects -baseFolder $baseFolder | ForEach-Object { $_.Replace('\', $([System.IO.Path]::DirectorySeparatorChar)).Replace('/', $([System.IO.Path]::DirectorySeparatorChar)) } )
    $modifiedFolders = @($allFolders | Where-Object {
        $modifiedFiles -like "$($_)$([System.IO.Path]::DirectorySeparatorChar)*"
    })
    OutputMessageAndArray -message "Modified folders" -arrayOfStrings $modifiedFolders
    Sort-AppFoldersByDependencies -appFolders $allFolders -baseFolder $baseFolder -skippedApps ([ref] $skipFolders) -unknownDependencies ([ref]$unknownDependencies) -knownApps ([ref] $knownApps) -selectSubordinates $modifiedFolders | Out-Null
    OutputMessageAndArray -message "Skip folders" -arrayOfStrings $skipFolders

    $downloadAppFolders = @($settings.appFolders | Where-Object { $skipFolders -contains (ConvertTo-RepoRelativePath -folder $_ -projectPath $projectPath -baseFolder $baseFolder) })
    $downloadTestFolders = @($settings.testFolders | Where-Object { $skipFolders -contains (ConvertTo-RepoRelativePath -folder $_ -projectPath $projectPath -baseFolder $baseFolder) })
    $downloadBcptTestFolders = @($settings.bcptTestFolders | Where-Object { $skipFolders -contains (ConvertTo-RepoRelativePath -folder $_ -projectPath $projectPath -baseFolder $baseFolder) })

    OutputMessageAndArray -message "Download appFolders" -arrayOfStrings $downloadAppFolders
    OutputMessageAndArray -message "Download testFolders" -arrayOfStrings $downloadTestFolders
    OutputMessageAndArray -message "Download bcptTestFolders" -arrayOfStrings $downloadBcptTestFolders

    if ($project) { $projectName = $project } else { $projectName = $env:GITHUB_REPOSITORY -replace '.+/' }
    # Download missing apps - or add then to build folders if the artifact doesn't exist
    $appsToDownload = [ordered]@{
        "appFolders" = @{
            "Mask" = "Apps"
            "Downloads" = $downloadAppFolders
            "Downloaded" = 0
        }
        "testFolders" = @{
            "Mask" = "TestApps"
            "Downloads" = $downloadTestFolders
            "Downloaded" = 0
        }
        "bcptTestFolders" = @{
            "Mask" = "TestApps"
            "Downloads" = $downloadBcptTestFolders
            "Downloaded" = 0
        }
    }
    $additionalDataForTelemetry = [System.Collections.Generic.Dictionary[[System.String], [System.String]]]::new()
    $appsToDownload.Keys | ForEach-Object {
        $appType = $_
        $mask = $appsToDownload."$appType".Mask
        $downloads = $appsToDownload."$appType".Downloads
        $thisArtifactFolder = Join-Path $buildArtifactFolder $mask
        if (!(Test-Path $thisArtifactFolder)) {
            New-Item $thisArtifactFolder -ItemType Directory | Out-Null
        }
        if ($downloads) {
            Write-Host "Downloading from $mask"
            $tempFolder = NewTemporaryFolder
            if ($buildMode -eq 'Default') {
                $artifactMask = $mask
            }
            else {
                $artifactMask = "$buildMode$mask"
            }
            $runArtifact = GetArtifactsFromWorkflowRun -workflowRun $baselineWorkflowRunId -token $token -api_url $env:GITHUB_API_URL -repository $env:GITHUB_REPOSITORY -mask $artifactMask -projects $projectName
            if ($runArtifact) {
                if ($runArtifact -is [Array]) {
                    throw "Multiple artifacts found with mask $artifactMask for project $projectName"
                }
                $file = DownloadArtifact -path $tempFolder -token $token -artifact $runArtifact
                $artifactFolder = Join-Path $tempFolder $mask
                Expand-Archive -Path $file -DestinationPath $artifactFolder -Force
                Remove-Item -Path $file -Force
                $downloads | ForEach-Object {
                    $appJsonPath = Join-Path $projectPath "$_/app.json"
                    $appJson = Get-Content -Encoding UTF8 -Path $appJsonPath -Raw | ConvertFrom-Json
                    $appName = ("$($appJson.Publisher)_$($appJson.Name)".Split([System.IO.Path]::GetInvalidFileNameChars()) -join '') + "_*.*.*.*.app"
                    $appPath = Join-Path $artifactFolder $appName
                    if (Test-Path $appPath) {
                        $item = Get-Item -Path $appPath
                        Write-Host "Copy $($item.Name) to build folders"
                        Copy-Item -Path $item.FullName -Destination $thisArtifactFolder -Force
                        $appsToDownload."$appType".Downloaded++
                    }
                }
            }
            Remove-Item -Path $tempFolder -Recurse -force
        }
        $additionalDataForTelemetry.Add("$($appType)ToDownload", $appsToDownload."$appType".Downloads.Count)
        $additionalDataForTelemetry.Add("$($appType)Downloaded", $appsToDownload."$appType".Downloaded)
    }
    Trace-Information -Message "Incremental builds (apps)" -AdditionalData $additionalDataForTelemetry
}

<#
.SYNOPSIS
    Computes the existing project build plan against a supplied baseline.
.PARAMETER baseFolder
    Repository root containing the projects.
.PARAMETER baselineWorkflowSHA
    Selected baseline commit for the ordinary modified-files comparison.
.PARAMETER buildAllProjects
    Whether event/settings or a missing baseline already require a full build.
.PARAMETER publishSkippedProjects
    Includes skipped projects when their artifacts must be republished.
.PARAMETER maxBuildDepth
    Maximum supported dependency depth; zero leaves it unrestricted.
.OUTPUTS
    Plan containing full-build status, modified files, projects, dependencies and build order.
#>
function Get-IncrementalBuildInfo {
    param(
        [string] $baseFolder,
        [string] $baselineWorkflowSHA,
        [bool] $buildAllProjects,
        [bool] $publishSkippedProjects = $false,
        [int] $maxBuildDepth = 0
    )

    $modifiedFiles = @()
    if (!$buildAllProjects) {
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
    if (!$buildAllProjects) {
        Write-Host "::group::Determine Incremental Build"
        $buildAllProjects = Get-BuildAllProjects -modifiedFiles $modifiedFiles -baseFolder $baseFolder
        Write-Host "::endgroup::"
    }
    Write-Host "::group::Get Projects To Build"
    $allProjects, $modifiedProjects, $projectsToBuild, $projectDependencies, $buildOrder = Get-ProjectsToBuild -baseFolder $baseFolder -buildAllProjects ($buildAllProjects -or $publishSkippedProjects) -modifiedFiles $modifiedFiles -maxBuildDepth $maxBuildDepth
    Write-Host "::endgroup::"
    return @{
        buildAllProjects = $buildAllProjects
        modifiedFiles = $modifiedFiles
        allProjects = $allProjects
        modifiedProjects = $modifiedProjects
        projectsToBuild = $projectsToBuild
        projectDependencies = $projectDependencies
        buildOrder = $buildOrder
    }
}

<#
.SYNOPSIS
    Tests whether the event and initialization settings enable merge-queue baselines.
.PARAMETER ghEventName
    GitHub event name; only actual pull_request events are eligible.
.PARAMETER settings
    Repository initialization settings containing incrementalBuilds controls.
.PARAMETER buildAllProjects
    Existing event/settings full-build decision; a full build disables this feature.
.OUTPUTS
    Boolean eligibility without discovery, artifact lookup or other side effects.
#>
function Test-UseMergeQueueBaseline {
    [OutputType([bool])]
    param(
        [string] $ghEventName,
        [PSCustomObject] $settings,
        [bool] $buildAllProjects
    )

    return (!$buildAllProjects -and $ghEventName -eq 'pull_request' -and
        $settings.incrementalBuilds.PSObject.Properties.Name -contains 'useMergeQueueBaseline' -and
        $settings.incrementalBuilds.useMergeQueueBaseline -and $settings.incrementalBuilds.mode -eq 'modifiedApps')
}

<#
.SYNOPSIS
    Discovers and validates a merge-queue baseline together with its actual build plan.
.DESCRIPTION
    Called after Test-UseMergeQueueBaseline accepts the event/settings.
.PARAMETER token
    GitHub access token used for candidate and artifact lookup.
.PARAMETER baseFolder
    Repository root used for project planning.
.PARAMETER settings
    Initialization settings containing the repository-level incremental-build controls.
.PARAMETER maxBuildDepth
    Maximum supported dependency depth; zero leaves it unrestricted.
.OUTPUTS
    A runId/sha hashtable, or nothing so the caller can select CI/CD.
    Candidate planning is only for validation; the caller uses its normal planning flow.
    Lookup and availability errors propagate.
#>
function Get-MergeQueueBaseline {
    param(
        [string] $token,
        [string] $baseFolder,
        [PSCustomObject] $settings,
        [int] $maxBuildDepth = 0
    )

    $ghEvent = Get-Content $env:GITHUB_EVENT_PATH -Encoding UTF8 | ConvertFrom-Json | ConvertTo-HashTable -recurse
    $targetCommitSHA = if ($ghEvent['pull_request'] -and $ghEvent['pull_request']['base']) { $ghEvent['pull_request']['base']['sha'] }
    if ([string]::IsNullOrWhiteSpace($targetCommitSHA)) {
        OutputNotice "PR event base SHA is missing; keeping CI/CD baseline."
        return
    }
    $candidate = FindSuccessfulMergeQueueRun -token $token -headSHA $targetCommitSHA -retention $settings.incrementalBuilds.retentionDays
    if (!$candidate) { return }
    $incrementalBuildInfo = Get-IncrementalBuildInfo -baseFolder $baseFolder -baselineWorkflowSHA $candidate.head_sha -buildAllProjects $false -maxBuildDepth $maxBuildDepth
    if (!(Test-MergeQueueBaselineArtifacts -candidate $candidate -token $token -baseFolder $baseFolder -buildOrder $incrementalBuildInfo.buildOrder -projectDependencies $incrementalBuildInfo.projectDependencies)) {
        OutputNotice "Merge-group artifacts do not cover the build plan; recomputing with the CI/CD baseline."
        return
    }
    return @{ runId = $candidate.id; sha = $candidate.head_sha }
}

<#
.SYNOPSIS
    Checks queue artifact availability for the candidate's actual workflow build plan.
.PARAMETER candidate
    Successful merge-group run returned by FindSuccessfulMergeQueueRun.
.PARAMETER token
    GitHub access token used to list artifacts.
.PARAMETER baseFolder
    Repository root used to resolve project settings and folders.
.PARAMETER buildOrder
    Planned build levels from Get-ProjectsToBuild, each containing buildDimensions.
.PARAMETER projectDependencies
    Map of project paths to their direct and transitive dependency project paths.
.OUTPUTS
    Boolean eligibility. Unexpected API/settings errors propagate.
#>
function Test-MergeQueueBaselineArtifacts {
    [OutputType([bool])]
    param(
        [hashtable] $candidate,
        [string] $token,
        [string] $baseFolder,
        [array] $buildOrder,
        [hashtable] $projectDependencies
    )

    $requiredDimensions = @{}
    foreach ($level in $buildOrder) {
        foreach ($dimension in $level.buildDimensions) {
            $project = $dimension.project
            $buildMode = $dimension.buildMode
            $requiredDimensions["$project|$buildMode"] = @{ project = $project; buildMode = $buildMode; buildOutput = $true }
            if ($projectDependencies.ContainsKey($project)) {
                foreach ($dependencyProject in $projectDependencies[$project]) {
                    $dependencySettings = ReadSettings -baseFolder $baseFolder -project $dependencyProject
                    $dependencyBuildMode = $buildMode
                    if ($buildMode -ne 'Default' -and $dependencySettings.buildModes -notcontains $buildMode) {
                        $dependencyBuildMode = 'Default'
                    }
                    $key = "$dependencyProject|$dependencyBuildMode"
                    if (!$requiredDimensions.ContainsKey($key)) {
                        $requiredDimensions[$key] = @{ project = $dependencyProject; buildMode = $dependencyBuildMode; buildOutput = $false }
                    }
                }
            }
        }
    }

    # Check each required project/mode once; unrelated repository projects are not candidates for reuse.
    $artifactPages = @{}
    foreach ($dimension in $requiredDimensions.Values) {
        $project = $dimension.project
        $buildMode = $dimension.buildMode
        $projectSettings = ReadSettings -baseFolder $baseFolder -project $project -buildMode $buildMode
        ResolveProjectFolders -baseFolder $baseFolder -project $project -projectSettings ([ref] $projectSettings)
        $projectName = $project
        if (!$projectName -or $projectName -eq '.') { $projectName = $env:GITHUB_REPOSITORY -replace '.+/' }
        $prefix = ''
        if ($buildMode -ne 'Default') { $prefix = $buildMode }
        $masks = @()
        if ($projectSettings.appFolders.Count -gt 0) { $masks += 'Apps' }
        if (!$projectSettings.doNotBuildTests -and ($projectSettings.testFolders.Count -gt 0 -or $projectSettings.bcptTestFolders.Count -gt 0)) { $masks += 'TestApps' }
        if ($dimension.buildOutput) { $masks += 'BuildOutput' }
        if ($projectSettings.generateDependencyArtifact) { $masks += 'Dependencies' }
        foreach ($mask in $masks) {
            $artifacts = @(GetArtifactsFromWorkflowRun -workflowRun $candidate.id -token $token -api_url $env:GITHUB_API_URL -repository $env:GITHUB_REPOSITORY -mask "$prefix$mask" -projects $projectName -artifactPages $artifactPages)
            if ($artifacts.Count -ne 1) {
                OutputNotice "Merge-group run $($candidate.id) has no unique usable $prefix$mask artifact for $projectName."
                return $false
            }
        }
    }
    return $true
}

Export-ModuleMember *-*
