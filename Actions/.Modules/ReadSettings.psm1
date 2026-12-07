Import-Module (Join-Path -Path $PSScriptRoot "DebugLogHelper.psm1")
$githubHelperPath = Join-Path $PSScriptRoot "../Github-Helper.psm1"
if (-not (Test-Path -LiteralPath $githubHelperPath -PathType Leaf)) {
    $githubHelperPath = Join-Path $PSScriptRoot "Github-Helper.psm1"
}
Import-Module $githubHelperPath -ErrorAction Stop

$script:CustomPropertiesCache = @{}

$ALGoFolderName = '.AL-Go'
$ALGoSettingsFileName = 'settings.json'
$ALGoSettingsFile = Join-Path '.AL-Go' $ALGoSettingsFileName

$RepoSettingsFileName = 'AL-Go-Settings.json'
$RepoSettingsFile = Join-Path '.github' $RepoSettingsFileName

$CustomTemplateRepoSettingsFileName = 'AL-Go-TemplateRepoSettings.doNotEdit.json'
$CustomTemplateRepoSettingsFile = Join-Path '.github' $CustomTemplateRepoSettingsFileName

$CustomTemplateProjectSettingsFileName = 'AL-Go-TemplateProjectSettings.doNotEdit.json'
$CustomTemplateProjectSettingsFile = Join-Path '.github' $CustomTemplateProjectSettingsFileName

function GetRepositoryCustomProperties {
    Param(
        [string] $apiUrl,
        [string] $repository,
        [string] $token
    )

    if ($repository -notmatch '^[^/]+/[^/]+$') {
        throw "Cannot read custom properties because repository '$repository' is not in owner/repository format."
    }
    if ([string]::IsNullOrWhiteSpace($apiUrl)) {
        throw "Cannot read custom properties for '$repository' because the GitHub API URL is not available."
    }
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw "Cannot read custom properties for '$repository' because an authentication token is required."
    }

    $apiUrl = $apiUrl.TrimEnd('/')
    $cacheKey = "$($apiUrl.ToLowerInvariant())/$($repository.ToLowerInvariant())"
    if ($script:CustomPropertiesCache.ContainsKey($cacheKey)) {
        return $script:CustomPropertiesCache[$cacheKey]
    }

    $repositoryParts = $repository.Split('/')
    $owner = [System.Uri]::EscapeDataString($repositoryParts[0])
    $repo = [System.Uri]::EscapeDataString($repositoryParts[1])
    $uri = "$apiUrl/repos/$owner/$repo/properties/values"
    try {
        $headers = GetHeaders -token $token -api_url $apiUrl -repository $repository -permissions @{ "metadata" = "read" }
        $response = InvokeWebRequest -headers $headers -method GET -uri $uri -NoAnonymousFallback
        if ($response.Content -notmatch '^\s*\[') {
            throw "GitHub returned an invalid custom property response for '$repository'; expected a JSON array."
        }
        $decodedResponse = ConvertFrom-Json -InputObject $response.Content -ErrorAction Stop
        if ($decodedResponse -is [System.Array]) {
            $responseValues = $decodedResponse
        }
        elseif ($null -ne $decodedResponse) {
            $responseValues = @($decodedResponse)
        }
        else {
            $responseValues = @()
        }
        $properties = @{}
        foreach ($property in $responseValues) {
            if (-not $property -or $property.PSObject.Properties.Name -notcontains 'property_name' -or
                $property.PSObject.Properties.Name -notcontains 'value' -or [string]::IsNullOrWhiteSpace($property.property_name)) {
                throw "GitHub returned an invalid custom property value for '$repository'."
            }
            $properties[$property.property_name] = $property.value
        }
        $script:CustomPropertiesCache[$cacheKey] = $properties
        return $properties
    }
    catch {
        throw "Failed to read GitHub custom properties for '$repository' from '$apiUrl'. $($_.Exception.Message)"
    }
}

function ConvertToCustomPropertiesMap {
    Param(
        [object] $properties
    )

    if ($null -eq $properties) {
        throw "The customProperties context cannot be null; supply a property map, including an empty map when no properties are set."
    }

    $result = @{}
    if ($properties -is [System.Collections.IDictionary]) {
        foreach ($key in $properties.Keys) {
            $result[$key] = $properties[$key]
        }
    }
    elseif ($properties -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $properties.PSObject.Properties) {
            $result[$property.Name] = $property.Value
        }
    }
    else {
        throw "The customProperties context must be a property map."
    }
    return $result
}

function TestCustomPropertyConditions {
    Param(
        [object] $conditions,
        [hashtable] $properties,
        [switch] $ValidateOnly
    )

    if ($null -eq $conditions -or
        ($conditions -isnot [System.Collections.IDictionary] -and $conditions -isnot [System.Management.Automation.PSCustomObject])) {
        throw "The customProperties condition must be an object mapping property names to arrays of allowed values."
    }

    if ($conditions -is [System.Collections.IDictionary]) {
        $entries = @($conditions.GetEnumerator())
    }
    else {
        $entries = @($conditions.PSObject.Properties)
    }
    if ($entries.Count -eq 0) {
        throw "The customProperties condition must contain at least one property."
    }

    foreach ($entry in $entries) {
        if ($entry -is [System.Collections.DictionaryEntry]) {
            $propertyName = "$($entry.Key)"
            $allowedValues = $entry.Value
        }
        else {
            $propertyName = "$($entry.Name)"
            $allowedValues = $entry.Value
        }
        if ([string]::IsNullOrWhiteSpace($propertyName) -or $allowedValues -isnot [System.Array] -or $allowedValues.Count -eq 0) {
            throw "The customProperties condition for '$propertyName' must be a non-empty array of allowed values."
        }
        foreach ($allowedValue in $allowedValues) {
            if ($allowedValue -isnot [string] -or [string]::IsNullOrEmpty($allowedValue)) {
                throw "The customProperties condition for '$propertyName' must contain only non-empty string values."
            }
        }
    }

    if ($ValidateOnly) {
        return $true
    }

    foreach ($entry in $entries) {
        if ($entry -is [System.Collections.DictionaryEntry]) {
            $propertyName = "$($entry.Key)"
            $allowedValues = $entry.Value
        }
        else {
            $propertyName = "$($entry.Name)"
            $allowedValues = $entry.Value
        }
        if (-not $properties.ContainsKey($propertyName) -or $null -eq $properties[$propertyName]) {
            return $false
        }

        $actualValues = @($properties[$propertyName])
        if ($actualValues.Count -eq 0) {
            return $false
        }
        $propertyMatched = $false
        foreach ($actualValue in $actualValues) {
            if ($null -eq $actualValue) {
                continue
            }
            foreach ($allowedValue in $allowedValues) {
                if ("$actualValue" -like $allowedValue) {
                    $propertyMatched = $true
                    break
                }
            }
            if ($propertyMatched) {
                break
            }
        }
        if (-not $propertyMatched) {
            return $false
        }
    }
    return $true
}

function MergeCustomObjectIntoOrderedDictionary {
    Param(
        [System.Collections.Specialized.OrderedDictionary] $dst,
        [PSCustomObject] $src,
        [string] $context = 'settings',
        [hashtable] $metadata = @{}
    )

    OutputDebug "Applying $context"

    # Ensure that the metadata object has a 'properties' section
    if (-not $metadata.ContainsKey('properties')) {
        $metadata.properties = @{}
    }

    # Extract the list of protected settings from the metadata
    $protectedSettings = @($metadata.properties.GetEnumerator() |
        Where-Object { $_.Value.ContainsKey("protected") -and $_.Value.protected } |
        Select-Object -ExpandProperty Key)

    # Extract the list of protected settings from the source object
    $srcProtectedSettings = @()
    if ($src.PSObject.Properties.Name -contains 'protectedSettings') {
        $srcProtectedSettings = @($src.protectedSettings | Where-Object {
            if ($_ -in @('overwriteSettings', 'protectedSettings', 'ConditionalSettings')) {
                OutputDebug "Skipping protection of meta setting $_"
                return $false
            }
            return $true
        })
    }

    # If the src object contains property 'overwriteSettings' (list of settings), remove these settings from the dst object, so that they can be re-added with the new value later on
    if ($src.PSObject.Properties.Name -contains "overwriteSettings") {
        $src.overwriteSettings | ForEach-Object {
            $prop = $_

            if ($_ -in @('overwriteSettings', 'protectedSettings', 'ConditionalSettings')) {
                OutputDebug "Skipping overwrite of meta setting $prop"
                return
            }

            if ($protectedSettings -contains $prop -and $srcProtectedSettings -notcontains $prop) {
                OutputDebug "Skipping overwrite of protected setting $prop"
                return
            }

            if ($dst.Contains($prop) -and $src.PSObject.Properties.Name -contains $prop) {
                # Remove the property from the destination object only if it also exists in the source object. The property will be re-added with the new value later on.
                OutputDebug "Overwriting setting $prop"
                $dst.Remove($prop)
                $metadata.properties.Remove($prop)
            }
        }
    }

    # Loop through all properties in the source object
    # If the property does not exist in the destination object, add it with the right type, but no value
    # Types supported: PSCustomObject, Object[] and simple types
    $src.PSObject.Properties.GetEnumerator() | ForEach-Object {
        $prop = $_.Name

        if ($prop -in @('overwriteSettings', 'protectedSettings')) {
            OutputDebug "Skipping initialization of meta setting $prop"
            return
        }

        if ($protectedSettings -contains $prop -and $srcProtectedSettings -notcontains $prop) {
            OutputDebug "Skipping initialization of protected setting $prop"

            # Initialize the sourcesSkipped array for the property metadata if it does not already exist
            if (-not $metadata.properties[$prop].ContainsKey('sourcesSkipped')) {
                $metadata.properties[$prop].sourcesSkipped = @()
            }
            # Add the current source and reason to the sourcesSkipped array for the property metadata
            $protectedBy = if ($metadata.properties[$prop].ContainsKey('sources') -and $metadata.properties[$prop].sources.Count -gt 0) { $metadata.properties[$prop].sources[-1] } else { 'unknown' }
            $metadata.properties[$prop].sourcesSkipped += @{ source = $context; reason = "protected by $protectedBy" }
            return
        }

        $srcProp = $src."$prop"
        $srcPropType = $srcProp.GetType().Name
        if (-not $dst.Contains($prop)) {
            if ($srcPropType -eq "PSCustomObject") {
                $dst.Add("$prop", [ordered]@{})
            }
            elseif ($srcPropType -eq "Object[]") {
                $dst.Add("$prop", @())
            }
            else {
                $dst.Add("$prop", $srcProp)
            }
        }

        # Initialize metadata for the property if it does not already exist
        if (-not $metadata.properties.Contains($prop)) {
            $metadata.properties[$prop] = @{}
        }

        # Initialize the sources array for the property metadata if it does not already exist
        if (-not $metadata.properties[$prop].ContainsKey("sources")) {
            $metadata.properties[$prop].sources = @()
        }

        # Update the sources array for the property metadata based on the type of the source property
        if ($srcPropType -eq 'PSCustomObject' -or $srcProp -is [Object[]]) {
            $metadata.properties[$prop].sources += $context
        }
        else {
            $metadata.properties[$prop].sources = @($context)
        }

        # Mark the property as protected in the metadata if it is part of the source protected settings
        if ($srcProtectedSettings -contains $prop) {
            $metadata.properties[$prop].protected = $true
        }
    }

    # Loop through all properties in the destination object
    # If the property does not exist in the source object, do nothing
    # If the property exists in the source object, but is of a different type, throw an error
    # If the property exists in the source object:
    # If the property is an Object, call this function recursively to merge values
    # If the property is an Object[], merge the arrays
    # If the property is a simple type, replace the value in the destination object with the value from the source object
    @($dst.Keys) | ForEach-Object {
        $prop = $_

        if ($src.PSObject.Properties.Name -eq $prop) {
            $dstProp = $dst."$prop"
            $srcProp = $src."$prop"
            $dstPropType = $dstProp.GetType().Name
            $srcPropType = $srcProp.GetType().Name

            if ($protectedSettings -contains $prop -and $srcProtectedSettings -notcontains $prop) {
                OutputDebug "Skipping merge of protected setting $prop"
                return
            }

            if ($srcPropType -eq "PSCustomObject" -and $dstPropType -eq "OrderedDictionary") {
                MergeCustomObjectIntoOrderedDictionary -dst $dst."$prop" -src $srcProp -context "$context > $prop" -metadata $metadata.properties[$prop]
            }
            elseif ($dstPropType -ne $srcPropType -and !($srcPropType -eq "Int64" -and $dstPropType -eq "Int32")) {
                # Under Linux, the Int fields read from the .json file will be Int64, while the settings defaults will be Int32
                # This is not seen as an error and will not throw an error
                throw "property $prop should be of type $dstPropType, is $srcPropType."
            }
            else {
                if ($srcProp -is [Object[]]) {
                    $srcProp | ForEach-Object {
                        $srcElm = $_
                        $srcElmType = $srcElm.GetType().Name
                        if ($srcElmType -eq "PSCustomObject") {
                            # Array of objects are not checked for uniqueness
                            $ht = [ordered]@{}
                            $srcElm.PSObject.Properties | Sort-Object -Property Name -Culture ([cultureinfo]::InvariantCulture) | ForEach-Object {
                                $ht[$_.Name] = $_.Value
                            }
                            $dst."$prop" += @($ht)
                        }
                        else {
                            # Add source element to destination array, but only if it does not already exist
                            $dst."$prop" = @($dst."$prop" + $srcElm | Select-Object -Unique)
                        }
                    }
                }
                else {
                    $dst."$prop" = $srcProp
                }
            }
        }
    }
}

function GetDefaultSettings
(
    [string] $repoName
)
{
    return [ordered]@{
        "type"                                          = "PTE"
        "unusedALGoSystemFiles"                         = @()
        "projects"                                      = @()
        "powerPlatformSolutionFolder"                   = ""
        "country"                                       = "us"
        "artifact"                                      = ""
        "companyName"                                   = ""
        "repoVersion"                                   = "1.0"
        "repoName"                                      = "$repoName"
        "versioningStrategy"                            = 0
        "runNumberOffset"                               = 0
        "appBuild"                                      = 0
        "appRevision"                                   = 0
        "keyVaultName"                                  = ""
        "licenseFileUrlSecretName"                      = "licenseFileUrl"
        "ghTokenWorkflowSecretName"                     = "ghTokenWorkflow"
        "adminCenterApiCredentialsSecretName"           = "adminCenterApiCredentials"
        "applicationInsightsConnectionStringSecretName" = "applicationInsightsConnectionString"
        "keyVaultCertificateUrlSecretName"              = "keyVaultCertificateUrl"
        "keyVaultCertificatePasswordSecretName"         = "keyVaultCertificatePassword"
        "keyVaultClientIdSecretName"                    = "keyVaultClientId"
        "keyVaultCodesignCertificateName"               = ""
        "codeSignCertificateUrlSecretName"              = "codeSignCertificateUrl"
        "codeSignCertificatePasswordSecretName"         = "codeSignCertificatePassword"
        "additionalCountries"                           = @()
        "appDependencies"                               = @()
        "projectName"                                   = ""
        "appFolders"                                    = @()
        "testDependencies"                              = @()
        "testFolders"                                   = @()
        "bcptTestFolders"                               = @()
        "pageScriptingTests"                            = @()
        "restoreDatabases"                              = @()
        "installApps"                                   = @()
        "installTestApps"                               = @()
        "installOnlyReferencedApps"                     = $true
        "runTestsInAllInstalledTestApps"                = $false
        "generateDependencyArtifact"                    = $false
        "skipUpgrade"                                   = $false
        "applicationDependency"                         = "18.0.0.0"
        "updateDependencies"                            = $false
        "installTestRunner"                             = $false
        "installTestFramework"                          = $false
        "installTestLibraries"                          = $false
        "installPerformanceToolkit"                     = $false
        "enableCodeCop"                                 = $false
        "enableUICop"                                   = $false
        "enableCodeAnalyzersOnTestApps"                 = $false
        "BCQuality"                                     = [ordered]@{
            "marketplaceRepo" = "https://github.com/microsoft/BCQuality"
            "version"         = "1.7"
            "enabledLayers"   = @()
            "disabledSkills"  = @()
            "knowledge"       = [ordered]@{
                "allow" = @()
                "deny"  = @()
            }
        }
        "CodeReviewAgent"                               = [ordered]@{
            "enabled"         = $false
            "branches"        = @()
            "model"           = "gpt-5.6-sol"
            "leafModel"       = "gpt-5.6-luna"
            "excludedAuthors" = @()
        }
        "customCodeCops"                                = @()
        "preprocessorSymbols"                           = @()
        "features"                                      = @()
        "trackALAlertsInGitHub"                         = $false
        "failOn"                                        = "error"
        "treatTestFailuresAsWarnings"                   = $false
        "rulesetFile"                                   = ""
        "enableExternalRulesets"                        = $false
        "vsixFile"                                      = ""
        "assignPremiumPlan"                             = $false
        "enableTaskScheduler"                           = $false
        "doNotBuildTests"                               = $false
        "doNotPerformUpgrade"                           = $false
        "doNotRunTests"                                 = $false
        "useSeparateTestAction"                         = [ordered]@{
            "enabled"                                   = $false
            "testType"                                  = ""
        }
        "doNotRunBcptTests"                             = $false
        "doNotRunPageScriptingTests"                    = $false
        "doNotPublishApps"                              = $false
        "doNotSignApps"                                 = $false
        "configPackages"                                = @()
        "appSourceCopMandatoryAffixes"                  = @()
        "deliverToAppSource"                            = [ordered]@{
            "mainAppFolder"                             = ""
            "productId"                                 = ""
            "includeDependencies"                       = @()
            "continuousDelivery"                        = $false
        }
        "obsoleteTagMinAllowedMajorMinor"               = ""
        "memoryLimit"                                   = ""
        "templateUrl"                                   = ""
        "templateSha"                                   = ""
        "templateBranch"                                = ""
        "appDependencyProbingPaths"                     = @()
        "useProjectDependencies"                        = $false
        "projectsToTest"                                = @()
        "runs-on"                                       = "windows-latest"
        "shell"                                         = ""
        "githubRunner"                                  = ""
        "githubRunnerShell"                             = ""
        "cacheImageName"                                = "my"
        "cacheKeepDays"                                 = 3
        "alwaysBuildAllProjects"                        = $false
        "incrementalBuilds"                             = [ordered]@{
            "onPush"                                    = $false
            "onPull_Request"                            = $true
            "onSchedule"                                = $false
            "retentionDays"                             = 30
            "mode"                                      = "modifiedApps" # modifiedProjects, modifiedApps
        }
        "microsoftTelemetryConnectionString"            = "InstrumentationKey=cd2cc63e-0f37-4968-b99a-532411a314b8;IngestionEndpoint=https://northeurope-2.in.applicationinsights.azure.com/"
        "partnerTelemetryConnectionString"              = ""
        "sendExtendedTelemetryToMicrosoft"              = $false
        "environments"                                  = @()
        "buildModes"                                    = @()
        "useCompilerFolder"                             = $false
        "workspaceCompilation"                          = [ordered]@{
            "enabled"                                   = $false
            "parallelism"                               = 1
        }
        "pullRequestTrigger"                            = "pull_request"
        "skipDraftPullRequests"                         = $false
        "adminCenterApi"                                = [ordered]@{
            "baseUrl"                                   = "https://api.businesscentral.dynamics.com"
            "applicationFamily"                         = "BusinessCentral"
            "operationTimeoutMinutes"                   = 30
        }
        "bcptThresholds"                                = [ordered]@{
            "DurationWarning"                           = 10
            "DurationError"                             = 25
            "NumberOfSqlStmtsWarning"                   = 5
            "NumberOfSqlStmtsError"                     = 10
        }
        "fullBuildPatterns"                             = @()
        "excludeEnvironments"                           = @()
        "alDoc"                                         = [ordered]@{
            "continuousDeployment"                      = $false
            "deployToGitHubPages"                        = $true
            "maxReleases"                                = 3
            "groupByProject"                             = $true
            "includeProjects"                            = @()
            "excludeProjects"                            = @()
            "header"                                     = "Documentation for {REPOSITORY} {VERSION}"
            "footer"                                     = "Documentation for <a href=""https://github.com/{REPOSITORY}"">{REPOSITORY}</a> made with <a href=""https://aka.ms/AL-Go"">AL-Go for GitHub</a>, <a href=""https://go.microsoft.com/fwlink/?linkid=2247728"">ALDoc</a> and <a href=""https://dotnet.github.io/docfx"">DocFx</a>"
            "defaultIndexMD"                             = "## Reference documentation\n\nThis is the generated reference documentation for [{REPOSITORY}](https://github.com/{REPOSITORY}).\n\nYou can use the navigation bar at the top and the table of contents to the left to navigate your documentation.\n\nYou can change this content by creating/editing the **{INDEXTEMPLATERELATIVEPATH}** file in your repository or use the alDoc:defaultIndexMD setting in your repository settings file (.github/AL-Go-Settings.json)\n\n{RELEASENOTES}"
            "defaultReleaseMD"                           = "## Release reference documentation\n\nThis is the generated reference documentation for [{REPOSITORY}](https://github.com/{REPOSITORY}).\n\nYou can use the navigation bar at the top and the table of contents to the left to navigate your documentation.\n\nYou can change this content by creating/editing the **{INDEXTEMPLATERELATIVEPATH}** file in your repository or use the alDoc:defaultReleaseMD setting in your repository settings file (.github/AL-Go-Settings.json)\n\n{RELEASENOTES}"
        }
        "trustMicrosoftNuGetFeeds"                      = $true
        "nuGetFeedSelectMode"                           = "LatestMatching"
        "commitOptions"                                 = [ordered]@{
            "messageSuffix"                             = ""
            "pullRequestAutoMerge"                      = $false
            "pullRequestMergeMethod"                    = "squash"
            "pullRequestLabels"                         = @()
            "createPullRequest"                         = $true
        }
        "trustedSigning"                                = [ordered]@{
            "Endpoint"                                  = ""
            "Account"                                   = ""
            "CertificateProfile"                        = ""
        }
        "useGitSubmodules"                              = "false"
        "gitSubmodulesTokenSecretName"                  = "gitSubmodulesToken"
        "shortLivedArtifactsRetentionDays"              = 1  # 0 means use GitHub default
        "reportSuppressedDiagnostics"                   = $false
        "workflowDefaultInputs"                         = @()
        "customALGoFiles"                               = [ordered]@{
            "filesToInclude"                            = @()
            "filesToExclude"                            = @()
        }
        "postponeProjectInBuildOrder"                   = $false
    }
}


<#
    .SYNOPSIS
        Read settings from the settings files and merge them into an ordered dictionary, with optional custom settings.
    .DESCRIPTION
        This function reads settings from various files and merges them into an ordered dictionary.
        Settings are applied in the following order. Later sources normally take precedence, except when an earlier
        source protects a setting and the later source does not also mark that setting as protected:
        - ALGoOrgSettings (github Variable)                    = Organization settings variable
        - .github/AL-Go-TemplateRepoSettings.doNotEdit.json    = Repository settings from custom template
        - .github/AL-Go-Settings.json                          = Repository Settings file
        - ALGoRepoSettings (github Variable)                   = Repository settings variable
        - .github/AL-Go-TemplateProjectSettings.doNotEdit.json = Project settings from custom template
        - <project>/.AL-Go/settings.json                       = Project settings file
        - .github/<workflowName>.settings.json                 = Workflow settings file
        - <project>/.AL-Go/<workflowName>.settings.json        = Project workflow settings file
        - <project>/.AL-Go/<userName>.settings.json            = User settings file
        - ALGoEnvSettings (github Variable)                    = Deployment Environment settings variable
        - customSettings parameter (JSON string)               = Custom settings applied last
    .PARAMETER baseFolder
        The base folder where the settings files are located. Default is $ENV:GITHUB_WORKSPACE when running in GitHub Actions.
    .PARAMETER repoName
        The name of the repository. Default is $ENV:GITHUB_REPOSITORY when running in GitHub Actions.
    .PARAMETER githubToken
        The token used to read repository custom properties. Default is $ENV:GITHUB_TOKEN.
    .PARAMETER githubApiUrl
        The GitHub API URL used to read repository custom properties. Default is $ENV:GITHUB_API_URL.
    .PARAMETER customProperties
        Optional custom property snapshot for local use and testing; when provided, no API request is made.
    .PARAMETER project
        The project path relative to the base folder. Default is '.'
    .PARAMETER buildMode
        The build mode to use when there are conditional settings. Default is "Default".
    .PARAMETER workflowName
        The name of the workflow. Default is $ENV:GITHUB_WORKFLOW when running in GitHub Actions.
    .PARAMETER userName
        The name of the user. Default is $ENV:GITHUB_ACTOR when running in GitHub Actions.
    .PARAMETER branchName
        The name of the branch to use for conditional settings. Default is $ENV:GITHUB_REF_NAME when running in GitHub Actions.
    .PARAMETER trigger
        The GitHub event name used for conditional settings (for example: push, pull_request, schedule, workflow_dispatch). Default is $ENV:GITHUB_EVENT_NAME.
    .PARAMETER orgSettingsVariableValue
        The value of the organization settings variable. Default is $ENV:ALGoOrgSettings.
    .PARAMETER repoSettingsVariableValue
        The value of the repository settings variable. Default is $ENV:ALGoRepoSettings.
    .PARAMETER environmentSettingsVariableValue
        The value of the current GitHub environment settings variable, based on workflow context. Default is $ENV:ALGoEnvSettings.
    .PARAMETER environmentName
        The value of the environment name, based on the workflow context. Default is $ENV:ALGoEnvName.
    .PARAMETER customSettings
        JSON formatted string applied last, subject to the same protected-settings rules as all other sources.
    .PARAMETER metadata
        Optional hashtable populated with setting sources, protection status, and skipped sources.
#>
function ReadSettings {
    Param(
        [string] $baseFolder = "$ENV:GITHUB_WORKSPACE",
        [string] $repoName = "$ENV:GITHUB_REPOSITORY",
        [string] $project = '.',
        [string] $buildMode = "Default",
        [string] $workflowName = "$ENV:GITHUB_WORKFLOW",
        [string] $userName = "$ENV:GITHUB_ACTOR",
        [string] $branchName = "$ENV:GITHUB_REF_NAME",
        [string] $trigger = "$ENV:GITHUB_EVENT_NAME",
        [string] $orgSettingsVariableValue = "$ENV:ALGoOrgSettings",
        [string] $repoSettingsVariableValue = "$ENV:ALGoRepoSettings",
        [string] $environmentSettingsVariableValue = "$ENV:ALGoEnvSettings",
        [string] $environmentName = "$ENV:ALGoEnvName",
        [string] $customSettings = "",
        [hashtable] $metadata = @{},
        [string] $githubToken = "$ENV:GITHUB_TOKEN",
        [string] $githubApiUrl = "$ENV:GITHUB_API_URL",
        [object] $customProperties
    )

    $customPropertiesProvided = $PSBoundParameters.ContainsKey('customProperties')

    # If the build is triggered by a pull request the refname will be the merge branch. To apply conditional settings we need to use the base branch
    if (($env:GITHUB_EVENT_NAME -eq "pull_request") -and ($branchName -eq $ENV:GITHUB_REF_NAME)) {
        $branchName = $env:GITHUB_BASE_REF
    }

    function GetSettingsObject {
        Param(
            [string] $path
        )

        if (Test-Path $path) {
            try {
                $settings = Get-Content $path -Encoding UTF8 | ConvertFrom-Json
                if ($settings) {
                    return $settings
                }
            }
            catch {
                throw "Error reading $path. Error was $($_.Exception.Message).`n$($_.ScriptStackTrace)"
            }
        }
        return $null
    }

    function InitializeDefaultSettingsMetadata {
        Param(
            [System.Collections.IDictionary] $settings,
            [hashtable] $metadata
        )

        $metadata.properties = @{}
        foreach ($prop in $settings.Keys) {
            $metadata.properties[$prop] = @{ sources = @('default') }

            if ($settings[$prop] -is [System.Collections.IDictionary]) {
                InitializeDefaultSettingsMetadata -settings $settings[$prop] -metadata $metadata.properties[$prop]
            }
        }
    }

    $fullRepoName = $repoName
    $repoName = $repoName.SubString("$repoName".LastIndexOf('/') + 1)
    $githubFolder = Join-Path $baseFolder ".github"
    $workflowName = SanitizeWorkflowName -workflowName $workflowName

    # Start with default settings
    $settings = GetDefaultSettings -repoName $repoName

    # Clear existing metadata before initializing default settings metadata
    $metadata.Clear()
    InitializeDefaultSettingsMetadata -settings $settings -metadata $metadata

    # Read settings from files and merge them into the settings object

    $settingsObjects = @()
    $customPropertiesLoaded = $false
    $customPropertiesForConditions = $null

    # Read settings from organization settings variable (parameter)
    if ($orgSettingsVariableValue) {
        $orgSettingsVariableObject = $orgSettingsVariableValue | ConvertFrom-Json
        $settingsObjects += @{
            "Source" = "ALGoOrgSettings"
            "Type" = "Variable"
            "Settings" = $orgSettingsVariableObject
        }
    }

    # Read settings from the custom template repository settings file
    $customTemplateRepoSettingsObject = GetSettingsObject -Path (Join-Path $baseFolder $CustomTemplateRepoSettingsFile)
    $settingsObjects += @{
        "Source" = "$CustomTemplateRepoSettingsFile"
        "Type" = "File"
        "Settings" = $customTemplateRepoSettingsObject
    }

    # Read settings from repository settings file
    $repoSettingsObject = GetSettingsObject -Path (Join-Path $baseFolder $RepoSettingsFile)
    $settingsObjects += @{
        "Source" = "$RepoSettingsFile"
        "Type" = "File"
        "Settings" = $repoSettingsObject
    }

    # Read settings from repository settings variable (parameter)
    if ($repoSettingsVariableValue) {
        $repoSettingsVariableObject = $repoSettingsVariableValue | ConvertFrom-Json
        $settingsObjects += @{
            "Source" = "ALGoRepoSettings"
            "Type" = "Variable"
            "Settings" = $repoSettingsVariableObject
        }
    }

    if ($project) {
        $customTemplateProjectSettingsObject = GetSettingsObject -Path (Join-Path $baseFolder $CustomTemplateProjectSettingsFile)
        $settingsObjects += @{
            "Source" = "$CustomTemplateProjectSettingsFile"
            "Type" = "File"
            "Settings" = $customTemplateProjectSettingsObject
        }

        # Read settings from project settings file
        $projectFolder = Join-Path $baseFolder $project -Resolve
        $projectSettingsObject = GetSettingsObject -Path (Join-Path $projectFolder $ALGoSettingsFile)
        $settingsObjects += @{
            "Source" = "$(Join-Path $project $ALGoSettingsFile)"
            "Type" = "File"
            "Settings" = $projectSettingsObject
        }
    }

    if ($workflowName) {
        # Read settings from workflow settings file
        $workflowSettingsObject = GetSettingsObject -Path (Join-Path $githubFolder "$workflowName.settings.json")
        $settingsObjects += @{
            "Source" = "$(Join-Path ".github" "$workflowName.settings.json")"
            "Type" = "File"
            "Settings" = $workflowSettingsObject
        }

        if ($project) {
            # Read settings from project workflow settings file
            $projectWorkflowSettingsObject = GetSettingsObject -Path (Join-Path $projectFolder "$ALGoFolderName/$workflowName.settings.json")
            $settingsObjects += @{
                "Source" = "$(Join-Path $project "$ALGoFolderName/$workflowName.settings.json")"
                "Type" = "File"
                "Settings" = $projectWorkflowSettingsObject
            }

            # Read settings from user settings file
            $userSettingsObject = GetSettingsObject -Path (Join-Path $projectFolder "$ALGoFolderName/$userName.settings.json")
            $settingsObjects += @{
                "Source" = "$(Join-Path $project "$ALGoFolderName/$userName.settings.json")"
                "Type" = "File"
                "Settings" = $userSettingsObject
            }
        }
    }

    if ($environmentSettingsVariableValue) {
        # Read settings from environment variable (parameter)
        $environmentVariableObject = $environmentSettingsVariableValue | ConvertFrom-Json

        # Warn user that 'DeployTo' setting needs to include environment name
        if ($environmentVariableObject.PSObject.Properties.Name -contains "DeployTo") {
            OutputWarning "The environment settings variable contains the property 'DeployTo'. Did you intend to use 'DeployTo$environmentName' instead? The 'DeployTo' property without a specific environment name is not supported."
        }
        # Warn user if 'runs-on', 'shell' or 'ContinuousDeployment' is defined in the environment settings variable, as these are not supported when defined there.
        if ($environmentVariableObject.PSObject.Properties.Name -contains "DeployTo$environmentName") {
            @('runs-on', 'shell', 'ContinuousDeployment') | ForEach-Object {
                if ($environmentVariableObject."DeployTo$environmentName".PSObject.Properties.Name -contains $_) {
                    OutputWarning "The property $_ in the DeployTo setting is not supported when defined within a GitHub deployment environment variable. Please define this property elsewhere."
                }
            }
        }
        $settingsObjects += @{
            "Source"   = "ALGoEnvSettings for $environmentName"
            "Type"     = "Variable"
            "Settings" = $environmentVariableObject
        }
    }

    # Read custom settings (parameter)
    if ($customSettings) {
        try {
            $customSettingsObject = $customSettings | ConvertFrom-Json
        }
        catch {
            throw "Failed to parse customSettings JSON: $($_.Exception.Message)"
        }
        $settingsObjects += @{
            "Source"   = "CustomSettings"
            "Type"     = "Parameter"
            "Settings" = $customSettingsObject
        }
    }

    foreach ($settingsObject in $settingsObjects) {
        $settingsJson = $settingsObject.Settings
        if ($settingsJson) {
            $context = "settings $($settingsObject.Source) ($($settingsObject.Type))"
            MergeCustomObjectIntoOrderedDictionary -dst $settings -src $settingsJson -context $context -metadata $metadata
            if ($settingsJson.PSObject.Properties.Name -eq "ConditionalSettings") {
                foreach ($conditionalSetting in $settingsJson.ConditionalSettings) {
                    if ("$conditionalSetting" -ne "") {
                        $supportedConditionProperties = @('buildModes', 'branches', 'repositories', 'projects', 'workflows', 'users', 'triggers', 'customProperties', 'settings')
                        $unsupportedConditionProperties = @($conditionalSetting.PSObject.Properties |
                            Where-Object { $_.Name -notin $supportedConditionProperties } |
                            Select-Object -ExpandProperty Name)
                        if ($unsupportedConditionProperties) {
                            throw "Unsupported ConditionalSettings condition '$($unsupportedConditionProperties -join ', ')' in $($settingsObject.Source)."
                        }

                        $conditionMet = $true
                        $conditions = @()
                        @{"buildModes" = $buildMode; "branches" = $branchName; "repositories" = $repoName; "projects" = $project; "workflows" = $workflowName; "users" = $userName; "triggers" = $trigger }.GetEnumerator() | ForEach-Object {
                            $propName = $_.Key
                            $propValue = $_.Value
                            if ($conditionMet -and $conditionalSetting.PSObject.Properties.Name -eq $propName) {

                                # If the property name is workflows then we should sanitize the workflow name in the same way we sanitize the $workflowName variable
                                if ($propName -eq "workflows") {
                                    $conditionalSetting."$propName" = $conditionalSetting."$propName" | ForEach-Object { SanitizeWorkflowName -workflowName $_ }
                                }

                                $conditionMet = $propValue -and $conditionMet -and ($conditionalSetting."$propName" | Where-Object { $propValue -like $_ })
                                $conditions += @("$($propName): $propValue")
                            }
                        }
                        if ($conditionalSetting.PSObject.Properties.Name -contains 'customProperties') {
                            $null = TestCustomPropertyConditions -conditions $conditionalSetting.customProperties -properties @{} -ValidateOnly
                            if ($conditionMet) {
                                if (-not $customPropertiesLoaded) {
                                    if ($customPropertiesProvided) {
                                        $customPropertiesForConditions = ConvertToCustomPropertiesMap -properties $customProperties
                                    }
                                    else {
                                        $customPropertiesForConditions = GetRepositoryCustomProperties -apiUrl $githubApiUrl -repository $fullRepoName -token $githubToken
                                    }
                                    $customPropertiesLoaded = $true
                                }
                                $conditionMet = TestCustomPropertyConditions -conditions $conditionalSetting.customProperties -properties $customPropertiesForConditions
                                $propertyNames = if ($conditionalSetting.customProperties -is [System.Collections.IDictionary]) {
                                    @($conditionalSetting.customProperties.Keys)
                                }
                                else {
                                    @($conditionalSetting.customProperties.PSObject.Properties | Select-Object -ExpandProperty Name)
                                }
                                $conditions += "customProperties: $($propertyNames -join ', ')"
                            }
                        }
                        if ($conditionMet) {
                            $conditionalContext = "$context > conditional settings for $($conditions -join ', ')"
                            MergeCustomObjectIntoOrderedDictionary -dst $settings -src $conditionalSetting.settings -context $conditionalContext -metadata $metadata
                        }
                    }
                }
            }
        }
        else {
            OutputDebug "No settings found in $($settingsObject.Source) ($($settingsObject.Type))"
        }
    }

    # runs-on is used for all jobs except for the build job (basically all jobs which doesn't need a container)
    # gitHubRunner is used for the build job (or basically all jobs that needs a container)
    #
    # shell defaults to "powershell" unless runs-on is Ubuntu (Linux), then it defaults to pwsh
    #
    # gitHubRunner defaults to "runs-on", unless runs-on is Ubuntu (Linux) as this won't work.
    # gitHubRunnerShell defaults to "shell"
    #
    # The exception for keeping gitHubRunner to Windows-Latest (when set to Ubuntu-*) will be removed when all jobs supports Ubuntu (Linux)
    # At some point in the future (likely version 3.0), we will switch to Ubuntu (Linux) as default for "runs-on"
    #
    if ($settings.shell -eq "") {
        if ($settings."runs-on" -like "*ubuntu-*") {
            OutputDebug "Setting shell to pwsh for ubuntu"
            $settings.shell = "pwsh"
        }
        else {
            OutputDebug "Setting shell to powershell for non-ubuntu"
            $settings.shell = "powershell"
        }

        # Record the source of the shell setting in the metadata
        $metadata.properties.shell.sources += 'derived from runs-on'
    }
    if ($settings.githubRunner -eq "") {
        if ($settings."runs-on" -like "*ubuntu-*") {
            OutputDebug "Setting gitHubRunner to windows-latest for ubuntu"
            $settings.githubRunner = "windows-latest"
        }
        else {
            OutputDebug "Setting gitHubRunner to runs-on value: $($settings."runs-on")"
            $settings.githubRunner = $settings."runs-on"
        }

        # Record the source of the gitHubRunner setting in the metadata
        $metadata.properties.githubRunner.sources += 'derived from runs-on'
    }
    if ($settings.githubRunnerShell -eq "") {
        OutputDebug "Setting gitHubRunnerShell to shell value: $($settings.shell)"
        $settings.githubRunnerShell = $settings.shell

        # Record the source of the gitHubRunnerShell setting in the metadata
        $metadata.properties.githubRunnerShell.sources += 'derived from shell'
    }

    # Check that gitHubRunnerShell and Shell is valid
    if ($settings.githubRunnerShell -ne "powershell" -and $settings.githubRunnerShell -ne "pwsh") {
        throw "Invalid value for setting: gitHubRunnerShell: $($settings.githubRunnerShell)"
    }
    if ($settings.shell -ne "powershell" -and $settings.shell -ne "pwsh") {
        throw "Invalid value for setting: shell: $($settings.githubRunnerShell)"
    }

    if (($settings.githubRunner -like "*ubuntu-*") -and ($settings.githubRunnerShell -eq "powershell")) {
        OutputDebug "Switching shell to pwsh for ubuntu"
        $settings.githubRunnerShell = "pwsh"

        # Record the source of the gitHubRunnerShell setting in the metadata
        $metadata.properties.githubRunnerShell.sources += 'derived from githubRunner'
    }

    if($settings.projectName -eq '') {
        OutputDebug "Setting projectName to default value: $project"
        $settings.projectName = $project # Default to project path as project name

        # Record the source of the projectName setting in the metadata
        $metadata.properties.projectName.sources += 'derived from project'
    }

    # Interpret zero or negative parallelism as the max number of processors
    if ($settings.workspaceCompilation.parallelism -le 0) {
        $settings.workspaceCompilation.parallelism = [System.Environment]::ProcessorCount

        # Record the source of the workspaceCompilation.parallelism setting in the metadata
        $metadata.properties.workspaceCompilation.properties.parallelism.sources += 'derived from processor count'
    }

    $settings | ValidateSettings

    $settings
}

<#
    .SYNOPSIS
        Validate the settings against the settings schema file.
    .PARAMETER settings
        The settings to validate.
#>
function ValidateSettings {
    Param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        $settings
    )
    Process {
        if ($PSVersionTable.PSVersion.Major -lt 7) {
            return
        }

        $settingsJson = ConvertTo-Json -InputObject $settings -Depth 99 -Compress
        $settingsSchemaFile = Join-Path $PSScriptRoot "settings.schema.json" -Resolve

        $result = ""
        try{
            Test-Json -Json $settingsJson -SchemaFile $settingsSchemaFile -ErrorVariable result -ErrorAction SilentlyContinue | Out-Null
        }
        catch {
            OutputWarning "Error validating settings. Error: $($_.Exception.Message)"
        }
        if ($result) {
            OutputWarning "Settings are not valid. Error: $result"
        }
    }
}

<#
    .SYNOPSIS
    Writes the source and protection status of each resolved setting without exposing setting values.
#>
function OutputSettingsSources {
    Param(
        [System.Collections.IDictionary] $settings,
        [hashtable] $metadata,
        [string] $prefix = ''
    )

    foreach ($prop in $settings.Keys) {
        $path = if ($prefix) { "$prefix.$prop" } else { $prop }
        $propertyMetadata = if ($metadata -and $metadata.ContainsKey('properties')) { $metadata.properties[$prop] } else { $null }
        $sources = if ($propertyMetadata -and $propertyMetadata.sources.Count -gt 0) { $propertyMetadata.sources -join ', ' } else { 'unknown' }
        $isProtected = [bool]($propertyMetadata -and $propertyMetadata.ContainsKey('protected') -and $propertyMetadata.protected)
        Write-Host "${path}: $sources$(if ($isProtected) { ' (protected)' })"

        if ($settings[$prop] -is [System.Collections.IDictionary]) {
            OutputSettingsSources -settings $settings[$prop] -metadata $propertyMetadata -prefix $path
        }
    }
}

<#
    .SYNOPSIS
        Writes notices for skipped setting sources without exposing setting values.
#>
function OutputSettingsNotices {
    Param(
        [System.Collections.IDictionary] $settings,
        [hashtable] $metadata,
        [string] $prefix = ''
    )

    foreach ($prop in $settings.Keys) {
        $path = if ($prefix) { "$prefix.$prop" } else { $prop }
        $propertyMetadata = if ($metadata -and $metadata.ContainsKey('properties')) { $metadata.properties[$prop] } else { $null }
        if ($propertyMetadata -and $propertyMetadata.ContainsKey('sourcesSkipped')) {
            foreach ($skipped in $propertyMetadata.sourcesSkipped) {
                OutputNotice "Skipped setting ${path} from $($skipped.source): $($skipped.reason)"
            }
        }
        if ($settings[$prop] -is [System.Collections.IDictionary]) {
            OutputSettingsNotices -settings $settings[$prop] -metadata $propertyMetadata -prefix $path
        }
    }
}

<#
    .SYNOPSIS
        Sanitize a workflow name by removing invalid file name characters.
    .PARAMETER workflowName
        The workflow name to sanitize.
    .OUTPUTS
        The sanitized workflow name.
#>
function SanitizeWorkflowName {
    Param(
        [string] $workflowName
    )
    return $workflowName.Trim().Split([System.IO.Path]::getInvalidFileNameChars()) -join ""
}

Export-ModuleMember -Function ReadSettings, OutputSettingsSources, OutputSettingsNotices
Export-ModuleMember -Variable ALGoFolderName, ALGoSettingsFile, RepoSettingsFile, CustomTemplateRepoSettingsFile, CustomTemplateProjectSettingsFile, RepoSettingsFileName, ALGoSettingsFileName, CustomTemplateRepoSettingsFileName, CustomTemplateProjectSettingsFileName
