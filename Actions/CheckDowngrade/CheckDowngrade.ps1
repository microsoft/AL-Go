<#
.SYNOPSIS
    Fails the deployment if an app in the build artifact has a lower version than the version installed in the target Business Central environment.
.DESCRIPTION
    Without this check, deploying an app whose app.json version is lower than the installed version completes successfully (green checkmark).
    The check runs only when failOnAppVersionDowngrade is enabled globally or in DeployTo<environmentName>.
    The check is skipped for environments deployed using a custom .github/DeployTo<EnvironmentType>.ps1 script.
#>
Param(
    [Parameter(HelpMessage = "The GitHub token running the action", Mandatory = $false)]
    [string] $token,
    [Parameter(HelpMessage = "Name of environment to validate", Mandatory = $true)]
    [string] $environmentName,
    [Parameter(HelpMessage = "Path to the downloaded artifacts to validate", Mandatory = $true)]
    [string] $artifactsFolder,
    [Parameter(HelpMessage = "Type of deployment (CD or Publish)", Mandatory = $false)]
    [ValidateSet('CD','Publish')]
    [string] $type = "CD",
    [Parameter(HelpMessage = "The settings for all Deployment Environments", Mandatory = $true)]
    [string] $deploymentEnvironmentsJson,
    [Parameter(HelpMessage = "Artifacts version. Used to check if this is a deployment from a PR", Mandatory = $false)]
    [string] $artifactsVersion = ''
)

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Import-Module (Join-Path -Path $PSScriptRoot -ChildPath "..\Deploy\Deploy.psm1" -Resolve)
Import-Module (Join-Path -Path $PSScriptRoot -ChildPath "..\.Modules\AdminCenterApi.psm1" -Resolve) -DisableNameChecking
. (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)

$settings = $env:Settings | ConvertFrom-Json | ConvertTo-HashTable -recurse
$deploymentSettings = GetDeploymentSettings -deploymentEnvironmentsJson $deploymentEnvironmentsJson -environmentName $environmentName -settings $settings

if (-not (GetFailOnAppVersionDowngrade -deploymentSettings $deploymentSettings -settings $settings)) {
    Write-Host "Downgrade check is disabled for environment '$environmentName'."
    return
}

# Mirror Deploy.ps1: environments handled by a custom DeployTo<EnvironmentType>.ps1 script are not deployed through the built-in SaaS path
$githubFolder = Join-Path $ENV:GITHUB_WORKSPACE '.github'
if (Test-Path -Path $githubFolder -PathType Container) {
    $customScript = Get-ChildItem -Path $githubFolder | Where-Object { $_.Name -eq "DeployTo$($deploymentSettings.EnvironmentType).ps1" }
    if ($customScript) {
        OutputNotice -message "Downgrade check skipped for environment '$environmentName' because it is deployed using the custom deployment script $($customScript.Name)."
        return
    }
}

DownloadAndImportBcContainerHelper

$envName = $environmentName.Split(' ')[0]
$secrets = $env:Secrets | ConvertFrom-Json | ConvertTo-HashTable -recurse
$authContext = $null
foreach ($secretName in "$($envName)-AuthContext", "$($envName)_AuthContext", "AuthContext") {
    if ($secrets.ContainsKey($secretName) -and $secrets."$secretName") {
        # Secret property values are already masked by the ReadSecrets action, which produces $env:Secrets
        $authContext = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($secrets."$secretName"))
        break
    }
}
if (-not $authContext) {
     # Device codes are single-use: redeeming one here would make the Deploy action's authentication fail
     if ($env:deviceCode) {
         OutputNotice -message "Standalone downgrade check skipped for environment '$environmentName' because device-code authentication must be completed by Deploy; Deploy will enforce the downgrade check."
         return
     }
     # Mirror Deploy.ps1: CD silently skips environments without AuthContext unless continuousDeployment is set
     elseif ($type -eq 'CD' -and -not ($deploymentSettings.ContainsKey('continuousDeployment') -and $deploymentSettings.continuousDeployment)) {
         OutputNotice -message "Downgrade check skipped for environment '$environmentName' because no Authentication Context was found."
         return
     }
     else {
         throw "No Authentication Context found for environment ($environmentName)."
     }
 }

$authContextParams = $authContext | ConvertFrom-Json | ConvertTo-HashTable -recurse
$bcAuthContext = New-BcAuthContext @authContextParams
if ($null -eq $bcAuthContext) {
    throw "Authentication failed for environment '$environmentName'."
}

# Validate the apps that the Deploy action will deploy (including test apps when includeTestAppsInSandboxEnvironment is enabled)
$appsToDeploy, $dependencies = GetAppsAndDependenciesFromArtifacts -token $token -artifactsFolder $artifactsFolder -deploymentSettings $deploymentSettings -artifactsVersion $artifactsVersion
$appsToDeploy = @($appsToDeploy | Where-Object { $_ })

if (-not $appsToDeploy) {
    Write-Host "No apps to deploy found for downgrade validation in '$artifactsFolder'."
    return
}

# Select the installed-app reader the same way Deploy does, so a custom Admin Center target (adminCenterApi.baseUrl, applicationFamily) is honored
$environmentUrl = "$($bcContainerHelperConfig.baseUrl.TrimEnd('/'))/$($bcAuthContext.tenantId)/$($deploymentSettings.EnvironmentName)"
$response = Invoke-RestMethod -UseBasicParsing -Method Get -Uri "$environmentUrl/deployment/url"
if ($response.Status -eq "DoesNotExist") {
    throw "Environment with name $($deploymentSettings.EnvironmentName) does not exist in the current authorization context."
}
if ($response.Status -ne "Ready") {
    throw "Environment with name $($deploymentSettings.EnvironmentName) is not ready (Status is $($response.Status))."
}
$sandboxEnvironment = ($response.environmentType -eq 1)
$scope = $deploymentSettings['Scope']
if ($null -eq $scope) {
    if ($settings['type'] -eq 'AppSource App' -or ($sandboxEnvironment -and !($bcAuthContext['ClientSecret'] -or $bcAuthContext['ClientAssertion']))) {
        $scope = 'Dev'
    }
    else {
        $scope = 'PTE'
    }
}
elseif (@('Dev','PTE') -notcontains $scope) {
    throw "Invalid Scope $($scope). Valid values are Dev and PTE."
}
$hasPTEDependencies = $false
if ($scope -eq 'Dev' -and $deploymentSettings['DependencyInstallMode'] -ne 'ignore') {
    foreach ($dependency in @($dependencies | Where-Object { $_ })) {
        $dependencyJson = Get-AppJsonFromAppFile -appFile $dependency
        if ($dependencyJson.idRanges.from -ge 50000 -and $dependencyJson.idRanges.from -lt 100000) {
            $hasPTEDependencies = $true
            break
        }
    }
}
if ($scope -eq 'PTE' -or $hasPTEDependencies) {
    $adminAuthContext = $bcAuthContext.Clone()
    Initialize-AdminCenterAuthContext -authContext $adminAuthContext -settings $settings `
        -preserveScopes:([bool]($authContextParams['scopes'] -or $authContextParams['resource']))
    Initialize-PTEPublishingApi -bcAuthContext $bcAuthContext -environment $deploymentSettings.EnvironmentName
}

CheckInstalledApps -bcAuthContext $bcAuthContext -environment $deploymentSettings.EnvironmentName -appFiles $appsToDeploy -failOnDowngrade

Write-Host "Downgrade check passed for environment '$environmentName'."
