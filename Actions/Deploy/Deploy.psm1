. (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)
Import-Module (Join-Path $PSScriptRoot '..\.Modules\AdminCenterApi.psm1') -Force -DisableNameChecking

$script:ptePublishingApi = ''

function Test-AdminCenterAuthorizationError {
    Param([System.Management.Automation.ErrorRecord] $errorRecord)

    $statusCode = 0
    if ($errorRecord.Exception.PSObject.Properties['Response'] -and $errorRecord.Exception.Response) {
        $statusCode = [int]$errorRecord.Exception.Response.StatusCode
    }
    return $statusCode -in 401,403
}

<#
    .SYNOPSIS
        Get the head ref from a PR
    .PARAMETER repository
        Repository to search in
    .PARAMETER prId
        The PR Id
    .PARAMETER token
        The GitHub token running the action
#>
function GetHeadRefFromPRId {
    Param(
        [Parameter(Mandatory = $true)]
        [string] $repository,
        [Parameter(Mandatory = $true)]
        [string] $prId,
        [Parameter(Mandatory = $true)]
        [string] $token
    )

    $headers = GetHeaders -token $token

    $pullsURI = "$($ENV:GITHUB_API_URL)/repos/$repository/pulls/$prId"
    Write-Host "- $pullsURI"
    $pr = (InvokeWebRequest -Headers $headers -Uri $pullsURI).Content | ConvertFrom-Json

    return $pr.head.ref
}

<#
    .SYNOPSIS
        Get the deployment settings for an environment, including overrides from the DeployTo<environmentName> setting
    .PARAMETER deploymentEnvironmentsJson
        The settings for all Deployment Environments (JSON)
    .PARAMETER environmentName
        Name of the environment
    .PARAMETER settings
        AL-Go settings, which might contain a DeployTo<environmentName> setting
#>
function GetDeploymentSettings {
    Param(
        [Parameter(Mandatory = $true)]
        [string] $deploymentEnvironmentsJson,
        [Parameter(Mandatory = $true)]
        [string] $environmentName,
        [Parameter(Mandatory = $true)]
        [hashtable] $settings
    )

    $deploymentEnvironments = $deploymentEnvironmentsJson | ConvertFrom-Json | ConvertTo-HashTable -recurse
    $deploymentSettings = $deploymentEnvironments."$environmentName"

    $envName = $environmentName.Split(' ')[0]
    # Check DeployTo<environmentName> setting (it could have been added in the environment-specific settings)
    $settingsName = "DeployTo$envName"
    if ($settings.ContainsKey($settingsName)) {
        # If a DeployTo<environmentName> setting exists - use values from this (over the defaults)
        Write-Host "Setting $settingsName"
        $deployTo = $settings."$settingsName"
        $keys = @($deployTo.Keys)
        foreach($key in $keys) {
            if ($deploymentSettings.ContainsKey($key)) {
                if ($null -ne $deploymentSettings."$key" -and $null -ne $deployTo."$key" -and $deploymentSettings."$key".GetType().Name -ne $deployTo."$key".GetType().Name) {
                    if ($key -eq "runs-on" -and $deployTo."$key" -is [Object[]]) {
                        # Support setting runs-on as an array in settings to not break old settings
                        # See https://github.com/microsoft/AL-Go/issues/1182
                        $deployTo."$key" = $deployTo."$key" -join ','
                    }
                    else {
                        Write-Host "::WARNING::The property $key in $settingsName is expected to be of type $($deploymentSettings."$key".GetType().Name)"
                    }
                }
                Write-Host "Property $key = $($deployTo."$key")"
                $deploymentSettings."$key" = $deployTo."$key"
            }
            else {
                $deploymentSettings += @{
                    "$key" = $deployTo."$key"
                }
            }
        }
    }
    return $deploymentSettings
}

<#
    .SYNOPSIS
        Get the effective failOnAppVersionDowngrade setting for an environment
    .DESCRIPTION
        A failOnAppVersionDowngrade value in DeployTo<environmentName> takes precedence over the global failOnAppVersionDowngrade setting.
    .PARAMETER deploymentSettings
        Deployment settings for the environment (as returned by GetDeploymentSettings)
    .PARAMETER settings
        AL-Go settings
#>
function GetFailOnAppVersionDowngrade {
    Param(
        [Parameter(Mandatory = $true)]
        [hashtable] $deploymentSettings,
        [Parameter(Mandatory = $true)]
        [hashtable] $settings
    )

    if ($deploymentSettings.ContainsKey('failOnAppVersionDowngrade')) {
        return [bool]$deploymentSettings.failOnAppVersionDowngrade
    }
    if ($settings.ContainsKey('failOnAppVersionDowngrade')) {
        return [bool]$settings.failOnAppVersionDowngrade
    }
    return $false
}

<#
    .SYNOPSIS
        Get apps and dependencies from artifacts
    .PARAMETER token
        The GitHub token running the action
    .PARAMETER artifactsFolder
        The folder where artifacts are stored
    .PARAMETER deploymentSettings
        Deployment settings for the action
    .PARAMETER artifactsVersion
        Version of the artifacts to use (optional) - This is only used for PR deployments and should take the form of PR_X
#>
function GetAppsAndDependenciesFromArtifacts {
    Param(
        [Parameter(HelpMessage = "The GitHub token running the action", Mandatory = $false)]
        [string] $token,
        [Parameter(Mandatory = $true)]
        [string] $artifactsFolder,
        [Parameter(Mandatory = $true)]
        [hashtable] $deploymentSettings,
        [Parameter(Mandatory = $false)]
        [string] $artifactsVersion = ''
    )
    OutputDebugFunctionCall
    OutputGroupStart -Message "GetAppsAndDependenciesFromArtifacts"
    $apps = @()
    $dependencies = @()
    $artifactsFolder = Join-Path $ENV:GITHUB_WORKSPACE $artifactsFolder
    $TestsTestLibrariesAppId = "5d86850b-0d76-4eca-bd7b-951ad998e997"

    # Determine buildMode prefix for artifact names based on settings
    $buildModePrefix = 'default'
    if ($deploymentSettings.Keys -contains "buildMode") {
        $buildModePrefix = $deploymentSettings.buildMode
    }

    # If buildMode is not defined or is 'default', set it to empty string
    if ($null -eq $buildModePrefix -or $buildModePrefix -eq 'default') {
        $buildModePrefix = ''
    }

    if (Test-Path $artifactsFolder -PathType Container) {
        $deploymentSettings.Projects.Split(',') | ForEach-Object {
            $project = $_.Replace('\','_').Replace('/','_')
            $artifactVersionFilter = '*.*.*.*'
            $refname = "$ENV:GITHUB_REF_NAME".Replace('/','_')
            # Artifacts from PRs are named differently - project-ref-Apps-PRx-date
            if ($artifactsVersion -like "PR_*") {
                $prId = $artifactsVersion.SubString(3)
                $intId = 0
                if (!([Int]::TryParse($prId, [ref] $intId))) {
                    OutputGroupEnd
                    throw "Invalid PR id: $prId"
                }
                $artifactVersionFilter = "PR$prId-*"
                $refname = (GetHeadRefFromPRId -repository $ENV:GITHUB_REPOSITORY -prId $prId -token $token).Replace('/','_')
            }
            Write-Host "project '$project'"

            $allApps = @()
            OutputDebug -message "projectApps filter: $project-$refname-$($buildModePrefix)Apps-$artifactVersionFilter"
            $projectApps = @((Get-ChildItem -Path $artifactsFolder -Filter "$project-$refname-$($buildModePrefix)Apps-$artifactVersionFilter") | ForEach-Object { $_.FullName })
            $projectTestApps = @()
            if ($deploymentSettings.includeTestAppsInSandboxEnvironment) {
                Write-Host "Including test apps for deployment"
                OutputDebug -message "projectTestApps filter: $project-$refname-$($buildModePrefix)TestApps-$artifactVersionFilter"
                $projectTestApps = @((Get-ChildItem -Path $artifactsFolder -Filter "$project-$refname-$($buildModePrefix)TestApps-$artifactVersionFilter") | ForEach-Object { $_.FullName })
            }
            if ($deploymentSettings.excludeAppIds) {
                Write-Host "Excluding apps with ids $($deploymentSettings.excludeAppIds) from deployment"
            }
            if ($deploymentSettings.DependencyInstallMode -ne "ignore") {
                OutputDebug -message "projectDependencies filter: $project-$refname-$($buildModePrefix)Dependencies-$artifactVersionFilter/*.app"
                $dependencies += @((Get-ChildItem -Path (Join-Path $artifactsFolder "$project-$refname-$($buildModePrefix)Dependencies-$artifactVersionFilter/*.app")) | ForEach-Object { $_.FullName } )
            }
            if (!($projectApps)) {
                if ($project -ne '*') {
                    OutputGroupEnd
                    throw "There are no artifacts present in $artifactsFolder matching $project-$refname-$($buildModePrefix)Apps-<version>."
                }
            }
            else {
                $allApps += $projectApps
            }
            if ($deploymentSettings.includeTestAppsInSandboxEnvironment -and !($projectTestApps)) {
                if ($project -ne '*') {
                    OutputWarning -message "There are no artifacts present in $artifactsFolder matching $project-$refname-$($buildModePrefix)TestApps-<version>."
                }
            }
            else {
                $allApps += $projectTestApps
            }
            # Go through all .app files and exclude any with ids in the excludeAppIds list
            # Also exclude apps with direct dependencies on Tests-TestLibraries
            if ($allApps) {
                foreach($folder in $allApps) {
                    foreach($app in (Get-ChildItem -Path $folder -Filter "*.app")) {
                        Write-Host "Processing app: $($app.Name)"
                        $appJson = Get-AppJsonFromAppFile -appFile $app.FullName
                        if ($appJson.id -notin $deploymentSettings.excludeAppIds) {
                            # If app should be included, verify that it does not depend on Tests-TestLibraries
                            $unknownDependenciesForApp = @()
                            Sort-AppFilesByDependencies -appFiles @($app.FullName) -unknownDependencies ([ref]$unknownDependenciesForApp) -WarningAction SilentlyContinue | Out-Null
                            $unknownDependenciesForApp | ForEach-Object {
                                if ($_.Split(':')[0] -eq $TestsTestLibrariesAppId) {
                                    OutputWarning -message "Test-TestLibraries can't be installed - skipping app $($app.Name)"
                                    continue
                                }
                            }

                            $apps += $app.FullName
                            Write-Host "App $($app.Name) with id $($appJson.id) included in deployment"
                        }
                        else {
                            Write-Host "App $($app.Name) with id $($appJson.id) excluded from deployment"
                        }
                    }
                }
            }
        }
    }
    else {
        OutputGroupEnd
        throw "Artifact $artifactsFolder was not found. Make sure that the artifact files exist and files are not corrupted."
    }
    OutputGroupEnd
    return $apps, $dependencies
}

<#
    .SYNOPSIS
        Check if an app needs to be installed or upgraded based on the app.json and the installed version.
    .PARAMETER appJson
        The app.json object of the app to check.
    .PARAMETER installedApp
        The installed app object to compare against.
    .PARAMETER installMode
        The mode of installation, can be 'ignore', 'upgrade', 'forceUpgrade'.
#>
function CheckIfAppNeedsInstallOrUpgrade {
    Param(
        [PSCustomObject] $appJson,
        $installedApp,
        [string] $installMode
    )
    OutputDebugFunctionCall

    $needsInstall = $false
    $needsUpgrade = $false
    if ($installedApp) {
        $dependencyVersion = [version]::new($appJson.Version)
        $installedVersion = [version]::new("$($installedApp.versionMajor).$($installedApp.versionMinor).$($installedApp.versionBuild).$($installedApp.versionRevision)")
        if ($dependencyVersion -gt $installedVersion) {
            $msg = "Dependency app $($appJson.name) is already installed in version $installedVersion, which is lower than $dependencyVersion."
            if ($installMode -eq 'upgrade') {
                Write-Host "$msg Needs upgrade."
                $needsUpgrade = $true
            }
            else {
                OutputWarning -message "$msg Set DependencyInstallMode to 'upgrade' or 'forceUpgrade' to upgrade dependencies."
            }
        }
        elseif ($dependencyVersion -lt $installedVersion) {
            Write-Host "Dependency app $($appJson.name) is already installed in version $installedVersion, which is higher than $dependencyVersion, used in app.json."
        }
        else {
            Write-Host "Dependency app $($appJson.name) is already installed in version $installedVersion."
        }
    }
    else {
        Write-Host "Dependency app $($appJson.name) is not installed."
        $needsInstall = ($installMode -ne 'ignore')
    }
    return $needsInstall, $needsUpgrade
}

<#
    .SYNOPSIS
        Check installed apps against the provided app files and emit warnings if the installed version is higher than the version in the app file.
    .PARAMETER bcAuthContext
        The Business Central authentication context.
    .PARAMETER environment
        The environment to check installed apps in.
    .PARAMETER appFiles
        The list of app files to check against installed apps.
    .PARAMETER failOnDowngrade
        Throw an error instead of emitting a warning when an installed version is higher than the version in the app file.
#>
function CheckInstalledApps {
    Param(
        [hashtable] $bcAuthContext,
        [string] $environment,
        [string[]] $appFiles,
        [switch] $failOnDowngrade
    )
    OutputDebugFunctionCall

    $violations = @()
    $installedApps = GetInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment
    foreach($appFile in $appFiles) {
        # Get AppJson (works for full .app files, symbol files and also runtime packages)
        $appJson = Get-AppJsonFromAppFile -appFile $appFile
        $installedApp = $installedApps | Where-Object { $_.id -eq $appJson.id }

        # Check if the version of the installed app is lower than the version in the app file
        if ($installedApp) {
            $currentVersion = [version]::new($appJson.Version)
            $installedVersion = [version]::new("$($installedApp.versionMajor).$($installedApp.versionMinor).$($installedApp.versionBuild).$($installedApp.versionRevision)")

            if ($currentVersion -lt $installedVersion) {
                if ($failOnDowngrade) {
                    $violations += "App '$($appJson.name)' is already installed in version $installedVersion, which is higher than artifact version $currentVersion."
                }
                else {
                    OutputWarning -message "App $($appJson.name) is already installed in version $installedVersion, which is higher than $currentVersion, used in app.json. In order to install version $currentVersion, the higher version must be uninstalled first."
                }
            }
        }
    }
    if ($violations.Count -gt 0) {
        throw "Downgrade check failed: $($violations -join ' ')"
    }
}

<#
    .SYNOPSIS
        Read installed apps using the selected API, or the original BCH API for non-PTE work.
    .PARAMETER bcAuthContext
        Original BCH authentication context, used only for Automation reads.
    .PARAMETER environment
        Target environment.
    .PARAMETER publishingApi
        Optional explicit read API. By default uses the selected PTE API, or BCH before selection.
#>
function GetInstalledExtensions {
    Param(
        [hashtable] $bcAuthContext,
        [string] $environment,
        [ValidateSet('', 'AdminCenter', 'Automation')]
        [string] $publishingApi = $script:ptePublishingApi
    )

    if ($publishingApi -eq 'AdminCenter') {
        return Get-AdminCenterInstalledExtensions -environment $environment
    }
    return Get-BcInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment | Where-Object { $_.isInstalled }
}

<#
    .SYNOPSIS
        Select the PTE publishing API once, before this action publishes any PTEs.
    .PARAMETER bcAuthContext
        Original BCH authentication context, used only for the Automation authorization fallback.
    .PARAMETER environment
        Target environment.
#>
function Initialize-PTEPublishingApi {
    Param(
        [hashtable] $bcAuthContext,
        [string] $environment
    )

    $publishingApi = 'AdminCenter'
    $authorizationDetails = ''
    $applicationVersion = $null
    try {
        $extensions = @(Get-AdminCenterInstalledExtensions -environment $environment)
    }
    catch {
        $probeError = $_
        if (Test-AdminCenterAuthorizationError -errorRecord $probeError) {
            $authorizationDetails = "$probeError"
            $extensions = @(GetInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment -publishingApi Automation)
        }
        else {
            try {
                $extensions = @(GetInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment -publishingApi Automation)
                $applicationVersion = GetPTEApplicationVersion -extensions $extensions -environment $environment
            }
            catch {
                throw $probeError
            }
            if ($applicationVersion -ge [version]'29.0.0.0') { throw $probeError }
            OutputWarning -message "Admin Center probe failed: $probeError. Environment $environment is running BC $applicationVersion, which uses Automation for PTE publishing."
        }
        $publishingApi = 'Automation'
    }
    if ($null -eq $applicationVersion) {
        $applicationVersion = GetPTEApplicationVersion -extensions $extensions -environment $environment
    }
    if ($applicationVersion -lt [version]'29.0.0.0') {
        $publishingApi = 'Automation'
    }
    elseif ($publishingApi -eq 'Automation') {
        OutputWarning -message "Admin Center authorization failed: $authorizationDetails. Update your administration center permissions: https://github.com/microsoft/AL-Go/blob/main/Workshop/ContinuousDeployment.md#pte-deployment-authorization. Using the Automation API for PTE publishing throughout this Deploy action. Automation PTE upload is planned for removal in 2027 release wave 1."
    }
    Write-Host "Target BC $applicationVersion - using $publishingApi for PTE publishing throughout this Deploy action"
    $script:ptePublishingApi = $publishingApi
}

<#
    .SYNOPSIS
        Publish primary apps or PTE dependencies through the action-selected API.
    .DESCRIPTION
        Delegates the original packages to BcContainerHelper or the Admin Center batch publisher,
        as selected at Deploy initialization before PTE operations. Failures never switch APIs.
    .PARAMETER bcAuthContext
        Original BCH authentication context, used only by the Automation publisher.
    .PARAMETER environment
        Target Business Central environment name.
    .PARAMETER appFiles
        App packages or archives to publish.
    .PARAMETER schemaSyncMode
        Existing helper-compatible sync mode: Add or Force (mapped to ForceSync for Admin Center).
#>
function PublishPTEApps {
    Param(
        [hashtable] $bcAuthContext,
        [string] $environment,
        [string[]] $appFiles,
        [ValidateSet('Add', 'Force')]
        [string] $schemaSyncMode = 'Add'
    )

    if (!$script:ptePublishingApi) {
        throw 'The PTE publishing API must be initialized before publishing.'
    }
    if ($script:ptePublishingApi -eq 'Automation') {
        Publish-PerTenantExtensionApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles -SchemaSyncMode $schemaSyncMode
    }
    elseif ($script:ptePublishingApi -eq 'AdminCenter') {
        Install-AdminCenterPTEApps -environment $environment -appFiles $appFiles -schemaSyncMode $schemaSyncMode
    }
    else {
        throw "Invalid PTE publishing API: $script:ptePublishingApi"
    }
}

<#
    .SYNOPSIS
        Unpublish old, uninstalled versions of the deployed apps from a Business Central environment.
    .DESCRIPTION
        After a new version of a Per Tenant Extension is installed, previous versions remain published (but uninstalled)
        and clutter Extension Management. This function unpublishes those old versions using the automation API v2.0
        Microsoft.NAV.unpublish action. Only versions that are not installed AND older than a currently installed version
        of the same app (matched by app id) are unpublished. Automation cleanup requires BC 25.4 or later,
        including after fallback.
        For Admin Center publishing, Business Central manages cleanup in the background. Background cleanup may
        be delayed; its timing and retained versions are not guaranteed. Read-only Automation API calls determine
        the installed Application version.
        The function is non-fatal: any failure is reported as a warning and never fails the deployment.
    .PARAMETER bcAuthContext
        The Business Central authentication context.
    .PARAMETER environment
        The environment to unpublish old app versions from.
    .PARAMETER appFiles
        The list of deployed app files. Only the app id is read from these files to identify which apps to clean up;
        for each such app, published versions are compared against the version currently installed in the environment
        (not the deployed artifact version), and uninstalled versions older than the installed version are unpublished.
#>
function UnpublishOldAppVersions {
    Param(
        [hashtable] $bcAuthContext,
        [string] $environment,
        [string[]] $appFiles
    )
    OutputDebugFunctionCall

    try {
        if ($script:ptePublishingApi -eq 'AdminCenter') {
            OutputWarning -message "AL-Go skips explicit cleanup for Admin Center publishing to $environment. Business Central manages cleanup in the background, which may be delayed; cleanup timing and retained versions are not guaranteed. The deployment remains successful."
            return
        }
        # Deployed app ids read from the .app files
        $deployedApps = @($appFiles | ForEach-Object {
            $appJson = Get-AppJsonFromAppFile -appFile $_
            [PSCustomObject]@{ Id = $appJson.id }
        })
        if ($deployedApps.Count -eq 0) {
            return
        }

        $authContext = Renew-BcAuthContext -bcAuthContext $bcAuthContext
        $headers = @{ "Authorization" = "Bearer $($authContext.AccessToken)" }
        $automationApiUrl = "$($bcContainerHelperConfig.apiBaseUrl.TrimEnd('/'))/v2.0/$environment/api/microsoft/automation/v2.0"

        $companies = (Invoke-RestMethod -Method Get -Uri "$automationApiUrl/companies" -Headers $headers -UseBasicParsing).value
        if (-not $companies) {
            OutputWarning -message "Could not find any company in environment $environment - skipping unpublish of old app versions."
            return
        }
        $companyId = $companies[0].id
        $companyUrl = "$automationApiUrl/companies($companyId)"
        $extensions = @((Invoke-RestMethod -Method Get -Uri "$companyUrl/extensions" -Headers $headers -UseBasicParsing).value)

        $applicationVersion = GetPTEApplicationVersion -extensions $extensions -environment $environment
        if ($applicationVersion -lt [version]'25.4.0.0') {
            OutputWarning -message "Unpublishing old app versions requires Business Central 25.4 or later; environment $environment is running $applicationVersion."
            return
        }

        foreach($deployed in $deployedApps) {
            # All published versions of this app (installed and uninstalled)
            $matching = @($extensions | Where-Object { $_.id -eq $deployed.Id })
            if ($matching.Count -le 1) {
                # Only one (or no) published version - nothing to clean up
                continue
            }
            # Use the currently installed version as the cleanup threshold. The environment may have a newer
            # version installed than the deployed artifact, which PublishPTEApps treats as success.
            $installedVersions = @($matching | Where-Object { $_.isInstalled } | ForEach-Object { [version]::new($_.versionMajor, $_.versionMinor, $_.versionBuild, $_.versionRevision) })
            if ($installedVersions.Count -eq 0) {
                # No installed version - nothing to clean up against
                continue
            }
            $installedVersion = @($installedVersions | Sort-Object -Descending)[0]
            foreach($old in $matching) {
                $oldVersion = [version]::new($old.versionMajor, $old.versionMinor, $old.versionBuild, $old.versionRevision)
                if ($old.isInstalled -or $oldVersion -ge $installedVersion) {
                    # Keep anything still installed and any version at or above the installed version
                    continue
                }
                Write-Host "Unpublishing $($old.displayName) v$oldVersion"
                try {
                    Invoke-RestMethod -Method Post -Headers $headers -Body '{}' -ContentType 'application/json' -UseBasicParsing `
                        -Uri "$companyUrl/extensions($($old.packageId))/Microsoft.NAV.unpublish" | Out-Null
                }
                catch {
                    OutputWarning -message "Failed to unpublish $($old.displayName) v$($oldVersion): $($_.Exception.Message)"
                }
            }
        }
    }
    catch {
        OutputWarning -message "Unpublishing old app versions in environment $environment failed: $($_.Exception.Message)"
    }
}

<#
    .SYNOPSIS
        Install or upgrade apps in Business Central.
    .PARAMETER bcAuthContext
        The Business Central authentication context.
    .PARAMETER environment
        The environment to install or upgrade apps in.
    .PARAMETER apps
        The list of app files to install or upgrade.
    .PARAMETER installMode
        The mode of installation, can be 'ignore', 'upgrade', 'forceUpgrade'.
#>
function InstallOrUpgradeApps {
    Param(
        [hashtable] $bcAuthContext,
        [string] $environment,
        [string[]] $apps,
        [string] $installMode
    )
    OutputDebugFunctionCall

    $schemaSyncMode = 'Add'
    if ($installMode -eq 'ForceUpgrade') {
        $schemaSyncMode = 'Force'
        $installMode = 'upgrade'
    }

    $tempPath = NewTemporaryFolder
    try {
        Copy-AppFilesToFolder -appFiles $apps -folder $tempPath | Out-Null
        $apps = @(Get-ChildItem -Path $tempPath -Filter *.app | ForEach-Object { $_.FullName })
        $installedApps = @(GetInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment)
        $PTEsToInstall = @()
        # Run through all apps and install or upgrade AppSource apps first (and collect PTEs)
        foreach($app in $apps) {
            # Get AppJson (works for full .app files, symbol files and also runtime packages)
            $appJson = Get-AppJsonFromAppFile -appFile $app
            $isPTE = ($appjson.idRanges.from -lt 100000 -and $appjson.idRanges.from -ge 50000)
            $installedApp = $installedApps | Where-Object { $_.id -eq $appJson.id }
            $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode
            if ($needsUpgrade) {
                if (-not $isPTE -and $installedApp.publishedAs.Trim() -eq 'Dev') {
                    OutputWarning -message "Dependency AppSource App $($appJson.name) is published in Dev scope. Cannot upgrade."
                    $needsUpgrade = $false
                }
            }
            if ($needsUpgrade -or $needsInstall) {
                if ($isPTE) {
                    $PTEsToInstall += $app
                }
                else {
                    Install-BcAppFromAppSource -bcAuthContext $bcAuthContext -environment $environment -appId $appJson.id -acceptIsvEula -installOrUpdateNeededDependencies -allowInstallationOnProduction
                    # Update installed apps list as dependencies may have changed / been installed
                    $installedApps = @(GetInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment)
                }
            }
        }
        if ($PTEsToInstall) {
            # Install or upgrade PTEs
            PublishPTEApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $PTEsToInstall -SchemaSyncMode $schemaSyncMode
        }
    }
    finally {
        Remove-Item -Path $tempPath -Force -Recurse
    }
}

<#
    .SYNOPSIS
        Install unknown dependencies in Business Central.
    .PARAMETER bcAuthContext
        The Business Central authentication context.
    .PARAMETER environment
        The environment to install unknown dependencies in.
    .PARAMETER apps
        The list of unknown dependency apps to install.
    .PARAMETER installMode
        The mode of installation, can be 'ignore', 'upgrade', 'forceUpgrade'.
#>
function InstallUnknownDependencies {
    Param(
        [hashtable] $bcAuthContext,
        [string] $environment,
        [string[]] $apps,
        [string] $installMode
    )
    OutputDebugFunctionCall

    Write-Host "Installing unknown dependencies: $($apps -join ', ')"
    try {
        $installedApps = Get-BcInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment | Where-Object { $_.isInstalled }
        # Run through all apps and install or upgrade AppSource apps first (and collect PTEs)
        foreach($app in $apps) {
            # The output of Sort-AppFilesByDependencies is in the format of "AppId:AppName"
            $appId, $appName = $app.Split(':')
            $appVersion = ""
            if ($appName -like 'Microsoft__EXCLUDE_*') {
                Write-Host "App $appName is ignored as it is marked as EXCLUDE"
                continue
            }
            elseif ($appName -match "_(\d+\.\d+\.\d+\.\d+)\.app$") {
                $appVersion = $matches.1
            } else {
                Write-Host "Version not found or incorrect format for unknown dependency $app"
                continue
            }
            # Create a fake appJson with the properties used in CheckIfAppNeedsInstallOrUpgrade
            $appJson = @{
                "name" = $appName
                "id" = $appId
                "Version" = $appVersion
            }

            $installedApp = $installedApps | Where-Object { $_.id -eq $appJson.id }
            $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode
            OutputDebug -message "Checking app $($appJson.name): needsInstall=$needsInstall, needsUpgrade=$needsUpgrade"
            if ($needsUpgrade) {
                if ($installedApp.publishedAs.Trim() -eq 'Dev') {
                    OutputWarning -message "Dependency AppSource App $($appJson.name) is published in Dev scope. Cannot upgrade."
                    $needsUpgrade = $false
                }
            }
            if ($needsUpgrade -or $needsInstall) {
                Install-BcAppFromAppSource -bcAuthContext $bcAuthContext -environment $environment -appId $appJson.id -acceptIsvEula -installOrUpdateNeededDependencies -allowInstallationOnProduction
                # Update installed apps list as dependencies may have changed / been installed
                $installedApps = Get-BcInstalledExtensions -bcAuthContext $bcAuthContext -environment $environment | Where-Object { $_.isInstalled }
            }
        }
    }
    finally {
        Write-Host "Unknown dependencies installed or upgraded"
    }
}

Export-ModuleMember -Function GetDeploymentSettings, GetFailOnAppVersionDowngrade, GetHeadRefFromPRId, GetAppsAndDependenciesFromArtifacts, CheckIfAppNeedsInstallOrUpgrade, CheckInstalledApps, Initialize-PTEPublishingApi, PublishPTEApps, UnpublishOldAppVersions, InstallOrUpgradeApps, InstallUnknownDependencies
