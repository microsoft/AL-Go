# Continuous Deployment

Using Continuous Deployment you can deploy your apps to an online environment continuously. Much like with continuous delivery, you need to setup an authentication context and then you need to setup an environment.

> [!NOTE]
> The authentication context can use **impersonation** (which uses a **refreshtoken**, which typically is valid for **90** days) or **S2S** (which uses **ClientId** and **ClientSecret**, which needs to be **registered** inside your **Business Central Environment**.

First thing we need to do is to create an **environment** in your **GitHub repository** with a name, which identifies your Business Central environment.

Navigate to your single-project repository (**repo1**), select **Settings** -> **Environments** and click **New environment**. Enter a name for your Business Central environment and click **Configure environment**

| ![image](https://github.com/microsoft/AL-Go/assets/10775043/72dc1a40-bb14-4e2a-9d8a-35f36bf623a3) |
|-|

In the environment configuration screen, Click **Add secret** under **Environment secrets**. Create a secret called AUTHCONTEXT and use one of the two mechanisms described below to create the auth context value:

> [!NOTE]
> The Environments tab in repository **Settings** is only supported in **paid SKUs** of GitHub or for **public repositories**. It is possible to use repository or organizational secrets for authenticating to environments defined in **Settings**, as an alternative to using environment secrets as we have done here, but this is not part of this workshop.

After creating the environment and the AUTHCONTEXT secret, you should create a setting structure called DeployTo followed by your GitHub environment name. Read more about the DeployTo setting [here](https://aka.ms/algosettings#DeployTo)).
If your actual Business Central environment has a different name than your GitHub environment, you can add an EnvironmentName property to the DeliverTo settings like:

```json
  "DeployToMy-QA": {
    "EnvironmentName": "QA",
    "continuousDeployment": true
  }
```

At this time, these settings cannot be added as environment variables, we might add this in the future.

## Securing your deployment environments

GitHub environments are the security boundary around your deployment credentials (the `AUTHCONTEXT` secret) and the workflow jobs that use them. Before you point an environment at a real tenant - and especially before you point it at production - configure *deployment branch restrictions* and other environment protection rules so that only approved branches can deploy and (for production) a human must approve each deployment.

For the available controls and step-by-step instructions, see the official GitHub documentation: [Managing environments for deployment](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments) and the [Deployment protection rules](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-protection-rules) reference (including [Deployment branches and tags](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-branches-and-tags) and [Required reviewers](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#required-reviewers)).

## Creating an AUTHCONTEXT that uses impersonation

Easiest way to create an authentication context with impersonation for AL-Go for GitHub is to use the following PowerShell line from a machine with the latest **BcContainerHelper** module installed:

```powershell
New-BcAuthContext -includeDeviceLogin | New-ALGoAuthContext | set-Clipboard
```

This command will display the well-known device login text: **To sign in, use a web browser to open the page https://microsoft.com/devicelogin and enter the code XXXXXXX to authenticate.**

Complete the login with a Business Central user, which has access to deploy applications in the environment setup for continuous deployment. This will generate an Authorization context for the environment and Copy it automatically to your clipboard.

Return to the "Add Secret" dialog from the environment configuration screen, paste the secret into the "Value" field, and click **Add secret**.

| ![image](https://github.com/microsoft/AL-Go/assets/10775043/7d825d02-a22f-41fc-b291-08dea0685676) |
|-|

Now, select **Actions** and select the **CI/CD** workflow and click **Run workflow**. Inspect the workflow and see that deployment now also deploys your apps:

| ![image](https://github.com/microsoft/AL-Go/assets/10775043/2e390351-f9a5-49a5-a50c-25671022633c) |
|-|

The URL under the deployment will navigate to the environment.

Opening the Business Central environment and navigating to **Extension Management** reveals that both apps from repo1 has been installed in the development scope. If the environment was a production environment, the apps would have been installed in the Global Scope as Per Tenant Extensions.

| ![image](https://github.com/microsoft/AL-Go/assets/10775043/40e5f9de-319c-4151-aa31-98a32732bfce) |
|-|

> [!NOTE]
> You need to update the AuthContext secret every 90 days for now.

## Creating an AUTHCONTEXT that uses S2S

For using **S2S**, you need to do some preparation first. Follow [this](https://learn.microsoft.com/en-us/dynamics365/business-central/dev-itpro/administration/automation-apis-using-s2s-authentication) description to setup a **Microsoft Entra application** and register it inside the **Business Central environment** you want to deploy to.

> [!TIP]
> The term "application" in the context of Microsoft Entra can cause some confusion. You create an application registration, and allow access to X resources through that application registration.
>
> The application registration is allowed to forward the access token obtained with these permissions to a set of URLs. Now the owner of the ClientID and the ClientSecret or certificate can now authenticate and obtain the permissions assigned to that app registration.
>
> The Microsoft Entra application registration is not tied to a specific Business Central app, customer, partner, vendor, person or purpose - it is up to the creator of the app registration to determine this. You can have one application registration, which you can use for various test purposes (many different apps), while having more purposefull application registrations for production.
>
> Secrets and certificates can be revoked (if compromised) and permissions can be changed - this indirect way of authentication does provide more security than a simple username/password, which everybody understands.

Once this is done, you can then create an Authentication context secret by using this PowerShell line from a machine with the latest BcContainerHelper module installed:

```powershell
New-BcAuthContext -clientID $clientID -clientSecret $clientSecret -tenantID $tenantID | New-ALGoAuthContext | Set-Clipboard
```

Paste the value from the clipboard into the "Value" field of the **AuthContext** secret for the environment and you should be good to go.

## PTE deployment authorization

The Automation API's PTE upload (`extensionUpload`) is [deprecated and planned for removal in 2027 release wave 1](https://learn.microsoft.com/en-us/dynamics365/business-central/dev-itpro/administration/resources/dynamics_extensionupload), so configure the Admin API permissions below before removal because AL-Go's fallback depends on this endpoint.

For **BC 29 or later**, AL-Go prefers administration center publishing for PTEs. To enable it with S2S authentication, add the **AdminCenter.ReadWrite.All** application permission under **Dynamics 365 Business Central**, grant **tenant admin consent**, and add the client ID to **Authorized Microsoft Entra apps** in the Business Central administration center. Keep the environment API permissions, such as **Automation.ReadWrite.All** and **API.ReadWrite.All** where required, and the Microsoft Entra application registration and permission sets inside each Business Central environment.

With delegated authentication (impersonation), administration center publishing requires appropriate **Business Central administration center access** as well as the environment permissions. The existing **AUTHCONTEXT** credential structure and the commands above remain unchanged. See the official [Business Central administration center API documentation](https://learn.microsoft.com/en-us/dynamics365/business-central/dev-itpro/administration/administration-center-api) for authentication and authorization details.

Before dependency installation and primary PTE publishing, AL-Go checks administration center access once by reading the target's installed apps. If this check fails authentication or authorization, AL-Go selects the existing Automation API and warns for BC 29 or later. For other check failures, AL-Go reads the target version through Automation: a confirmed version below BC 29 continues through Automation with a warning; BC 29 or later, or an unknown version, stops with the original Admin error. All PTE publishing and installed-app reads then use the selected API; failures never switch APIs. Dev deployments without PTE dependency packages do not perform this check.

A successful read does not guarantee permission to install apps. If installation or operation tracking later fails, including an authorization error, deployment stops. Update the authorization above to use the preferred publishing path.

This behavior also applies when a **Scope Dev** deployment installs or upgrades a PTE dependency on **BC 29 or later**. Publishing primary apps through the sandbox development endpoint does not itself require the additional authorization. Deployment to earlier BC versions is unchanged.

## Custom deployment targets

For native Admin Center calls to an Embed or other custom service, set the repository-level `adminCenterApi` object with `baseUrl` (the HTTPS API root) and `applicationFamily` (the service's exact application family). These apply to installed-app reads, PTE publishing and operation tracking only. Both fields are optional and can be overridden independently. For example:

```json
{
  "adminCenterApi": {
    "baseUrl": "https://api.example.com",
    "applicationFamily": "YourApplicationFamily"
  }
}
```

The default `adminCenterApi.baseUrl` is `https://api.businesscentral.dynamics.com`, regardless of BCH settings; an explicit empty string also uses this endpoint. The family defaults to `BusinessCentral` and is never inferred from the host. Automation and AppSource operations keep their existing BCH configuration and authentication; configure the top-level `apiBaseUrl` setting separately if needed. The top-level `baseUrl` setting controls the web-client/readiness URL. These are JSON setting names, not a nested `bcContainerHelperConfig` object. See [BcContainerHelper settings](../Scenarios/settings.md#bccontainerhelper-settings).

The optional `adminCenterApi.operationTimeoutMinutes` integer defaults to `30`. It limits elapsed operation polling separately for each app after its native upload completes. Set it to `0` to wait without this deadline, subject to workflow/job timeouts. A negative integer produces a warning and is treated as `0`. Individual request timeouts and the consecutive transient status-read retry budget remain in effect. A polling timeout stops deployment of remaining apps without canceling the server operation or replaying the upload; this setting does not affect Automation publishing.

Each Deploy run maintains a separate Admin authentication context and reuses its renewed tokens, using the Admin API root as the default OAuth resource without changing the BCH context. Explicit `AUTHCONTEXT` scopes or resource values are preserved, not retargeted; they must authorize the Admin service too. Credentials must support token renewal for that resource, and the service must support the corresponding API contracts and authorization.

## Old published versions

For apps published through the administration center, AL-Go leaves old-version cleanup to Business Central. Older published versions may remain after deployment until background cleanup runs. On a BC 30 sandbox, cleanup was observed after an overnight interval, leaving the installed version and the latest uninstalled version; this is not a guaranteed nightly schedule or retention policy.

The optional `DeployTo<environment>.unpublishOldVersions` boolean (default `false`) does not control background cleanup. When enabled, AL-Go warns and skips explicit unpublish for apps published through the administration center without failing deployment.

For Automation publishing, enabling the setting removes only selected primary apps' uninstalled versions older than their currently installed version after successful **Scope PTE** publishing, including apps skipped because the same or a newer version is installed. This requires **BC 25.4 or later**. Cleanup errors remain warnings, and the setting does not apply to Scope Dev or custom deployments.

## Custom Deployments

AL-Go can also be setup for custom deployment when you want to deploy to non-SaaS environments. More about this in the advanced section.

## Important Note: Automatic Skip Behavior

The Deploy step is automatically skipped when no app artifacts are available, so environments are only targeted when there is something to deploy.

This section was about Continuous Deployment, but you might not want to deploy to production environments continuously - how can we publish to production on demand?

______________________________________________________________________

[Index](Index.md)  [next](PublishToProduction.md)
