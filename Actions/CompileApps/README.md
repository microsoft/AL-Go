# Compile apps from workspace

Compile AL apps by using workspace compilation from the ALTool

With `failOn: newWarning`, quoted diagnostic paths inside the repository are compared
relative to the checkout root recorded in each build output, so changing runners
does not introduce warnings. Different relative paths, diagnostic codes, and message
text still count as changes.

Historical build artifacts do not record the repository root. Until the baseline
has been rebuilt with this version of AL-Go, path comparison remains unchanged and
AL-Go emits a warning about the missing metadata. Per-app compiler paths are not
used to guess the historical repository root.

## INPUT

### ENV variables

| Name | Description |
| :-- | :-- |
| Settings | env.Settings must be set by a prior call to the ReadSettings Action |
| Secrets | env.Secrets with secrets needed for appDependencyProbingPaths authentication must be read by a prior call to the ReadSecrets Action |

### Parameters

| Name | Required | Description | Default value |
| :-- | :-: | :-- | :-- |
| shell | | The shell (powershell or pwsh) in which the PowerShell script should run | powershell |
| token | | The GitHub token running the action | github.token |
| artifact | | ArtifactUrl to use for the build (optional) | '' |
| project | | Project folder | '.' |
| buildMode | | Specifies a mode to use for the build steps | Default |
| dependencyAppsJson | | Path to a JSON file containing a list of dependency apps | '' |
| dependencyTestAppsJson | | Path to a JSON file containing a list of dependency test apps | '' |
| baselineWorkflowRunId | | RunId of the baseline workflow run | '' |
| baselineWorkflowSHA | | SHA of the baseline workflow run | '' |
| previousAppsPath | | Path to folder containing previous release apps for AppSourceCop baseline | '' |

## OUTPUT

None
