Param(
    [Parameter(HelpMessage = "The GitHub token running the action", Mandatory = $false)]
    [string] $token,
    [Parameter(HelpMessage = "ArtifactUrl to use for the build", Mandatory = $false)]
    [string] $artifact = "",
    [Parameter(HelpMessage = "Project folder", Mandatory = $false)]
    [string] $project = "",
    [Parameter(HelpMessage = "Specifies a mode to use for the build steps", Mandatory = $false)]
    [string] $buildMode = 'Default',
    [Parameter(HelpMessage = "A path to a JSON-formatted list of apps to install", Mandatory = $false)]
    [string] $installAppsJson = '',
    [Parameter(HelpMessage = "A path to a JSON-formatted list of test apps to install", Mandatory = $false)]
    [string] $installTestAppsJson = '',
    [Parameter(HelpMessage = "RunId of the baseline workflow run", Mandatory = $false)]
    [string] $baselineWorkflowRunId = '0',
    [Parameter(HelpMessage = "SHA of the baseline workflow run", Mandatory = $false)]
    [string] $baselineWorkflowSHA = '',
    [Parameter(HelpMessage = "Path to folder containing previous release apps for upgrade testing", Mandatory = $false)]
    [string] $previousAppsPath = ''
)

function New-RunPipelineContainerCredential {
    <#
    .SYNOPSIS
        Creates an administrator credential for a RunPipeline build container.
    .DESCRIPTION
        Returns a random administrator credential that RunPipeline passes to Run-AlPipeline.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'A container password must be generated as plain text to build a reusable credential')]
    param()
    $password = "Pass!$([GUID]::NewGuid().ToString())"
    return (New-Object pscredential 'admin', (ConvertTo-SecureString -String $password -AsPlainText -Force))
}

function Set-RunPipelineContainerCredential {
    <#
    .SYNOPSIS
        Adds a container credential to the Run-AlPipeline parameters.
    .DESCRIPTION
        Always adds the credential used to create the build container. When separate test execution
        is eligible, masks and exports the credential so the later RunTests action can reconnect.
    .PARAMETER runAlPipelineParams
        Parameters passed to Run-AlPipeline.
    .PARAMETER credential
        Administrator credential used to create the build container.
    .PARAMETER exportForRunTests
        Exports the credential to GITHUB_ENV for the separate RunTests action.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable] $runAlPipelineParams,
        [Parameter(Mandatory = $true)]
        [pscredential] $credential,
        [switch] $exportForRunTests
    )

    $runAlPipelineParams["credential"] = $credential

    if ($exportForRunTests) {
        $containerCredentialPassword = $credential.GetNetworkCredential().Password
        $containerCredentialJson = @{ "username" = $credential.UserName; "password" = $containerCredentialPassword } | ConvertTo-Json -Compress
        $containerCredentialBase64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($containerCredentialJson))
        Write-Host "::add-mask::$containerCredentialPassword"
        Write-Host "::add-mask::$containerCredentialBase64"
        Add-Content -Encoding UTF8 -Path $env:GITHUB_ENV -Value "containerCredential=$containerCredentialBase64"
    }
}

function Get-SeparateTestActionIneligibilityReasons {
    <#
    .SYNOPSIS
        Gets the reasons normal tests must remain in RunPipeline.
    .DESCRIPTION
        Returns deterministic reasons that prevent normal tests from being deferred to the separate
        RunTests action. The final Run-AlPipeline parameters are inspected so custom and generated
        ImportTestDataInBcContainer callbacks are handled consistently.
    .PARAMETER settings
        The analyzed AL-Go settings.
    .PARAMETER additionalCountries
        Additional countries configured for the build.
    .PARAMETER runAlPipelineParams
        The final Run-AlPipeline parameter hashtable.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable] $settings,
        [AllowNull()]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $additionalCountries,
        [Parameter(Mandatory = $true)]
        [hashtable] $runAlPipelineParams
    )

    $reasons = @()
    if ($settings.doNotRunTests) {
        $reasons += "doNotRunTests is enabled"
    }
    if ($settings.doNotBuildTests) {
        $reasons += "doNotBuildTests is enabled"
    }
    if ($settings.doNotPublishApps) {
        $reasons += "doNotPublishApps is enabled"
    }
    if (@($additionalCountries | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
        $reasons += "additionalCountries is configured"
    }
    if ($settings.testIsolation.enabled) {
        $reasons += "testIsolation is enabled"
    }
    if ($runAlPipelineParams.ContainsKey("ImportTestDataInBcContainer") -and
        $settings.doNotRunBcptTests -and $settings.doNotRunPageScriptingTests) {
        $reasons += "ImportTestDataInBcContainer requires RunPipeline when BCPT and page scripting tests are disabled"
    }
    return @($reasons)
}

$containerBaseFolder = $null
$containerBaseFolderCreated = $false
$projectPath = $null

try {
    . (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)
    Initialize-BuildResources
    $containerName = GetContainerName
    Import-Module (Join-Path $PSScriptRoot '..\TelemetryHelper.psm1' -Resolve)
    DownloadAndImportBcContainerHelper
    $defaultNewContainerParameters = $bcContainerHelperConfig.defaultNewContainerParameters | ConvertTo-HashTable -recurse
    $additionalParameters = @()
    if ($defaultNewContainerParameters.ContainsKey('additionalParameters')) {
        $additionalParameters = @($defaultNewContainerParameters.additionalParameters)
    }
    if ($additionalParameters -notcontains '--label creator=AL-Go') {
        $additionalParameters += '--label creator=AL-Go'
    }
    $defaultNewContainerParameters.additionalParameters = $additionalParameters
    $bcContainerHelperConfig.defaultNewContainerParameters = $defaultNewContainerParameters
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath "..\DetermineProjectsToBuild\DetermineProjectsToBuild.psm1" -Resolve) -DisableNameChecking

    if ($isWindows) {
        Assert-DockerIsRunning
        # Pull docker image in the background
        $genericImageName = Get-BestGenericImageName
        Start-Job -ScriptBlock {
            docker pull --quiet $using:genericImageName
        } | Out-Null
    }

    $ap = "$ENV:GITHUB_ACTION_PATH".Split('\')
    $branch = $ap[$ap.Count-2]
    $owner = $ap[$ap.Count-4]

    if ($owner -ne "microsoft") {
        $verstr = "dev"
    }
    else {
        $verstr = $branch
    }

    $runAlPipelineParams = @{
        "sourceRepositoryUrl" = "$ENV:GITHUB_SERVER_URL/$ENV:GITHUB_REPOSITORY"
        "sourceCommit" = $ENV:GITHUB_SHA
        "buildBy" = "AL-Go for GitHub,$verstr"
        "buildUrl" = "$ENV:GITHUB_SERVER_URL/$ENV:GITHUB_REPOSITORY/actions/runs/$ENV:GITHUB_RUN_ID"
    }
    if ($project  -eq ".") { $project = "" }
    $baseFolder = $ENV:GITHUB_WORKSPACE
    if ($bcContainerHelperConfig.useVolumes -and $bcContainerHelperConfig.hostHelperFolder -eq "HostHelperFolder") {
        $allVolumes = "{$(((docker volume ls --format "'{{.Name}}': '{{.Mountpoint}}'") -join ",").Replace('\','\\').Replace("'",'"'))}" | ConvertFrom-Json | ConvertTo-HashTable
        $containerBaseFolder = Join-Path $allVolumes.hostHelperFolder $containerName
        if (Test-Path $containerBaseFolder) {
            throw "Build staging folder '$containerBaseFolder' already exists. It will not be replaced."
        }
        Write-Host "Creating temp folder"
        New-Item -Path $containerBaseFolder -ItemType Directory | Out-Null
        $containerBaseFolderCreated = $true
        Copy-Item -Path $ENV:GITHUB_WORKSPACE -Destination $containerBaseFolder -Recurse -Force
        $baseFolder = Join-Path $containerBaseFolder (Get-Item -Path $ENV:GITHUB_WORKSPACE).BaseName
    }

    $projectPath = Join-Path $baseFolder $project
    $sharedFolder = ""
    if ($project) {
        $sharedFolder = $baseFolder
    }
    $workflowName = "$env:GITHUB_WORKFLOW".Trim()

    Write-Host "use settings and secrets"
    $settings = $env:Settings | ConvertFrom-Json | ConvertTo-HashTable
    # ENV:Secrets is not set when running Pull_Request trigger
    if ($env:Secrets) {
        $secrets = $env:Secrets | ConvertFrom-Json | ConvertTo-HashTable
    }
    else {
        $secrets = @{}
    }

    if ($settings.workspaceCompilation.enabled -and $settings.doNotPublishApps) {
        OutputColor -Message "Workspace compilation complete; doNotPublishApps is set. Exiting." -Color Yellow
        return
    }

    'licenseFileUrl','codeSignCertificateUrl','codeSignCertificatePassword','keyVaultCertificateUrl','keyVaultCertificatePassword','keyVaultClientId','gitHubPackagesContext','applicationInsightsConnectionString' | ForEach-Object {
        # Secrets might not be read during Pull Request runs
        if ($secrets.Keys -contains $_) {
            $value = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($secrets."$_"))
        }
        else {
            $value = ""
        }

        Set-Variable -Name $_ -Value $value
    }

    $analyzeRepoParams = @{}

    if ($artifact) {
        # Avoid checking the artifact setting in AnalyzeRepo if we have an artifactUrl
        $settings.artifact = $artifact
        $gitHubHostedRunner = $settings.gitHubRunner -like "windows-*" -or $settings.gitHubRunner -like "ubuntu-*"
        if ($gitHubHostedRunner -and $settings.useCompilerFolder) {
            # If we are running GitHub hosted agents and UseCompilerFolder is set (and we have an artifactUrl), we need to set the artifactCachePath
            $runAlPipelineParams += @{
                "artifactCachePath" = Join-Path $ENV:RUNNER_TEMP ".artifactcache"
            }
            $analyzeRepoParams += @{
                "doNotCheckArtifactSetting" = $true
            }
        }
    }

    $settings = AnalyzeRepo -settings $settings -baseFolder $baseFolder -project $project @analyzeRepoParams
    $settings = CheckAppDependencyProbingPaths -settings $settings -token $token -baseFolder $baseFolder -project $project

    $isTestProject = $settings.projectsToTest -and $settings.projectsToTest.Count -gt 0
    if ((-not $settings.appFolders) -and (-not $settings.testFolders) -and (-not $settings.bcptTestFolders)) {
        if (-not $isTestProject) {
            Write-Host "Repository is empty, exiting"
            exit
        }
        Write-Host "Test project: no local app/test folders, will install and test apps from upstream projects"
    }

    $buildArtifactFolder = Join-Path $projectPath ".buildartifacts"
    if (-not (Test-Path $buildArtifactFolder)) {
        New-Item $buildArtifactFolder -ItemType Directory | Out-Null
    } elseif(-not ($settings.workspaceCompilation.enabled)) {
        OutputDebug -message "Build artifacts folder $buildArtifactFolder already exists. Previous build artifacts might interfere with the current build."
    }

    # When using workspace compilation, apps are already compiled in .buildartifacts.
    # Pass appFolders/testFolders to Run-AlPipeline so its prebuilt detection picks them up
    # and publishes them through the proper upgrade testing path.
    $appFolders = $settings.appFolders
    $testFolders = $settings.testFolders
    $bcptTestFolders = $settings.bcptTestFolders

    if ((-not $settings.workspaceCompilation.enabled) -and $baselineWorkflowSHA -and $baselineWorkflowRunId -ne '0' -and $settings.incrementalBuilds.mode -eq 'modifiedApps') {
        # Incremental builds are enabled and we are only building modified apps
        try {
            $modifiedFiles = @(Get-ModifiedFiles -baselineSHA $baselineWorkflowSHA)
            OutputMessageAndArray -message "Modified files" -arrayOfStrings $modifiedFiles
            $buildAll = Get-BuildAllApps -baseFolder $baseFolder -project $project -modifiedFiles $modifiedFiles
        }
        catch {
            OutputNotice -message "Failed to calculate modified files since $baselineWorkflowSHA, building all apps"
            $buildAll = $true
        }
        if (!$buildAll) {
            Write-Host "Get unmodified apps from baseline workflow run"
            # Downloaded apps are placed in the build artifacts folder, which is detected by Run-AlPipeline, meaning only non-downloaded apps are built
            Get-UnmodifiedAppsFromBaselineWorkflowRun `
                -token $token `
                -settings $settings `
                -baseFolder $baseFolder `
                -project $project `
                -baselineWorkflowRunId $baselineWorkflowRunId `
                -modifiedFiles $modifiedFiles `
                -buildArtifactFolder $buildArtifactFolder `
                -buildMode $buildMode `
                -projectPath $projectPath
        }
    }

    if ($bcContainerHelperConfig.ContainsKey('TrustedNuGetFeeds')) {
        Write-Host "Reading TrustedNuGetFeeds"
        foreach($trustedNuGetFeed in $bcContainerHelperConfig.TrustedNuGetFeeds) {
            if ($trustedNuGetFeed.PSObject.Properties.Name -eq 'Token') {
                if ($trustedNuGetFeed.Token -ne '') {
                    OutputWarning -message "Auth token for NuGet feed is defined in settings. This is not recommended. Use a secret instead and specify the secret name in the AuthTokenSecret property"
                }
            }
            else {
                $tokenValue = ''
                if ($trustedNuGetFeed.url -like 'https://nuget.pkg.github.com/*') {
                    # GitHub Packages might be public, but they still require a token with read:packages permissions (not necessarily to the specific feed)
                    # instead of using a blank token, we use the GitHub token (which has read packages permissions) provided to the action
                    $tokenValue = $token
                }
                $trustedNuGetFeed | Add-Member -MemberType NoteProperty -Name 'Token' -Value $tokenValue
            }
            if ($trustedNuGetFeed.PSObject.Properties.Name -eq 'AuthTokenSecret' -and $trustedNuGetFeed.AuthTokenSecret) {
                $authTokenSecret = $trustedNuGetFeed.AuthTokenSecret
                if ($secrets.Keys -notcontains $authTokenSecret) {
                    OutputWarning -message "Secret $authTokenSecret needed for trusted NuGetFeeds cannot be found"
                }
                else {
                    $authToken = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($secrets."$authTokenSecret"))
                    $trustedNuGetFeed.Token = GetAccessToken -token $authToken -repositories @() -permissions @{"packages"="read";"metadata"="read"}
                }
            }
        }
    }
    else {
        $bcContainerHelperConfig.TrustedNuGetFeeds = @()
    }
    if ($settings.trustMicrosoftNuGetFeeds) {
        $bcContainerHelperConfig.TrustedNuGetFeeds += @([PSCustomObject]@{
            "url" = "https://dynamicssmb2.pkgs.visualstudio.com/DynamicsBCPublicFeeds/_packaging/AppSourceSymbols/nuget/v3/index.json"
            "token" = ''
        })
    }

    $install = @{
        "Apps" = @()
        "TestApps" = @()
    }

    if ($installAppsJson -and (Test-Path $installAppsJson)) {
        try {
            $install.Apps = Get-Content -Path $installAppsJson -Raw | ConvertFrom-Json
        }
        catch {
            throw "Failed to parse JSON file at path '$installAppsJson'. Error: $($_.Exception.Message)"
        }
    }

    if ($installTestAppsJson -and (Test-Path $installTestAppsJson)) {
        try {
            $install.TestApps = Get-Content -Path $installTestAppsJson -Raw | ConvertFrom-Json
        }
        catch {
            throw "Failed to parse JSON file at path '$installTestAppsJson'. Error: $($_.Exception.Message)"
        }
    }

    if ($settings.runTestsInAllInstalledTestApps) {
        # Trim parentheses from test apps. Run-ALPipeline will skip running tests in test apps wrapped in ()
        $install.TestApps = $install.TestApps | ForEach-Object { $_.TrimStart("(").TrimEnd(")") }
    }

    # Analyze app.json version dependencies before launching pipeline

    # Analyze InstallApps and InstallTestApps before launching pipeline


    # Check if codeSignCertificateUrl+Password is used (and defined)
    if (!$settings.doNotSignApps -and $codeSignCertificateUrl -and $codeSignCertificatePassword -and !$settings.keyVaultCodesignCertificateName) {
        OutputWarning -message "Using the legacy CodeSignCertificateUrl and CodeSignCertificatePassword parameters. Consider using the new Azure Keyvault signing instead. Go to https://aka.ms/ALGoSettings#keyVaultCodesignCertificateName to find out more"
        $runAlPipelineParams += @{
            "CodeSignCertPfxFile" = $codeSignCertificateUrl
            "CodeSignCertPfxPassword" = ConvertTo-SecureString -string $codeSignCertificatePassword
        }
    }
    if ($applicationInsightsConnectionString) {
        $runAlPipelineParams += @{
            "applicationInsightsConnectionString" = $applicationInsightsConnectionString
        }
    }

    if ($keyVaultCertificateUrl -and $keyVaultCertificatePassword -and $keyVaultClientId) {
        Trace-Information -Message "Enabling key vault access for apps"

        $runAlPipelineParams += @{
            "KeyVaultCertPfxFile" = $keyVaultCertificateUrl
            "keyVaultCertPfxPassword" = ConvertTo-SecureString -string $keyVaultCertificatePassword
            "keyVaultClientId" = $keyVaultClientId
        }
    }

    $previousApps = @()
    if (!$settings.skipUpgrade) {
        if ($previousAppsPath -and (Test-Path $previousAppsPath)) {
            # Use previously downloaded release apps
            $previousApps = @(Get-ChildItem -Path $previousAppsPath -Recurse -Filter "*.app" | ForEach-Object { $_.FullName })
            if ($previousApps.Count -gt 0) {
                Write-Host "Using $($previousApps.Count) previous release app(s) from $previousAppsPath"
            } else {
                OutputWarning -message "No .app files found in '$previousAppsPath' for upgrade testing. This also disables the AppSourceCop breaking change check."
            }
        } else {
            OutputWarning -message "Could not locate previous release apps for upgrade testing. This also disables the AppSourceCop breaking change check."
        }
    }

    $additionalCountries = $settings.additionalCountries

    $imageName = ""
    if (-not $gitHubHostedRunner) {
        $imageName = $settings.cacheImageName
        if ($imageName) {
            OutputGroupStart -Message "Flush ContainerHelper Cache"
            # Retain shared caches and stopped AL-Go container maintenance, but never sweep compiler folders.
            Flush-ContainerHelperCache -cache 'calSourceCache,filesCache,bcartifacts,alSourceCache,applicationCache,bakFolderCache,bcnuget,images,exitedcontainers,algocontainersonly' -keepdays $settings.cacheKeepDays
            OutputGroupEnd
        }
    }
    $authContext = $null
    $environmentName = ""
    $CreateRuntimePackages = $false

    $versionNumber = Get-VersionNumber -Settings $settings

    $allTestResults = "testresults*.xml"
    $testResultsFile = Join-Path $projectPath "TestResults.xml"
    $testResultsFiles = Join-Path $projectPath $allTestResults
    if (Test-Path $testResultsFiles) {
        Remove-Item $testResultsFiles -Force
    }

    $buildOutputFile = Join-Path $projectPath "BuildOutput.txt"
    $containerEventLogFile = Join-Path $projectPath "ContainerEventLog.evtx"

    # In workspace compilation mode BuildOutput.txt is produced by the CompileApps action and holds the
    # compiler warnings. Pass '' so Run-AlPipeline doesn't delete it at startup (it purges buildOutputFile
    # even though it won't recompile the prebuilt apps), preserving it for the build output artifact.
    $runAlPipelineBuildOutputFile = if ($settings.workspaceCompilation.enabled) { '' } else { $buildOutputFile }

    Set-Location $projectPath
    $scriptOverrides = Get-ScriptOverrides -ALGoFolderName $ALGoFolderName -OverrideScriptNames $runAlPipelineOverrides
    $scriptOverrides.Keys | ForEach-Object { Trace-Information -Message "Using override for $_" }
    $runAlPipelineParams += $scriptOverrides

    if ($runAlPipelineParams.Keys -notcontains 'RemoveBcContainer') {
        $runAlPipelineParams += @{
            "RemoveBcContainer" = {
                Param([Hashtable]$parameters)
                Remove-BcContainerSession -containerName $parameters.ContainerName -killPsSessionProcess
                Remove-BcContainer @parameters
            }
        }
    }

    if ($runAlPipelineParams.Keys -notcontains 'ImportTestDataInBcContainer') {
        if (($settings.configPackages) -or ($settings.Keys | Where-Object { $_ -like 'configPackages.*' })) {
            Write-Host "Adding Import Test Data override"
            Write-Host "Configured config packages:"
            $settings.Keys | Where-Object { $_ -like 'configPackages*' } | ForEach-Object {
                Write-Host "- $($_):"
                $settings."$_" | ForEach-Object {
                    Write-Host "  - $_"
                }
            }
            $runAlPipelineParams += @{
                "ImportTestDataInBcContainer" = {
                    Param([Hashtable]$parameters)
                    $country = Get-BcContainerCountry -containerOrImageName $parameters.containerName
                    $prop = "configPackages.$country"
                    if ($settings.Keys -notcontains $prop) {
                        $prop = "configPackages"
                    }
                    if ($settings."$prop") {
                        Write-Host "Importing config packages from $prop"
                        $settings."$prop" | ForEach-Object {
                            $configPackage = $_.Split(',')[0].Replace('{COUNTRY}',$country)
                            $packageId = $_.Split(',')[1]
                            UploadImportAndApply-ConfigPackageInBcContainer `
                                -containerName $parameters.containerName `
                                -companyName $settings.companyName `
                                -Credential $parameters.credential `
                                -Tenant $parameters.tenant `
                                -ConfigPackage $configPackage `
                                -PackageId $packageId
                        }
                    }
               }
            }
        }
    }

    if ((($bcContainerHelperConfig.ContainsKey('TrustedNuGetFeeds') -and ($bcContainerHelperConfig.TrustedNuGetFeeds.Count -gt 0)) -or ($gitHubPackagesContext)) -and ($runAlPipelineParams.Keys -notcontains 'InstallMissingDependencies')) {
        if ($githubPackagesContext) {
            $gitHubPackagesCredential = $gitHubPackagesContext | ConvertFrom-Json
        }
        else {
            $gitHubPackagesCredential = [PSCustomObject]@{ "serverUrl" = ''; "token" = '' }
        }
        $runAlPipelineParams += @{
            "InstallMissingDependencies" = {
                Param([Hashtable]$parameters)
                foreach($missingDependency in $parameters.missingDependencies) {
                    $appid = $missingDependency.Split(':')[0]
                    $appName = $missingDependency.Split(':')[1]
                    $version = $appName.SubString($appName.LastIndexOf('_')+1)
                    $version = [System.Version]$version.SubString(0,$version.Length-4)

                    # If dependency app is already installed, skip it
                    # If dependency app is already published, synchronize and install it
                    if ($parameters.ContainsKey('containerName')) {
                        $appInfo = Get-BcContainerAppInfo -containerName $parameters.containerName -tenantSpecificProperties | Where-Object { $_.AppId -eq $appid }
                        if ($appInfo) {
                            # App already exists
                            if (-not $appInfo.isInstalled) {
                                Sync-BcContainerApp -containerName $parameters.containerName -tenant $parameters.tenant -appPublisher $appInfo.Publisher -appName $appInfo.Name -appVersion "$($appInfo.version)"
                                Install-BcContainerApp -containerName $parameters.containerName -tenant $parameters.tenant -appPublisher $appInfo.Publisher -appName $appInfo.Name -appVersion "$($appInfo.version)"
                            }
                            continue
                        }
                    }

                    $publishParams = @{
                        "nuGetServerUrl" = $gitHubPackagesCredential.serverUrl
                        "nuGetToken" = GetAccessToken -token $gitHubPackagesCredential.token -permissions @{"packages"="read";"contents"="read";"metadata"="read"} -repositories @()
                        "packageName" = $appId
                        "version" = $version
                        "select" = $settings.nuGetFeedSelectMode -ireplace '-allowPrerelease$', ''
                        "allowPrerelease" = $settings.nuGetFeedSelectMode -imatch '-allowPrerelease$'
                    }
                    if ($parameters.ContainsKey('CopyInstalledAppsToFolder')) {
                        $publishParams += @{
                            "CopyInstalledAppsToFolder" = $parameters.CopyInstalledAppsToFolder
                        }
                    }
                    if ($parameters.ContainsKey('containerName')) {
                        try {
                            Publish-BcNuGetPackageToContainer -containerName $parameters.containerName -tenant $parameters.tenant -skipVerification -appSymbolsFolder $parameters.appSymbolsFolder @publishParams
                        } catch {
                            OutputWarning -message "Failed to publish app $appid version $version to container $($parameters.containerName). Error was: $($_.Exception.Message)."
                        }
                    }
                    else {
                        if ($parameters.ContainsKey('installedApps') -and $parameters.ContainsKey('installedCountry')) {
                            foreach($installedApp in $parameters.installedApps) {
                                if ($installedApp.Id -eq $platformAppId) {
                                    $publishParams += @{
                                        "installedApps" = $parameters.installedApps
                                        "installedPlatform" = ([System.Version]$installedApp.Version)
                                        "installedCountry" = $parameters.installedCountry
                                    }
                                    break
                                }
                            }
                        }
                        Download-BcNuGetPackageToFolder -folder $parameters.appSymbolsFolder @publishParams | Out-Null
                    }
                }
            }
        }
    }

    "enableTaskScheduler",
    "assignPremiumPlan",
    "doNotBuildTests",
    "doNotRunTests",
    "doNotRunBcptTests",
    "doNotRunPageScriptingTests",
    "doNotPerformUpgrade",
    "doNotPublishApps",
    "installTestRunner",
    "installTestFramework",
    "installTestLibraries",
    "installPerformanceToolkit",
    "enableCodeCop",
    "enableAppSourceCop",
    "enablePerTenantExtensionCop",
    "enableUICop",
    "enableCodeAnalyzersOnTestApps",
    "useCompilerFolder",
    "reportSuppressedDiagnostics" | ForEach-Object {
        if ($settings."$_") { $runAlPipelineParams += @{ "$_" = $true } }
    }

    if ($buildMode -eq 'Translated') {
        Write-Host "Adding translationfile feature"
        $settings.features += "translationfile"
    }

    if ($settings.preprocessorSymbols.Count -gt 0) {
        Write-Host "Adding Preprocessor symbols : $($settings.preprocessorSymbols -join ',')"
    }
    $runAlPipelineParams["preprocessorsymbols"] = $settings.preprocessorSymbols
    $runAlPipelineParams["features"] = $settings.features

    if ($settings.testIsolation.enabled -and -not $settings.doNotRunTests) {
        Import-Module (Join-Path $PSScriptRoot '../.Modules/TestIsolation.psm1' -Resolve)
        Write-Host "Test isolation enabled - $($settings.testIsolation.partitions.Count) explicit partition(s) + default runner ($($settings.testIsolation.defaultRunnerCodeunitId))"

        $testIsolationParams = @{ Settings = $settings.testIsolation }
        if ($runAlPipelineParams.Keys -contains 'RunTestsInBcContainer') {
            Write-Host "Existing RunTestsInBcContainer override detected - test isolation partitioning will wrap it"
            $testIsolationParams.InnerScriptBlock = $runAlPipelineParams.RunTestsInBcContainer
        }

        $testIsolationTelemetry = [System.Collections.Generic.Dictionary[[System.String], [System.String]]]::new()
        Add-TelemetryProperty -Hashtable $testIsolationTelemetry -Key 'PartitionCount' -Value "$($settings.testIsolation.partitions.Count)"
        Add-TelemetryProperty -Hashtable $testIsolationTelemetry -Key 'DefaultRunnerCodeunitId' -Value "$($settings.testIsolation.defaultRunnerCodeunitId)"
        Add-TelemetryProperty -Hashtable $testIsolationTelemetry -Key 'WrapsCustomOverride' -Value "$($testIsolationParams.ContainsKey('InnerScriptBlock'))"
        Trace-Information -Message "Test Isolation enabled" -AdditionalData $testIsolationTelemetry

        $runAlPipelineParams["RunTestsInBcContainer"] = New-PartitionedTestRunnerScriptBlock @testIsolationParams
    }

    # The separate action needs one local container and must preserve Run-AlPipeline stages that cannot
    # yet be reproduced after the build.
    $separateTestActionIneligibilityReasons = @(Get-SeparateTestActionIneligibilityReasons `
        -settings $settings `
        -additionalCountries @($additionalCountries) `
        -runAlPipelineParams $runAlPipelineParams)
    $runTestsInSeparateAction = $settings.useSeparateTestAction.enabled -and $separateTestActionIneligibilityReasons.Count -eq 0
    Add-Content -Encoding UTF8 -Path $env:GITHUB_ENV -Value "runTestsInSeparateAction=$runTestsInSeparateAction"

    $containerCredential = New-RunPipelineContainerCredential
    Set-RunPipelineContainerCredential -runAlPipelineParams $runAlPipelineParams -credential $containerCredential -exportForRunTests:$runTestsInSeparateAction

    if ($runTestsInSeparateAction) {
        Write-Host "useSeparateTestAction is enabled: skipping normal test execution in RunPipeline and keeping the container alive for the RunTests action"
        $runAlPipelineParams["doNotRunTests"] = $true
    }
    elseif ($settings.useSeparateTestAction.enabled) {
        Write-Host "::Notice::useSeparateTestAction is enabled, but the separate RunTests action will be skipped: $($separateTestActionIneligibilityReasons -join '; ')."
    }

    Write-Host "Invoke Run-AlPipeline with buildmode $buildMode"
    Run-AlPipeline @runAlPipelineParams `
        -accept_insiderEula `
        -pipelinename $workflowName `
        -containerName $containerName `
        -imageName $imageName `
        -bcAuthContext $authContext `
        -environment $environmentName `
        -artifact $settings.artifact.replace('{INSIDERSASTOKEN}','') `
        -vsixFile $settings.vsixFile `
        -companyName $settings.companyName `
        -memoryLimit $settings.memoryLimit `
        -baseFolder $projectPath `
        -sharedFolder $sharedFolder `
        -licenseFile $licenseFileUrl `
        -installApps ([string[]] $install.apps) `
        -installTestApps ([string[]] $install.testApps) `
        -installOnlyReferencedApps:$settings.installOnlyReferencedApps `
        -generateDependencyArtifact `
        -updateDependencies:$settings.updateDependencies `
        -previousApps $previousApps `
        -appFolders $appFolders `
        -testFolders $testFolders `
        -bcptTestFolders $bcptTestFolders `
        -pageScriptingTests $settings.pageScriptingTests `
        -restoreDatabases $settings.restoreDatabases `
        -buildOutputFile $runAlPipelineBuildOutputFile `
        -containerEventLogFile $containerEventLogFile `
        -testResultsFile $testResultsFile `
        -testResultsFormat 'JUnit' `
        -customCodeCops $settings.customCodeCops `
        -gitHubActions `
        -failOn $settings.failOn `
        -treatTestFailuresAsWarnings:$settings.treatTestFailuresAsWarnings `
        -rulesetFile $settings.rulesetFile `
        -generateErrorLog:$settings.trackALAlertsInGitHub `
        -enableExternalRulesets:$settings.enableExternalRulesets `
        -appSourceCopMandatoryAffixes $settings.appSourceCopMandatoryAffixes `
        -additionalCountries $additionalCountries `
        -obsoleteTagMinAllowedMajorMinor $settings.obsoleteTagMinAllowedMajorMinor `
        -buildArtifactFolder $buildArtifactFolder `
        -pageScriptingTestResultsFile (Join-Path $buildArtifactFolder 'PageScriptingTestResults.xml') `
        -pageScriptingTestResultsFolder (Join-Path $buildArtifactFolder 'PageScriptingTestResultDetails') `
        -CreateRuntimePackages:$CreateRuntimePackages `
        -appVersion ($versionNumber.MajorMinorVersion) -appBuild ($versionNumber.BuildNumber) -appRevision ($versionNumber.RevisionNumber) `
        -keepContainer:$runTestsInSeparateAction `
        -uninstallRemovedApps

    if ($containerBaseFolder) {
        Write-Host "Copy artifacts and build output back from build container"
        $destFolder = Join-Path $ENV:GITHUB_WORKSPACE $project
        Copy-Item -Path (Join-Path $projectPath ".buildartifacts") -Destination $destFolder -Recurse -Force
        Copy-Item -Path (Join-Path $projectPath ".output") -Destination $destFolder -Recurse -Force
        Copy-Item -Path (Join-Path $projectPath "testResults*.xml") -Destination $destFolder
        Copy-Item -Path (Join-Path $projectPath "bcptTestResults*.json") -Destination $destFolder
        Copy-Item -Path $buildOutputFile -Destination $destFolder -Force -ErrorAction SilentlyContinue
        Copy-Item -Path $containerEventLogFile -Destination $destFolder -Force -ErrorAction SilentlyContinue
    }

    # check for new warnings
    # When workspace compilation is enabled, the apps are compiled by the CompileApps action,
    # which is where the compiler warnings are produced and where the new-warning check runs.
    if (-not $settings.workspaceCompilation.enabled) {
        Import-Module (Join-Path $PSScriptRoot "..\.Modules\CheckForWarningsUtils.psm1" -Resolve) -DisableNameChecking

        Test-ForNewWarnings -token $token `
            -project $project `
            -settings $settings `
            -buildMode $buildMode `
            -baselineWorkflowRunId $baselineWorkflowRunId `
            -prBuildOutputFile $buildOutputFile
    }
}
catch {
    throw
}
finally {
    try {
        if (Test-BcContainer -containerName $containerName) {
            Write-Host "Get Event Log from container"
            $eventlogFile = Get-BcContainerEventLog -containerName $containerName -doNotOpen
            Copy-Item -Path $eventLogFile -Destination $containerEventLogFile
            if ($project) {
                # Copy event log to project folder if multiproject
                $destFolder = Join-Path $ENV:GITHUB_WORKSPACE $project
                Copy-Item -Path $containerEventLogFile -Destination $destFolder
            }
        }
    }
    catch {
        Write-Host "Error getting event log from container: $($_.Exception.Message)"
    }
    try {
        if ($containerBaseFolderCreated -and $containerBaseFolder -and (Test-Path -LiteralPath $containerBaseFolder)) {
            Write-Host "Removing temp folder"
            Set-Location $env:GITHUB_WORKSPACE
            Remove-Item -LiteralPath $containerBaseFolder -Recurse -Force
            Write-Host "Done"
        }
    }
    catch {
        OutputWarning -message "Build staging folder cleanup failed: $($_.Exception.Message)"
    }
}
