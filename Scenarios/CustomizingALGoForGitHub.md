# Customizing AL-Go for GitHub

AL-Go for GitHub is a plug-and-play DevOps solution, intended to support 100% of the functionality needed by 90% of the people developing applications for Microsoft Dynamics 365 Business Central out-of-the-box.

If AL-Go functionality out-of-the-box doesn't match your needs, you should always start by creating a feature suggestion [here](https://github.com/microsoft/AL-Go/discussions) and see whether your needs are met by other mechanisms or required by other partners and should be part of AL-Go for GitHub.

If your feature should be part of AL-Go for GitHub, you can select to [contribute](Contribute.md) to AL-Go for GitHub yourself or wait for Microsoft or other partners to pickup your feature suggestion.

If your feature suggestion isn't accepted, you really have three options:

1. Customize AL-Go for GitHub to fit your needs
1. Select another managed DevOps solution
1. Create your own DevOps solution from scratch (not recommended)

Creating your own DevOps solution from scratch requires dedicated resources to develop and maintain workflows, processes etc. **This is not a small task**. There are many moving parts in a DevOps solution, which might require you to make changes to workflows and scripts over time and stay secure and having to maintain many repositories is tedious and time consuming, even when using templates and other advanced features.

Microsoft will continuously develop and maintain AL-Go for GitHub and ensure that we always use the latest versions of GitHub actions, which are under our control. Microsoft will never add dependencies to any third party GitHub action, which are not under our control.

Keeping your repositories up-to-date can be done manually or on a schedule (like Windows update really). You will be notified when an update is available and we recommend that you keep your repositories up-to-date at all time. If you make modifications to the AL-Go System Files (scripts and workflows) in your repository, in other ways than described in this document, these changes will be removed with the next AL-Go update.

> [!TIP]
> If for some reason the updated version of AL-Go for GitHub doesn't work for you, we recommend that you file an issue [here](https://github.com/microsoft/AL-Go/issues) with a detailed description of the problem and full logs of the failing workflows. You can then revert back to the prior version of AL-Go for GitHub until the issue is resolved.
>
> It is important to get back to the mainstream version of AL-Go for GitHub as soon as the issue is resolved.

There are three ways you can customize AL-Go for GitHub to fit your needs. You can

1. customize the repository with custom scripts, workflows or jobs following the guidelines below
1. create a customized repository and use this as your custom template repository
1. fork the AL-Go for GitHub and create your "own" version (not recommended)

> [!CAUTION]
> The more you customize AL-Go for GitHub, the more likely you are to be broken by future updates to AL-Go for GitHub, meaning that you will have to update your customizations to match the changes in AL-Go for GitHub.

## Customizing your repository

There are several ways you can customize your AL-Go repository and ensure that the changes you make, will survive an update of AL-Go for GitHub.

### Hide/Remove unused workflows

By adding a setting called [`unusedALGoSystemFiles`](https://aka.ms/algosettings#unusedalgosystemfiles) in your [repo settings](https://aka.ms/algosettings#settings), you can tell AL-Go for GitHub that these system files are not used. Example:

```
  "unusedALGoSystemFiles": [
    "AddExistingAppOrTestApp.yaml",
    "CreateApp.yaml",
    "CreatePerformanceTestApp.yaml",
    "CreateTestApp.yaml",
    "cloudDevEnv.ps1"
  ]
```

This setting will cause AL-Go for GitHub to remove these files during the next update. Note that if you remove files like `_BuildALGoProject.yaml`, AL-Go will obviously stop working as intended - so please use with care.

### Custom delivery

You can setup [custom delivery](https://aka.ms/algosettings#customdelivery) in order to deliver your apps to locations not supported by AL-Go for GitHub out-of-the-box, by adding a custom delivery powershell script (named `.github/DeliverTo<DeliveryTarget>.ps1`) and a context secret (called `<DeliveryTarget>Context`) formatted as compressed json, you can define the delivery functionality as you like. Example:

```powershell
Param([Hashtable] $parameters)

Get-ChildItem -Path $parameters.appsFolder | Out-Host
$context = $parameters.context | ConvertFrom-Json
Write-Host "Token Length: $($context.Token.Length)"
```

In this example the context secret is assumed to contain a Token property. Read [this](https://aka.ms/algosettings#customdelivery) for more information.

### Custom deployment

You can setup [custom deployment](https://aka.ms/algosettings#customdeployment) to environment types not supported by AL-Go for GitHub out-of-the-box. You can also override deployment functionality to environment Type `SaaS` if you like. You can add an environment called `<EnvironmentName>` and a `DeployTo<EnvironmentName>` setting, defining which environment Type should be used. Example:

```json
  "Environments": [
    "<EnvironmentName>"
  ],
  "DeployTo<EnvironmentName>": {
    "EnvironmentType": "<EnvironmentType>"
  }
```

You also need to create an AuthContext secret (called `<EnvironmentName>_AuthContext`) and a powershell script (named `.github/DeployTo<EnvironmentType>.ps1`), which defines the deployment functionality. Example:

```powershell
Param([Hashtable] $parameters)

$parameters | ConvertTo-Json -Depth 99 | Out-Host
$tempPath = Join-Path ([System.IO.Path]::GetTempPath()) ([GUID]::NewGuid().ToString())
New-Item -ItemType Directory -Path $tempPath | Out-Null
Copy-AppFilesToFolder -appFiles $parameters.apps -folder $tempPath | Out-Null
Get-ChildItem -Path $tempPath -Filter *.app | Out-Host
$authContext = $parameters.authContext | ConvertFrom-Json
Write-Host "Token Length: $($authContext.Token.Length)"
```

In this example the AuthContext secret is assumed to contain a Token property. Read [this](https://aka.ms/algosettings#customdeployment) for more information.

### Adding custom workflows

If you add new workflows to the `.github/workflows` folder, which is unknown to AL-Go for GitHub, AL-Go will leave them untouched. These workflows need to follow standard GitHub Actions schema (yaml) and can be triggered as any other workflows. Example:

```yaml
name: 'Create Build Tag'

on:
  workflow_run:
    workflows: [' CI/CD','CI/CD']
    types: [completed]
    branches: [ 'main' ]

run-name: "[${{ github.ref_name }}] Create build tag"

permissions: read-all

jobs:
  CreateTag:
    if: github.event.workflow_run.conclusion == 'success'
    runs-on: windows-latest
    steps:
      - name: mystep
        run: |
          Write-Host "Create tag"
```

It is recommended to prefix your workflows with `my`, `our`, your name or your organization name in order to avoid that the workflow suddenly gets overridden by a new workflow in AL-Go for GitHub. The above workflow is a real example from [here](https://github.com/microsoft/BCApps/blob/main/.github/workflows/CreateBuildTag.yaml).

> [!CAUTION]
> This workflow gets triggered when the CI/CD workflow has completed. Note that the name of the CI/CD workflow currently is prefixed with a space, this space will very likely be removed in the future, which is why we specify both names in this example. Obviously this workflow would break if we decide to rename the CI/CD workflow to something different.

### Calling AL-Go workflows from your own workflows

Most AL-Go workflows can be called as [reusable workflows](https://docs.github.com/en/actions/sharing-automations/reusing-workflows) (`workflow_call`) from your own custom workflows. This allows you to orchestrate AL-Go workflows, for example to create a release, publish it and increment the version number in one run, with approval gates in between. The orchestration logic lives in your own workflow, AL-Go only exposes the building blocks.

The following workflows can be called:

- CI/CD
- Create Release
- Create Online Dev. Environment
- Deploy Reference Documentation
- Increment Version Number
- Publish To AppSource (AppSource apps)
- Publish To Environment
- Pull Power Platform changes (Per Tenant Extensions)
- Push Power Platform changes (Per Tenant Extensions)
- Test Current
- Test Next Minor
- Test Next Major
- Troubleshooting
- Update AL-Go System Files

The Pull Request Handler, Copilot PR Review, Copilot PR Review Runner, Create App, Create Test App, Create Performance Test App and Add existing app or test app workflows cannot be called. The Pull Request Handler and the Copilot PR Review workflows depend on the pull request (or workflow run) event that triggered them, and the others are one-time scaffolding operations.

When calling an AL-Go workflow:

- Specify `caller: ${{ github.workflow }}` as input. The input is required and tells the called workflow that it is running as a reusable workflow.
- All other inputs are the same as the inputs of the workflow when triggered manually (`workflow_dispatch`), with the same defaults.
- Specify `secrets: inherit`. AL-Go reads the secrets it needs dynamically.
- Grant the permissions of the called workflow in the calling job. A called workflow can only use the permissions of the calling job (or less). Check the `permissions` of the called workflow file (both the workflow level and the job level permissions).
- Workflow specific settings (like `.github/Test Next Major.settings.json`) and conditional settings with `workflows` still apply to the called workflow.
- Create Release exposes the outputs `releaseId`, `releaseVersion` and `commitish`.

Example:

```yaml
name: 'My Release'

on:
  workflow_dispatch:
    inputs:
      tag:
        description: Tag of this release (ex. 1.0.0)
        required: true

permissions:
  actions: read
  contents: write
  id-token: write
  pull-requests: write

jobs:
  CreateRelease:
    uses: ./.github/workflows/CreateRelease.yaml
    secrets: inherit
    with:
      caller: ${{ github.workflow }}
      name: v${{ inputs.tag }}
      tag: ${{ inputs.tag }}
      releaseType: Release

  PublishToAppSource:
    needs: [ CreateRelease ]
    uses: ./.github/workflows/PublishToAppSource.yaml
    secrets: inherit
    with:
      caller: ${{ github.workflow }}
      appVersion: current

  Approval:
    needs: [ CreateRelease, PublishToAppSource ]
    runs-on: [ ubuntu-latest ]
    # Add required reviewers to this environment to require approval before continuing
    environment: IncrementVersionNumber
    steps:
      - run: echo "Release ${{ needs.CreateRelease.outputs.releaseVersion }} approved"

  IncrementVersionNumber:
    needs: [ CreateRelease, Approval ]
    uses: ./.github/workflows/IncrementVersionNumber.yaml
    secrets: inherit
    with:
      caller: ${{ github.workflow }}
      versionNumber: '+0.1'
      directCommit: true
```

> [!NOTE]
> In a called workflow, the GitHub context (`github.workflow`, `github.event_name`, `github.run_id`, `github.run_number` etc.) belongs to the calling workflow. AL-Go handles this for inputs, workflow specific settings and input validation, but be aware of the following:
>
> - Telemetry, the workflow name used by Run-AlPipeline and the `triggers` condition of [conditional settings](settings.md#conditional-settings) use the name and the event of the calling workflow.
> - Build numbers based on the run number (`appBuild`/`appRevision`) use the run number of the calling workflow.
> - The Finalize step of the called workflow includes the jobs of the calling workflow when determining the conclusion.
> - If you use `${{ github.workflow }}` in [workflowConcurrency](settings.md#workflowConcurrency) for a workflow you call, the concurrency group will be the name of the calling workflow. If the calling workflow uses the same concurrency group, the called workflow can never start (GitHub will cancel it). Use a fixed name in the concurrency group of workflows you call.
> - A called CI/CD workflow always builds all projects (incremental builds are not used). Runs of the calling workflow are not named CI/CD, so they are not used as a baseline for incremental builds, and not found when other workflows or repositories look for the latest successful CI/CD build (for example Publish To Environment with `latest`, or dependencies on this repository using `latestBuild`). Create Release with `buildVersion: latest` is not affected.
> - When the calling workflow is triggered by `workflow_dispatch`, GitHub also adds its inputs to the inputs of the called workflow ([actions/runner#2274](https://github.com/actions/runner/issues/2274)), so they can show up in the workflow information logged by the called workflow. They don't override the inputs of the called workflow: inputs you don't pass in `with` use the defaults of the called workflow.
> - Jobs in CI/CD that download build artifacts from the current run (Deploy, Deliver, Deploy Reference Documentation and Code Analysis Processing) download the artifacts of the entire run of the calling workflow. Deploy, Deliver and Deploy Reference Documentation only use the artifacts built by CI/CD, so artifacts from Test Current, Test Next Minor or Test Next Major in the same run are ignored. Code Analysis Processing (when `trackALAlertsInGitHub` is enabled) includes the error logs of all builds in the run.
> - Call CI/CD at most once per run of your workflow. Both builds would get the same version number (it is calculated from the run of the calling workflow), so their artifacts would get the same names and one of the builds fails when uploading them.

### Adding custom scripts

You can add custom powershell scripts under the .github folder for repository scoped scripts or in the .AL-Go folder for project scoped scripts. Specially named scripts in the .AL-Go folder can override standard functionality in AL-Go for GitHub workflows. A list of these script overrides can be found [here](https://aka.ms/algosettings#scriptoverrides). Scripts under the .github folder can be used in custom workflows instead of using inline scripts inside the workflow.

One example of a script override is the NewBcContainer override used in the System Application project in BCApps (can be found [here](https://github.com/microsoft/BCApps/blob/647efdacac0c0d13d726e14c89180a32cbb55cf2/build/projects/System%20Application/.AL-Go/NewBcContainer.ps1)). This override looks like:

```powershell
Param([Hashtable] $parameters)

$script = Join-Path $PSScriptRoot "../../../scripts/NewBcContainer.ps1" -Resolve
. $script -parameters $parameters
```

Which basically launches a script located in the script folder in the repository for creating the build container needed for building and testing the System Application. That script can be found [here](https://github.com/microsoft/BCApps/blob/647efdacac0c0d13d726e14c89180a32cbb55cf2/build/scripts/NewBcContainer.ps1).

> [!CAUTION]
> Script overrides will almost certainly be broken in the future. The current script overrides is very much tied to the current implementation of the `Run-AlPipeline` function in BcContainerHelper. In the future, we will move this functionality to GitHub actions and no longer depend on BcContainerHelper and Run-AlPipeline. At that time, these script overrides will have to be changed to follow the new implementation.

#### AL-Go hooks

In addition to the BcContainerHelper-based `Run-AlPipeline` script overrides described above, AL-Go for GitHub provides a set of AL-Go hooks that let you plug custom logic into well-known extension points in AL-Go workflows. Hooks are independent of BcContainerHelper and are invoked by the [`RunHook`](https://github.com/microsoft/AL-Go-Actions/tree/main/RunHook) action; they will continue to work after BcContainerHelper is deprecated.

To use one, add a script named `<HookName>.ps1` in your project's `.AL-Go` folder. The script receives a single `[Hashtable] $parameters` argument. The hashtable always contains at least `project` (the project folder, relative to the repository root); additional keys may be added over time or supplied by callers.

```powershell
Param([Hashtable] $parameters)

Write-Host "Running custom logic for project '$($parameters.project)'"
```

The currently supported AL-Go hooks are:

| Hook | Where it runs | Notes |
| :-- | :-- | :-- |
| `BuildInitialize` | Build workflow, immediately after `Read settings` | AL-Go settings are available as environment variables; secrets are not yet read at this point. |

If the script does not exist in `.AL-Go`, the corresponding workflow step is a silent no-op.

> [!WARNING]
> AL-Go hooks are an **experimental** feature. The set of supported hook names, the parameters passed to hook scripts, the location and timing of hook invocations, and the names of the underlying action and helpers may all change in future versions of AL-Go for GitHub. Anything you build on top of this first iteration may break in a later update.

> [!NOTE]
> AL-Go hooks are still a new feature and will be expanded as functionality gets moved out of BcContainerHelper.

### Adding custom jobs

You can also add custom jobs to any of the existing AL-Go for GitHub workflows. Custom jobs can depend on other jobs and other jobs can be made to depend on custom jobs. Custom jobs need to be named `CustomJob<something>`, but can specify another name to be shown in the UI. Example:

```yaml
  CustomJob-CreateBuildTag:
    name: Create Build Tag
    needs: [ Initialization, Build ]
    if: (!cancelled()) && (needs.Build.result == 'success')
    runs-on: [ ubuntu-latest ]
    steps:
      - name: Create Tag
        run: |
          Write-Host "Create Tag"

  PostProcess:
    needs: [ Initialization, Build2, Build1, Build, Deploy, Deliver, DeployALDoc, CustomJob-CreateBuildTag ]
    if: (!cancelled())
    runs-on: [ windows-latest ]
    steps:
      ...
```

Adding a custom job like this, will cause this job to run simultaneously with the deploy and the deliver jobs.

> [!NOTE]
> All custom jobs will be moved to the tail of the yaml file when running Update AL-Go System Files, but dependencies to/from the custom jobs will be maintained.

> [!CAUTION]
> Custom jobs might be broken if the customized AL-Go for GitHub workflow has been refactored and the referenced jobs have been renamed. Therefore, please make sure to review the changes in AL-Go workflows when running Update AL-Go System Files.

### Custom job permissions

If any of your custom jobs require permissions, which exceeds the permissions already assigned in the workflow, then these permissions can be specified directly on the custom job.

## Using custom template repositories

If you have have customizations you want to apply to multiple repositories, you might want to consider using a custom template. A custom template is really just an AL-Go repository (which can be customized), which you use as a template repository for your repositories. This way, you can control your scripts, jobs or steps in a central location, potentially for specific purposes.

> [!NOTE]
> Custom templates can be public or private. If you are using a private custom template repository, AL-Go for GitHub will use the GhTokenWorkflow secret for downloading the template during Update AL-Go System Files and check for updates.

> [!TIP]
> The recommended way to create a new repository based on your custom AL-Go template is to create a new repository based on [AL-Go-PTE](https://github.com/microsoft/AL-Go-PTE) or [AL-Go-AppSource](https://github.com/microsoft/AL-Go-AppSource), create a **GhTokenWorkflow** secret and then run the `Update AL-Go System Files` workflow with your custom template specified.

> [!NOTE]
> If you use the custom template as a GitHub template for creating the repository, by clicking use this template in your custom template - then you need to re-specify the custom Template the first time you run Update `AL-Go System Files` as the repository will be a copy of the template repository and by default point to the template repository of the custom template as it's template repository.

Repositories based on your custom template will notify you that changes are available for your AL-Go System Files when you update the custom template only. You will not be notified when new versions of AL-Go for GitHub is released in every repository - only in the custom template repository.

> [!WARNING]
> You should ensure that your custom template repository is kept up-to-date with the latest changes in AL-Go for GitHub.

> [!TIP]
> You can setup the Update AL-Go System Files workflow to run on a schedule to uptake new releases of AL-Go for GitHub regularly.

## Using custom template files

When updating AL-Go for GitHub, only specific system files from the template repository are synced to your end repository by default. Files such as `README.md`, `.gitignore`, and other documentation or non-system files are not updated by AL-Go for GitHub. By default, AL-Go syncs workflow files in `.github/workflows`, PowerShell scripts in `.github` and `.AL-Go`, and configuration files required for AL-Go operations. When using custom template repositories, you may need to add additional files related to AL-Go for GitHub, such as script overrides, complementary workflows, or centrally managed files not part of the official AL-Go templates.

In order to instruct AL-Go which files to look for at the template repository, you need to define the `customALGoFiles` setting. The setting is an object that can contain two properties: `filesToInclude` and `filesToExclude`.

`filesToInclude`, as the name suggests, is an array of file configurations that will instruct AL-Go which files to include (create/update). Every item in the array may contain the following properties:

- `sourceFolder`: A literal path to a folder, relative to the template, where to look for files. If not specified the root folder is implied. Wildcards are not supported; characters such as `[` and `]` are treated literally. _Example_: `src/scripts`.
- `filter`: A string to use for filtering in the specified source path. It can contain `*` and `?` wildcards. _Example_: `*.ps1` or `fileToUpdate.ps1`.
- `destinationFolder`: A path to a folder, relative to repository that is being updated, where the files should be placed. If not specified, defaults to the same as the source file folder. _Example_: `src/templateScripts`.
- `perProject`: A boolean that indicates whether the matched files should be propagated for all available AL-Go projects. In that case, `destinationFolder` is relative to the project folder. _Example_: `.AL-Go/scripts`.
- `destinationName`: The filename to use at the destination. If specified, overrides the source filename, allowing the file to be renamed when copied. Should be used together with a `filter` that matches a single file. _Example_: `customScript.ps1`.

> [!NOTE]
> `filesToInclude` is used to define all the template files that will be used by AL-Go for GitHub. If a template file is not matched, it will be ignored. Files propagated by an earlier configuration are not automatically removed when they are no longer matched. For example, changing `destinationName` creates or updates the new filename but leaves the old filename in the consumer repository; remove the old file manually if it is no longer needed.

If multiple include rules target the same destination file, only the first eligible source is used. Custom template matches are considered before original template matches; within each template, default AL-Go file rules precede `customALGoFiles.filesToInclude` rules. A later rule with the same destination does not override the earlier one, including when `destinationName` creates the collision.

When using a custom template repository, `filesToInclude` also resolves files from the **original** AL-Go template (i.e. the official [AL-Go-PTE](https://github.com/microsoft/AL-Go-PTE) or [AL-Go-AppSource](https://github.com/microsoft/AL-Go-AppSource) template). This means files present in the official AL-Go template that are not overridden by your custom template are still propagated to consumer repositories. When a file exists in both the original template and your custom template, how the file's **content** is resolved depends on the file's type:

- **Workflow files** (`.github/workflows/*.yaml`/`*.yml`): the content is based on the original template's file, with customizations from your custom template's copy (see [Adding custom jobs](#adding-custom-jobs)) re-applied on top.
- **Settings files**: if the destination file already exists, its settings are preserved and only its `$schema` is updated from the original template. If it does not exist, the original template's settings are used. Current custom template repository settings are also read when updating workflows.
- **All other files** (e.g. PowerShell scripts, `.copy.md`, `.agent.md`): the original template's file content is used as-is; changes made to that same file in your custom template are not applied in this case.

The following table summarizes how `filesToInclude` resolves files when a custom template is in use:

| File is present in original template | File is present in custom template | File is matched by `filesToInclude` | Result |
|---|---|---|---|
| Yes | No | Yes | File from **original template** is propagated |
| No | Yes | Yes | File from **custom template** is propagated |
| Yes | Yes | Yes | File from **original template** is propagated; for Workflow files, customizations from the **custom template** are also applied |
| Yes/No | Yes/No | No | File is **ignored** |

`filesToExclude` is an array of file configurations that will instruct AL-Go which files to exclude (remove) from `filesToInclude`. Every item in the array may contain the following properties:

- `sourceFolder`: A path to a folder, relative to the template, where to look for files. If not specified the root folder is implied. _Example_: `src/scripts`.
- `filter`: A string to use for filtering in the specified source path. It can contain `*` and `?` wildcards. _Example_: `notRelevantScript.ps1` or `*-internal.ps1`

> [!NOTE] `filesToExclude` is an array of file configurations already included in `filesToInclude`. These files are specifically marked to be excluded from the update process.
> Exclusions match source files, not destination filenames. If another included source targets the same destination, it is updated from that source instead of being removed. Exclusion rules can only match files still present in the custom or original template; removing a file from both templates does not make an existing consumer copy eligible for automatic removal.

> [!TIP]
> When using a custom template repository, you can use `filesToExclude` in the custom template's settings to prevent files from the original AL-Go template from being propagated to consumer repos. For example, if the original template includes a workflow you don't want in your consumer repos, adding it to `filesToExclude` in your custom template's settings will remove it during the next update, provided no other included source targets the same destination.

The following table summarizes how AL-Go for GitHub manages file updates and exclusions when using custom template files. Say, there is a file (e.g. `file.ps1`) in the template repository.

| File is present in end repo | File is matched by `filesToInclude` | File is matched by `filesToExclude` | Result |
|---|---|---|---|
| Yes/No | Yes | No | The file is **updated/created** in the end repo |
| Yes | Yes | Yes | The file is **removed** from the end repo if no other included source targets the same destination; otherwise that source updates it |
| Yes | No | Yes | The file is **_not_** removed as it was not matched as update |
| No | Yes/No | Yes | The file is **_not_ created** in the end repo, as it's matched for exclusion |

For safety, files managed by Update AL-Go System Files must not use paths redirected through symlinks or junctions. Such paths cause update checks and updates to fail with an error.

### Examples of using custom template files

Below are examples of how to use the `filesToInclude` and `filesToExclude` settings in your AL-Go configuration.

#### Example 1: Updating specific scripts for all projects

```json
"customALGoFiles": {
  "filesToInclude": [
    {
      "sourceFolder": ".github/customScripts",
      "filter": "*.ps1",
      "destinationFolder": ".AL-Go/scripts",
      "perProject": true
    }
  ]
}
```

This configuration will copy all PowerShell scripts from `.github/customScripts` in your template repository to the `.AL-Go/scripts` folder in each project of your target repository.

#### Example 2: Excluding a specific script from updates

```json
"customALGoFiles": {
  "filesToInclude": [
    {
      "sourceFolder": ".github/customScripts",
      "filter": "*.ps1",
      "destinationFolder": ".AL-Go/scripts",
      "perProject": true
    }
  ],
  "filesToExclude": [
    {
      "sourceFolder": ".github/customScripts",
      "filter": "DoNotPropagate.ps1"
    }
  ]
}
```

This will update all `.ps1` scripts except `DoNotPropagate.ps1`, which will be excluded from the update process.

#### Example 3: Updating workflow files and excluding one

```json
"customALGoFiles": {
  "filesToInclude": [],
  "filesToExclude": [
    {
      "sourceFolder": ".github/workflows",
      "filter": "experimental-workflow.yaml"
    }
  ]
}
```

All workflow YAML files will be updated except `experimental-workflow.yaml`, which will be removed from the target repository if present.
Note that AL-Go for GitHub already syncs all workflow files under `.github/workflows` by default, so you don't need to specify `filesToInclude`; however, any files matched by `filesToExclude` will be excluded from this default sync.

#### Example 4: Multiple update and exclude rules

```json
"customALGoFiles": {
  "filesToInclude": [
    {
      "sourceFolder": "shared/config",
      "filter": "*.json",
      "destinationFolder": "config"
    },
    {
      "sourceFolder": ".github/scripts",
      "filter": "*.ps1",
      "destinationFolder": ".github/scripts"
    }
  ],
  "filesToExclude": [
    {
      "sourceFolder": "shared/config",
      "filter": "legacy-config.json"
    }
  ]
}
```

This configuration updates all JSON files from `shared/config` and all PowerShell scripts from `.github/scripts`, but excludes `legacy-config.json` from being updated or created.

These examples demonstrate how you can fine-tune which files are propagated from your template repository and which are excluded, giving you granular control over your AL-Go customization process.

## Forking AL-Go for GitHub and making your "own" **public** version

Using a fork of AL-Go for GitHub to have your "own" public version of AL-Go for GitHub gives you the maximum customization capabilities. It does however also come with the most work.

> [!NOTE]
> When customizing AL-Go for GitHub using a fork, your customizations are public and will be visible to everyone. For more information, [read this](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/working-with-forks/about-permissions-and-visibility-of-forks).

There are two ways of forking AL-Go for GitHub. You can fork the main [AL-Go for GitHub](https://github.com/microsoft/AL-Go) repository and develop AL-Go for GitHub like we do in Microsoft, or you can fork the template repositories [AL-Go PTE](https://github.com/microsoft/AL-Go-PTE) and/or [AL-Go-AppSource](https://github.com/microsoft/AL-Go-AppSource).

While we don't recommend forking the template repositories, we realize that it is possible for simple changes to the templates. You can fork the template repositories and make the changes directly in your fork. Note that we do not accept any pull requests to the template repositories as they are deployed from the main AL-Go repository. We do not actually develop anything in the template repositories ourself. In the template repositories you will find a branch for every version of AL-Go we have shipped. The main branch is the latest version and the preview branch is the next version. You can customize the preview branch and/or the main branch and then use your fork as the template repository when running Update AL-Go System Files from your app repositories.

> [!TIP]
> When forking the template repositories, you should include all branches in order to be able to use either the latest version of AL-Go or the preview version of AL-Go.

When forking the main [AL-Go for GitHub](https://github.com/microsoft/AL-Go) repository, you are basically developing AL-Go in the same way as we are doing in Microsoft. Please follow the guidelines [here](Contribute.md) on how to develop. This gives you maximum customization capabilities, but if your changes are not being contributed to AL-Go, then you will have to merge our changes all the time.

> [!CAUTION]
> We strongly suggest that you keep your changes to a minimum and that you keep your fork up-to-date with the latest changes of AL-Go for GitHub at all time.

______________________________________________________________________

[back](../README.md)
