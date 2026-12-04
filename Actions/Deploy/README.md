# Deploy

Deploy Apps to online environment

## PTE publishing

Deploys PTEs in dependency order, skipping app versions already installed or superseded.
Native publishing logs each app's name and version when installation starts and succeeds, or the installed version when it skips the app.

On BC 29+, PTE deployment checks administration center access first and selects Automation only for authentication or authorization failures. The selected API is used throughout the action. Configure the [required authorization](../../Workshop/ContinuousDeployment.md#pte-deployment-authorization). Primary-app Dev publishing is unchanged.

If the Admin check fails for another reason, a read-only Automation version check allows confirmed targets below BC 29 to continue. BC 29+ or an unknown version retains the original Admin error. Deployment error annotations include the service's error details when provided.

Optional `DeployTo<environment>.unpublishOldVersions` (default `false`) cleans older, uninstalled versions after Automation deployment on BC 25.4+. Administration center deployments use Business Central's background cleanup. See [cleanup details](../../Workshop/ContinuousDeployment.md#old-published-versions).

For custom Admin services, use the repository setting `adminCenterApi` with `baseUrl` and `applicationFamily`; Automation keeps its BCH configuration. These settings are validated only for PTE work, including PTE dependencies, not pure Dev deployment. See [target configuration and authentication](../../Workshop/ContinuousDeployment.md#custom-deployment-targets).

`adminCenterApi.operationTimeoutMinutes` defaults to `30` and limits polling per app after its native upload completes. `0` disables this elapsed deadline; a negative integer produces a warning and is treated as `0`. Workflow/job timeouts, individual request timeouts and consecutive transient status-read retries still apply. A timeout does not cancel the server operation or replay the upload, and remaining apps are not deployed. Automation publishing is unchanged.

## INPUT

### ENV variables

| Name | Description |
| :-- | :-- |
| Settings | env.Settings must be set by a prior call to the ReadSettings Action |
| Secrets | env.Secrets with delivery target context secrets must be read by a prior call to the ReadSecrets Action |
| deviceCode | When deploying to a single environment which doesn't have an AuthContext, we will wait for the user to finalize the deviceflow with this deviceCode |

### Parameters

| Name | Required | Description | Default value |
| :-- | :-: | :-- | :-- |
| shell | | The shell (powershell or pwsh) in which the PowerShell script in this action should run | powershell |
| environmentName | Yes | Name of environment to deploy to |
| artifactsFolder | Yes | Path to the downloaded artifacts to deploy | |
| type | | Type of delivery (CD or Release) | CD |
| deploymentEnvironmentsJson | Yes | The settings for all Deployment Environments | |
| artifactsVersion | | Artifacts version. Used to check if this is a deployment from a PR | |

When the [failOnAppVersionDowngrade](https://aka.ms/algosettings#failOnAppVersionDowngrade) setting is enabled for the environment, the deployment fails if an app in the artifact has a lower version than the version installed in the environment. The check is performed before dependencies are installed or upgraded, and again immediately before publishing.

## OUTPUT

| Name | Description |
| :-- | :-- |
| environmentUrl | The URL for the environment. This URL is presented in the Deploy Step in summary under the environment name |
