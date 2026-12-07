<#
.SYNOPSIS
    Executes tests with AlTool and produces JUnit XML compatible with AL-Go AnalyzeTests.

.DESCRIPTION
    This is the default RunTests executor when no RunTestsInBcContainer override is supplied.
    BcContainerHelper provides app metadata, container configuration, company discovery, and test
    enumeration. AlTool runs each app's enabled methods as one batch and writes the outcomes as JUnit.
#>

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot '..\AL-Go-Helper.ps1' -Resolve)
Import-Module (Join-Path $PSScriptRoot '..\.Modules\AlToolHelper.psm1' -Resolve) -DisableNameChecking -Force

$alToolResponseFileThreshold = 24000

<#
.SYNOPSIS
    Resolves the on-prem connection settings (server URL, instance, dev-service port) for a container.
.DESCRIPTION
    Reads the container server configuration required by AlTool and falls back to conventional
    defaults when it is unavailable.
.PARAMETER ContainerName
    The name of the build container.
.OUTPUTS
    [hashtable] @{ Server; ServerInstance; Port }
#>
function Get-AlToolConnection {
    param(
        [Parameter(Mandatory = $true)][string] $ContainerName
    )

    $server = "http://$ContainerName"
    $instance = "BC"
    $port = 7049

    try {
        $config = Get-BcContainerServerConfiguration -ContainerName $ContainerName
        if ($config) {
            if ($config.ServerInstance) { $instance = "$($config.ServerInstance)" }
            if ($config.DeveloperServicesPort) { $port = [int]$config.DeveloperServicesPort }
        }
    }
    catch {
        Write-Host "WARNING: Could not read server configuration for '$ContainerName' ($($_.Exception.Message)). Falling back to $server/${instance}:$port."
    }

    return @{ Server = $server; ServerInstance = $instance; Port = $port }
}

<#
.SYNOPSIS
    Resolves the company `al runtests` should target.
.DESCRIPTION
    Uses an explicitly requested company or selects a container company, preferring an evaluation
    company.
.PARAMETER ContainerName
    The name of the build container.
.PARAMETER Tenant
    The tenant to connect to.
.PARAMETER CompanyName
    The company name requested by the caller (optional).
.OUTPUTS
    [string] Company name, or empty string if none could be resolved.
#>
function Get-AlToolCompany {
    param(
        [Parameter(Mandatory = $true)][string] $ContainerName,
        [Parameter(Mandatory = $true)][string] $Tenant,
        [string] $CompanyName = ""
    )

    if (-not [string]::IsNullOrWhiteSpace($CompanyName)) {
        return $CompanyName
    }

    try {
        $companies = @(Get-CompanyInBcContainer -containerName $ContainerName -tenant $Tenant)
        if ($companies.Count -gt 0) {
            $preferred = $companies | Where-Object { $_.evaluationCompany -eq $true } | Select-Object -First 1
            $company = if ($preferred) { $preferred.companyName } else { $companies[0].companyName }
            return "$company"
        }
    }
    catch {
        Write-Host "WARNING: Could not enumerate companies for '$ContainerName' ($($_.Exception.Message))."
    }
    return ""
}

<#
.SYNOPSIS
    Builds case-insensitive disabled-method and disabled-codeunit lookups.
.DESCRIPTION
    A `*` method disables the complete codeunit instead of a method named `*`.
.PARAMETER DisabledTests
    Array of disabled-test hashtables.
.OUTPUTS
    [hashtable] @{ Methods = <set of "<codeunitname>::<method>">; Codeunits = <set of "<codeunitname>"> }
#>
function Get-DisabledTestKeySet {
    param(
        [AllowEmptyCollection()][hashtable[]] $DisabledTests = @()
    )

    $methodSet = @{}
    $codeunitSet = @{}
    foreach ($entry in $DisabledTests) {
        if (-not $entry) { continue }
        $cuName = "$($entry['codeunitName'])".ToLowerInvariant()
        $methods = @()
        if ($entry.ContainsKey('method') -and $entry['method']) { $methods = @($entry['method']) }
        foreach ($m in $methods) {
            if ("$m" -eq '*') {
                $codeunitSet[$cuName] = $true
            }
            else {
                $methodSet["$cuName::$("$m".ToLowerInvariant())"] = $true
            }
        }
    }
    return @{ Methods = $methodSet; Codeunits = $codeunitSet }
}

<#
.SYNOPSIS
    Enumerates enabled test methods for an app in the container.
.DESCRIPTION
    Removes configured disabled methods and codeunits before AlTool execution.
.PARAMETER ContainerName
    Container whose tests are enumerated.
.PARAMETER Credential
    Credential used to access the container.
.PARAMETER ExtensionId
    App ID whose test codeunits are enumerated.
.PARAMETER Tenant
    Tenant used for test enumeration.
.PARAMETER TestType
    Optional platform test type. Supported values are UnitTest, IntegrationTest, and Uncategorized.
    Blank enumerates all test types.
.PARAMETER DisabledTests
    Hashtable entries describing test methods or codeunits excluded from the run.
.OUTPUTS
    [object[]] Codeunit objects with .Id, .Name, .Tests (enabled method name array).
#>
function Get-AlToolTestCodeunits {
    param(
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string] $ContainerName,
        [Parameter(Mandatory = $true)][System.Management.Automation.PSCredential] $Credential,
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string] $ExtensionId,
        [string] $Tenant = "default",
        [string] $TestType = "",
        [AllowEmptyCollection()][hashtable[]] $DisabledTests = @()
    )

    $getTestsParams = @{
        containerName = $ContainerName
        tenant        = $Tenant
        credential    = $Credential
        extensionId   = $ExtensionId
        ignoreGroups  = $true
    }

    if (-not [string]::IsNullOrWhiteSpace($TestType)) {
        $supportedTestTypes = @("UnitTest", "IntegrationTest", "Uncategorized")
        $matchingTestType = @($supportedTestTypes | Where-Object { $_ -eq $TestType })
        if ($matchingTestType.Count -eq 0) {
            throw "Unsupported testType '$TestType' for the built-in AlTool runner. Supported values are UnitTest, IntegrationTest, Uncategorized, or blank."
        }
        $getTestsParams["testType"] = $matchingTestType[0]
    }

    $codeunits = @(Get-TestsFromBcContainer @getTestsParams | ForEach-Object { $_ })

    $disabledMethods = @{}
    $disabledCodeunits = @{}
    if ($DisabledTests.Count -gt 0) {
        $lookup = Get-DisabledTestKeySet -DisabledTests $DisabledTests
        $disabledMethods = $lookup.Methods
        $disabledCodeunits = $lookup.Codeunits
    }

    $result = @()
    $disabledCount = 0
    foreach ($cu in $codeunits) {
        $cuNameLower = "$($cu.Name)".ToLowerInvariant()
        $methods = @($cu.Tests | ForEach-Object { "$_" })

        if ($disabledCodeunits.ContainsKey($cuNameLower)) {
            $disabledCount += $methods.Count
            continue
        }

        if ($disabledMethods.Count -gt 0) {
            $enabled = @($methods | Where-Object { -not $disabledMethods.ContainsKey("$cuNameLower::$("$_".ToLowerInvariant())") })
            $disabledCount += ($methods.Count - $enabled.Count)
            $methods = $enabled
        }
        if ($methods.Count -gt 0) {
            $result += [PSCustomObject]@{ Id = $cu.Id; Name = $cu.Name; Tests = $methods }
        }
    }

    if ($disabledCount -gt 0) {
        Write-Host "Excluded $disabledCount disabled test method(s) from altool enumeration."
    }
    return @($result)
}

<#
.SYNOPSIS
    Parses an AlTool test-groups ToolResponse into result occurrences.
.DESCRIPTION
    Parses every structurally valid result occurrence from the default ToolResponse JSON contract.
    A CLI or input failure before ToolResponse serialization has empty OutputLines; its diagnostics
    are emitted on stderr by the native command.
.PARAMETER OutputLines
    The complete structured stdout from `al runtests --testgroups`.
.OUTPUTS
    [hashtable] containing the parsed envelope state, result occurrences, and message.
.EXAMPLE
    $outputLines = @'
    {
      "succeeded": true,
      "message": "Test run completed.",
      "data": {
        "success": true,
        "results": [
          { "codeunitId": 130001, "methodName": "TestOne[Case A]", "status": "passed", "output": "", "durationMs": 12 }
        ]
      },
      "nextSteps": [],
      "warnings": []
    }
    '@
    ConvertFrom-AlTestGroupsOutput -OutputLines $outputLines
.EXAMPLE
    $outputLines = @'
    {
      "succeeded": false,
      "message": "One or more tests failed.",
      "data": {
        "success": false,
        "results": [
          { "codeunitId": 130001, "methodName": "TestOne", "status": "failed", "output": "Assertion failed.\nAL Callstack:\nTestOne line 10", "durationMs": 25 }
        ]
      },
      "nextSteps": [],
      "errorDetails": {
        "code": "TestRunFailed",
        "description": "One or more tests failed.",
        "possibleCauses": [],
        "suggestedActions": ["Review the failed test output."],
        "alternatives": [],
        "missingPrerequisites": [],
        "diagnosticHints": ["Inspect the AL callstack."],
        "retryable": false
      },
      "warnings": []
    }
    '@
    ConvertFrom-AlTestGroupsOutput -OutputLines $outputLines
.EXAMPLE
    $outputLines = @'
    {
      "succeeded": false,
      "message": "The server connection is not configured.",
      "nextSteps": ["Configure the Business Central server connection."],
      "errorDetails": {
        "code": "ConnectionConfigurationMissing",
        "description": "No server connection configuration was found.",
        "possibleCauses": ["The project configuration is incomplete."],
        "suggestedActions": ["Add the missing server settings."],
        "alternatives": [],
        "missingPrerequisites": ["Business Central server connection"],
        "diagnosticHints": ["Verify the project launch configuration."],
        "retryable": false
      },
      "warnings": ["No test run was started."]
    }
    '@
    ConvertFrom-AlTestGroupsOutput -OutputLines $outputLines
#>
function ConvertFrom-AlTestGroupsOutput {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]] $OutputLines
    )

    $json = ($OutputLines -join [Environment]::NewLine).Trim()
    try {
        $toolResponse = ConvertTo-HashTable -object ($json | ConvertFrom-Json) -recurse
    }
    catch {
        throw "The structured stdout could not be parsed as JSON: $($_.Exception.Message)"
    }

    if (-not $toolResponse.ContainsKey("succeeded") -or $toolResponse.succeeded -isnot [bool]) {
        throw "The structured response does not contain a valid Boolean ToolResponse succeeded value."
    }

    $responseMessage = ""
    if ($toolResponse.ContainsKey("message") -and $toolResponse.message -is [string]) {
        $responseMessage = "$($toolResponse.message)".Trim()
    }

    $entries = @()
    $hasResults = $false
    $coverage = $null
    if ($toolResponse.ContainsKey("data") -and $null -ne $toolResponse.data) {
        if ($toolResponse.data -isnot [hashtable]) {
            throw "The structured response contains an invalid ToolResponse data object."
        }
        if ($toolResponse.data.ContainsKey("results")) {
            if ($toolResponse.data.results -isnot [array]) {
                throw "The structured response contains a ToolResponse data.results value that is not an array."
            }
            $entries = @($toolResponse.data.results)
            $hasResults = $true
        }
        if ($toolResponse.data.ContainsKey("coverage") -and $null -ne $toolResponse.data.coverage) {
            if ($toolResponse.data.coverage -isnot [hashtable]) {
                throw "The structured response contains an invalid ToolResponse data.coverage object."
            }
            $coverageData = $toolResponse.data.coverage
            foreach ($requiredProperty in @("diagnostics", "isComplete")) {
                if (-not $coverageData.ContainsKey($requiredProperty)) {
                    throw "The structured response coverage object is missing '$requiredProperty'."
                }
            }
            if ($coverageData.diagnostics -isnot [array] -or $coverageData.isComplete -isnot [bool]) {
                throw "The structured response contains invalid coverage diagnostics or isComplete values."
            }

            $coverage = @{
                Diagnostics = @($coverageData.diagnostics)
                IsComplete  = [bool] $coverageData.isComplete
            }
        }
    }
    if ($toolResponse.succeeded -and -not $hasResults) {
        throw "The successful structured response does not contain a ToolResponse data.results array."
    }

    $results = @{}
    foreach ($entry in $entries) {
        [int] $codeunitId = $entry.codeunitId
        $methodName = "$($entry.methodName)"
        $status = "$($entry.status)"
        $outcome = switch ($status.ToLowerInvariant()) {
            "passed" { "Pass" }
            "failed" { "Fail" }
            "skipped" { "Skip" }
            default { $null }
        }
        if (-not $outcome) {
            throw "Result $codeunitId/$methodName has unknown status '$status'."
        }

        [long] $durationMs = $entry.durationMs
        $message = ""
        $diagnosticText = ""
        if ($outcome -eq "Fail") {
            $diagnosticText = "$($entry.output)"
            $message = "Test failed"
        }

        $codeunitKey = "$codeunitId"
        if (-not $results.ContainsKey($codeunitKey)) {
            $results[$codeunitKey] = @()
        }
        $results[$codeunitKey] += @{
            MethodName = $methodName
            Outcome    = $outcome
            Ms         = $durationMs
            Message    = $message
            Stacktrace = $diagnosticText
        }
    }

    return @{
        Results   = $results
        Succeeded = $toolResponse.succeeded
        Message   = $responseMessage
        Coverage  = $coverage
        Warnings  = if ($toolResponse.ContainsKey("warnings")) { @($toolResponse.warnings) } else { @() }
    }
}

<#
.SYNOPSIS
    Creates an AlTool test-groups input file.
.DESCRIPTION
    Writes the JSON file required by `al runtests --testgroups`, containing each codeunit and its
    enabled test methods.
.PARAMETER Codeunits
    Codeunits with Id and Tests properties to serialize.
.OUTPUTS
    [string] Path to the temporary JSON file.
.EXAMPLE
    $codeunits = @([pscustomobject]@{ Id = "130001"; Tests = @("TestOne", "TestTwo") })
    New-AlTestGroupsFile -Codeunits $codeunits

    # Generated JSON:
    # [{ "codeunitId": 130001, "testMethods": ["TestOne", "TestTwo"] }]
#>
function New-AlTestGroupsFile {
    param(
        [Parameter(Mandatory = $true)][object[]] $Codeunits
    )

    $groups = @()
    foreach ($codeunit in $Codeunits) {
        $codeunitIdText = "$($codeunit.Id)"
        [int] $codeunitId = 0
        if ([string]::IsNullOrWhiteSpace($codeunitIdText) -or
            -not [int]::TryParse(
                $codeunitIdText,
                [System.Globalization.NumberStyles]::Integer,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [ref] $codeunitId
            )) {
            throw "Test codeunit ID '$codeunitIdText' must be a valid Int32 value."
        }

        $methods = @($codeunit.Tests | ForEach-Object { "$_" })
        $groups += [ordered]@{
            codeunitId  = $codeunitId
            testMethods = [string[]] $methods
        }
    }

    $testGroupsFile = Join-Path ([System.IO.Path]::GetTempPath()) "altool-testgroups-$([Guid]::NewGuid().ToString('N')).json"
    ConvertTo-Json -InputObject @($groups) -Depth 5 -Compress |
        Set-Content -LiteralPath $testGroupsFile -Encoding UTF8
    return $testGroupsFile
}

function Initialize-AlToolCoverageOutput {
    <#
    .SYNOPSIS
        Prepares an empty output directory for one AlTool coverage run.
    .PARAMETER CoverageOutputPath
        Directory where AlTool writes fixed-name coverage artifacts.
    .PARAMETER CoverageFormats
        Coverage formats expected from the run.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $CoverageOutputPath,
        [ValidateSet("bc-json", "cobertura")][string[]] $CoverageFormats
    )

    if ("bc-json" -notin $CoverageFormats) {
        throw "The bc-json coverage format is required when a coverage output path is supplied."
    }
    New-Item -Path $CoverageOutputPath -ItemType Directory -Force | Out-Null
    foreach ($coverageFileName in @("coverage.bc.json", "coverage.cobertura.xml")) {
        Remove-Item -LiteralPath (Join-Path $CoverageOutputPath $coverageFileName) `
            -Force -ErrorAction SilentlyContinue
    }
}

function Write-EmptyAlToolCoverageArtifacts {
    <#
    .SYNOPSIS
        Writes valid empty coverage artifacts for a run with no enabled tests.
    .PARAMETER CoverageOutputPath
        Directory where the empty coverage artifacts are written.
    .PARAMETER CoverageFormats
        Coverage formats to create.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $CoverageOutputPath,
        [ValidateSet("bc-json", "cobertura")][string[]] $CoverageFormats
    )

    Initialize-AlToolCoverageOutput -CoverageOutputPath $CoverageOutputPath `
        -CoverageFormats $CoverageFormats

    [ordered]@{
        schemaVersion = "1.0"
        coverageMode = "line"
        complete = $true
        diagnostics = @()
        sources = @()
        tests = @()
        procedureEdges = @()
        methods = @()
        lines = @()
    } | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath (Join-Path $CoverageOutputPath "coverage.bc.json") -Encoding UTF8

    if ("cobertura" -in $CoverageFormats) {
        $xml = New-Object System.Xml.XmlDocument
        [void]$xml.AppendChild($xml.CreateXmlDeclaration("1.0", "UTF-8", $null))
        $coverage = $xml.CreateElement("coverage")
        $coverageAttributes = [ordered]@{
            "line-rate" = "1"
            "branch-rate" = "1"
            "lines-covered" = "0"
            "lines-valid" = "0"
            "branches-covered" = "0"
            "branches-valid" = "0"
            "complexity" = "0"
            "version" = "altool-empty"
            "timestamp" = "0"
        }
        foreach ($attribute in $coverageAttributes.GetEnumerator()) {
            $coverage.SetAttribute($attribute.Key, $attribute.Value)
        }
        [void]$coverage.AppendChild($xml.CreateElement("sources"))
        [void]$coverage.AppendChild($xml.CreateElement("packages"))
        [void]$xml.AppendChild($coverage)
        $xml.Save((Join-Path $CoverageOutputPath "coverage.cobertura.xml"))
    }
}

function ConvertTo-AlToolResponseFileArgument {
    <#
    .SYNOPSIS
        Escapes one native argument for an AlTool response file.
    .PARAMETER Argument
        Argument value to escape.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string] $Argument
    )

    if ($Argument.Length -gt 0 -and $Argument -notmatch '[\s"]') {
        return $Argument
    }

    $builder = [System.Text.StringBuilder]::new()
    [void] $builder.Append([char]34)
    $backslashCount = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq [char]92) {
            $backslashCount++
            continue
        }

        if ($character -eq [char]34) {
            [void] $builder.Append([char]92, (($backslashCount * 2) + 1))
            [void] $builder.Append([char]34)
        }
        else {
            if ($backslashCount -gt 0) {
                [void] $builder.Append([char]92, $backslashCount)
            }
            [void] $builder.Append($character)
        }
        $backslashCount = 0
    }

    if ($backslashCount -gt 0) {
        [void] $builder.Append([char]92, ($backslashCount * 2))
    }
    [void] $builder.Append([char]34)
    return $builder.ToString()
}

function New-AlToolResponseFile {
    <#
    .SYNOPSIS
        Writes AlTool arguments to a temporary UTF-8 response file.
    .PARAMETER ArgumentList
        Native AlTool arguments to write in order.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string[]] $ArgumentList
    )

    $responseFilePath = Join-Path ([System.IO.Path]::GetTempPath()) "altool-arguments-$([Guid]::NewGuid().ToString('N')).rsp"
    $responseFileLines = @($ArgumentList | ForEach-Object {
            ConvertTo-AlToolResponseFileArgument -Argument "$_"
        })
    [System.IO.File]::WriteAllLines(
        $responseFilePath,
        [string[]] $responseFileLines,
        [System.Text.UTF8Encoding]::new($false)
    )
    return $responseFilePath
}

<#
.SYNOPSIS
    Runs all enabled test groups for one app through one AlTool connection.
.DESCRIPTION
    Valid structured results are returned for JUnit generation. Invalid structured output terminates
    as one protocol failure.
.PARAMETER AlToolPath
    Full path to the AlTool executable.
.PARAMETER Codeunits
    Enabled test codeunits and methods for the current test app.
.PARAMETER Company
    Business Central company in which to run tests.
.PARAMETER Tenant
    Business Central tenant for the test connection.
.PARAMETER Connection
    Authenticated server connection details.
.PARAMETER CoverageOutputPath
    Optional unique directory for coverage artifacts from this test app.
.PARAMETER CoverageFormats
    Coverage formats to request when coverage is enabled.
.PARAMETER CoverageSourceRoots
    Source directories used by AlTool to resolve repository coverage.
.PARAMETER CoverageAppPaths
    Optional application package paths for AlTool versions that support package attribution.
#>
function Invoke-AlRunTestsBatch {
    param(
        [Parameter(Mandatory = $true)][string] $AlToolPath,
        [Parameter(Mandatory = $true)][object[]] $Codeunits,
        [Parameter(Mandatory = $true)][string] $Company,
        [Parameter(Mandatory = $true)][string] $Tenant,
        [Parameter(Mandatory = $true)][hashtable] $Connection,
        [string] $CoverageOutputPath = "",
        [ValidateSet("bc-json", "cobertura")][string[]] $CoverageFormats = @(),
        [string[]] $CoverageSourceRoots = @(),
        [string[]] $CoverageAppPaths = @()
    )

    $testGroupsFile = New-AlTestGroupsFile -Codeunits $Codeunits
    $responseFilePath = ""
    try {
        $alArgs = @(
            'runtests',
            '--testgroups', $testGroupsFile,
            '--company', $Company,
            '--server', $Connection.Server,
            '--serverinstance', $Connection.ServerInstance,
            '--port', "$($Connection.Port)",
            '--environmenttype', 'OnPrem',
            '--authentication', 'UserPassword',
            '--tenant', $Tenant
        )

        if (-not [string]::IsNullOrWhiteSpace($CoverageOutputPath)) {
            Initialize-AlToolCoverageOutput -CoverageOutputPath $CoverageOutputPath `
                -CoverageFormats $CoverageFormats
            $alArgs += @(
                '--coverage', 'line',
                '--coverage-scope', 'sources',
                '--coverage-output', $CoverageOutputPath
            )
            foreach ($coverageFormat in $CoverageFormats) {
                $alArgs += @('--coverage-format', $coverageFormat)
            }
            foreach ($sourceRoot in $CoverageSourceRoots) {
                $alArgs += @('--coverage-source-root', $sourceRoot)
            }
            $coverageAppPathsSeen = [System.Collections.Generic.HashSet[string]]::new(
                [System.StringComparer]::OrdinalIgnoreCase
            )
            foreach ($coverageAppPath in $CoverageAppPaths) {
                if ([string]::IsNullOrWhiteSpace($coverageAppPath)) {
                    continue
                }
                $fullCoverageAppPath = [System.IO.Path]::GetFullPath($coverageAppPath)
                if (-not (Test-Path -LiteralPath $fullCoverageAppPath -PathType Leaf)) {
                    throw "Code coverage app package '$fullCoverageAppPath' does not exist."
                }
                if ($coverageAppPathsSeen.Add($fullCoverageAppPath)) {
                    $alArgs += @('--coverage-app', $fullCoverageAppPath)
                }
            }
        }

        $nativeArgumentList = @($alArgs)
        $estimatedCommandLength = $AlToolPath.Length + 1 + (($alArgs | ForEach-Object {
                    "$_".Length + 3
                } | Measure-Object -Sum).Sum)
        if ($estimatedCommandLength -gt $alToolResponseFileThreshold) {
            $responseFilePath = New-AlToolResponseFile -ArgumentList $alArgs
            $nativeArgumentList = @("@$responseFilePath")
            OutputDebug -message "Using an AlTool response file for $($alArgs.Count) arguments."
        }

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $nativeResult = Invoke-AlNativeCommand -FilePath $AlToolPath -ArgumentList $nativeArgumentList
        $sw.Stop()
        $standardOutputText = ($nativeResult.StandardOutput -join [Environment]::NewLine).Trim()
        $standardErrorText = ($nativeResult.StandardError -join [Environment]::NewLine).Trim()
        if (-not [string]::IsNullOrWhiteSpace($standardErrorText)) {
            OutputDebug -message "al runtests stderr:$([Environment]::NewLine)$standardErrorText"
        }

        if ($nativeResult.ExitCode -notin @(0, 1)) {
            $details = @("al runtests exited with unexpected code $($nativeResult.ExitCode).")
            if (-not [string]::IsNullOrWhiteSpace($standardErrorText)) {
                $details += "stderr: $standardErrorText"
            }
            if (-not [string]::IsNullOrWhiteSpace($standardOutputText)) {
                $details += "stdout: $standardOutputText"
            }
            throw "AlTool process failure. $($details -join [Environment]::NewLine)"
        }

        if ([string]::IsNullOrWhiteSpace($standardOutputText)) {
            if (-not [string]::IsNullOrWhiteSpace($standardErrorText)) {
                throw "al runtests failed: $standardErrorText (exit code $($nativeResult.ExitCode))."
            }
            throw "al runtests returned no structured stdout or stderr (exit code $($nativeResult.ExitCode))."
        }

        try {
            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($nativeResult.StandardOutput)
        }
        catch {
            $details = @($_.Exception.Message, "stdout: $standardOutputText")
            if (-not [string]::IsNullOrWhiteSpace($standardErrorText)) {
                $details += "stderr: $standardErrorText"
            }
            throw "AlTool protocol failure. $($details -join [Environment]::NewLine)"
        }

        $coverageError = ""
        if (-not [string]::IsNullOrWhiteSpace($CoverageOutputPath)) {
            if ($null -eq $parsed.Coverage) {
                $coverageError = "AlTool coverage failure. The supported server response did not include structured coverage data."
            }
        }

        if (-not $parsed.Succeeded -and $parsed.Results.Count -eq 0) {
            $details = @()
            if (-not [string]::IsNullOrWhiteSpace($parsed.Message)) {
                $details += $parsed.Message
            }
            if (-not [string]::IsNullOrWhiteSpace($standardErrorText) -and
                -not [string]::Equals($standardErrorText, $parsed.Message, [StringComparison]::OrdinalIgnoreCase)) {
                $details += "stderr: $standardErrorText"
            }
            if ($details.Count -eq 0) {
                $details += "No failure message or stderr was returned."
            }
            throw "al runtests failed: $($details -join [Environment]::NewLine)"
        }

        return @{
            Results    = $parsed.Results
            Succeeded  = [bool] ($parsed.Succeeded -and ($nativeResult.ExitCode -eq 0))
            ElapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 3)
            Coverage   = $parsed.Coverage
            Warnings   = $parsed.Warnings
            CoverageError = $coverageError
        }
    }
    finally {
        if (-not [string]::IsNullOrWhiteSpace($responseFilePath)) {
            Remove-Item -LiteralPath $responseFilePath -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $testGroupsFile -Force -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
    Appends an AL-Go AnalyzeTests-compatible JUnit <testsuite> for one codeunit to the given
    <testsuites> document.
.PARAMETER Doc
    The JUnit XmlDocument being built.
.PARAMETER TestSuitesNode
    The root <testsuites> element to append to.
.PARAMETER Codeunit
    The codeunit object (.Id, .Name).
.PARAMETER RequestedMethods
    The method names that were requested for this codeunit.
.PARAMETER MethodResults
    The parsed result occurrences for this codeunit.
.PARAMETER ExtensionId
    The extension (app) id.
.PARAMETER AppName
    Optional app name. The JUnit appName property is omitted when blank.
.PARAMETER Hostname
    The runner host name.
.OUTPUTS
    [int] Number of failing result occurrences in this codeunit.
#>
function Add-JUnitTestSuite {
    param(
        [Parameter(Mandatory = $true)][System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory = $true)][System.Xml.XmlElement] $TestSuitesNode,
        [Parameter(Mandatory = $true)] $Codeunit,
        [Parameter(Mandatory = $true)][string[]] $RequestedMethods,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]] $MethodResults,
        [Parameter(Mandatory = $true)][string] $ExtensionId,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string] $AppName,
        [Parameter(Mandatory = $true)][string] $Hostname
    )

    $ci = [System.Globalization.CultureInfo]::InvariantCulture
    $suiteName = "$($Codeunit.Id) $($Codeunit.Name)"

    $suite = $Doc.CreateElement("testsuite")
    $suite.SetAttribute("name", $suiteName)
    $suite.SetAttribute("timestamp", (Get-Date -Format s))
    $suite.SetAttribute("hostname", $Hostname)

    $props = $Doc.CreateElement("properties")
    $suite.AppendChild($props) | Out-Null
    $extProp = $Doc.CreateElement("property")
    $extProp.SetAttribute("name", "extensionid")
    $extProp.SetAttribute("value", $ExtensionId)
    $props.AppendChild($extProp) | Out-Null
    if ($AppName) {
        $appProp = $Doc.CreateElement("property")
        $appProp.SetAttribute("name", "appName")
        $appProp.SetAttribute("value", $AppName)
        $props.AppendChild($appProp) | Out-Null
    }

    $failed = 0
    $skipped = 0
    $suiteMs = 0.0
    $testCount = 0
    $requestedMethodLookup = @{}
    $resultsByRequestedMethod = @{}
    foreach ($method in $RequestedMethods) {
        $requestedMethodLookup[$method] = $true
        $resultsByRequestedMethod[$method] = @()
    }

    foreach ($res in $MethodResults) {
        $resultName = "$($res.MethodName)"
        $requestedMethod = $null
        if ($requestedMethodLookup.ContainsKey($resultName)) {
            $requestedMethod = $resultName
        }
        elseif ($resultName -match '^([^\[]+)\[(.+)\]$' -and
            $requestedMethodLookup.ContainsKey($Matches[1])) {
            $requestedMethod = $Matches[1]
        }
        if ($null -ne $requestedMethod) {
            $resultsByRequestedMethod[$requestedMethod] += $res
        }
    }

    foreach ($method in $RequestedMethods) {
        $methodResults = @($resultsByRequestedMethod[$method])
        if ($methodResults.Count -eq 0) {
            $tc = $Doc.CreateElement("testcase")
            $tc.SetAttribute("classname", $suiteName)
            $tc.SetAttribute("name", $method)
            # Missing results remain failures in the final JUnit output.
            $tc.SetAttribute("time", "0")
            $failure = $Doc.CreateElement("failure")
            $failure.SetAttribute("message", "No result produced by al runtests")
            $failure.InnerText = ""
            $tc.AppendChild($failure) | Out-Null
            $failed++
            $testCount++
            $suite.AppendChild($tc) | Out-Null
        }
        else {
            foreach ($res in $methodResults) {
                $tc = $Doc.CreateElement("testcase")
                $tc.SetAttribute("classname", $suiteName)
                $tc.SetAttribute("name", "$($res.MethodName)")
                $suiteMs += [double] $res.Ms
                $tc.SetAttribute("time", ([Math]::Round($res.Ms / 1000.0, 3)).ToString($ci))
                switch ($res.Outcome) {
                    'Fail' {
                        $failure = $Doc.CreateElement("failure")
                        $failure.SetAttribute("message", "Test failed")
                        $failure.InnerText = "$($res.Stacktrace)"
                        $tc.AppendChild($failure) | Out-Null
                        $failed++
                    }
                    'Skip' {
                        $sk = $Doc.CreateElement("skipped")
                        $tc.AppendChild($sk) | Out-Null
                        $skipped++
                    }
                }
                $testCount++
                $suite.AppendChild($tc) | Out-Null
            }
        }
    }

    $suite.SetAttribute("tests", "$testCount")
    $suite.SetAttribute("errors", "0")
    $suite.SetAttribute("failures", "$failed")
    $suite.SetAttribute("skipped", "$skipped")
    $suite.SetAttribute("time", ([Math]::Round($suiteMs / 1000.0, 3)).ToString($ci))

    $TestSuitesNode.AppendChild($suite) | Out-Null
    return $failed
}

<#
.SYNOPSIS
    Runs all of a single app's test codeunits through `al runtests` and writes a JUnit results file.
.DESCRIPTION
    Runs the app in one test-groups batch and appends JUnit output compatible with AL-Go AnalyzeTests.
.PARAMETER ContainerName
    Container hosting the app under test.
.PARAMETER Credential
    Credential used to run tests.
.PARAMETER ExtensionId
    App ID whose tests are executed.
.PARAMETER AppName
    Optional app name included in logs and JUnit output when supplied.
.PARAMETER CompanyName
    Company used for the test run. The container default is used when omitted.
.PARAMETER Tenant
    Tenant used for container discovery and AlTool execution.
.PARAMETER TestType
    Optional platform test type used by BcContainerHelper for server-side test enumeration. Supported
    values are UnitTest, IntegrationTest, and Uncategorized. Blank enumerates all test types.
.PARAMETER DisabledTests
    Hashtable entries describing test methods or codeunits excluded from the run.
.PARAMETER AlToolPath
    Full path to the AlTool executable. The shared helper resolves it when omitted.
.PARAMETER JUnitResultFileName
    Required JUnit file to create or append.
.PARAMETER CoverageOutputPath
    Unique output directory for this app's coverage artifacts.
.PARAMETER CoverageFormats
    Coverage artifact formats requested from AlTool.
.PARAMETER CoverageSourceRoots
    Existing app and test directories used to resolve source paths in coverage artifacts.
.PARAMETER CoverageAppPaths
    Optional compiled app packages used by AlTool as the executable-line inventory.
.PARAMETER CoverageIsComplete
    Optional reference receiving null when coverage was not evaluated, true when complete, or false
    when incomplete.
.OUTPUTS
    [bool] $true if all executed methods passed; $false otherwise.
#>
function Invoke-AlToolTestRun {
    param(
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string] $ContainerName,
        [Parameter(Mandatory = $true)][System.Management.Automation.PSCredential] $Credential,
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string] $ExtensionId,
        [string] $AppName = "",
        [string] $CompanyName = "",
        [string] $Tenant = "default",
        [string] $TestType = "",
        [AllowEmptyCollection()][hashtable[]] $DisabledTests = @(),
        [string] $AlToolPath = "",
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string] $JUnitResultFileName,
        [string] $CoverageOutputPath = "",
        [ValidateSet("bc-json", "cobertura")][string[]] $CoverageFormats = @(),
        [string[]] $CoverageSourceRoots = @(),
        [string[]] $CoverageAppPaths = @(),
        [ref] $CoverageIsComplete = ([ref] $null)
    )

    if ([string]::IsNullOrWhiteSpace($ExtensionId)) {
        throw "Invoke-AlToolTestRun requires a nonblank ExtensionId."
    }
    if ([string]::IsNullOrWhiteSpace($JUnitResultFileName)) {
        throw "Invoke-AlToolTestRun requires a nonblank JUnitResultFileName."
    }
    if ([string]::IsNullOrWhiteSpace($Tenant)) {
        $Tenant = "default"
    }
    $coverageCompletenessRequested = $PSBoundParameters.ContainsKey("CoverageIsComplete")
    if ($coverageCompletenessRequested) {
        $CoverageIsComplete.Value = $null
    }

    try {
        $env:BC_SERVER_USERNAME = $Credential.UserName
        $env:BC_SERVER_PASSWORD = $Credential.GetNetworkCredential().Password

        $codeunits = @(Get-AlToolTestCodeunits -ContainerName $ContainerName -Credential $Credential `
                -ExtensionId $ExtensionId -Tenant $Tenant -TestType $TestType -DisabledTests $DisabledTests)
        Write-Host "Enumerated $($codeunits.Count) test codeunit(s) for app '$AppName'."
        if ($codeunits.Count -eq 0) {
            Write-Host "No test codeunits to run for app '$AppName'; nothing to do."
            if (-not [string]::IsNullOrWhiteSpace($CoverageOutputPath)) {
                Write-EmptyAlToolCoverageArtifacts -CoverageOutputPath $CoverageOutputPath `
                    -CoverageFormats $CoverageFormats
                if ($coverageCompletenessRequested) {
                    $CoverageIsComplete.Value = $true
                }
            }
            return $true
        }

        if ([string]::IsNullOrWhiteSpace($AlToolPath)) {
            $AlToolPath = GetAlToolPath
        }

        $connection = Get-AlToolConnection -ContainerName $ContainerName
        $company = Get-AlToolCompany -ContainerName $ContainerName -Tenant $Tenant -CompanyName $CompanyName
        if ([string]::IsNullOrWhiteSpace($company)) {
            throw "Could not resolve a company to run tests against in container '$ContainerName'."
        }

        Write-Host "altool run: app='$AppName' extensionId=$ExtensionId company='$company' server='$($connection.Server)' instance='$($connection.ServerInstance)' port=$($connection.Port) tenant='$Tenant'"

        $hostname = [System.Net.Dns]::GetHostName()

        # Multiple test apps append to the same result file.
        $doc = New-Object System.Xml.XmlDocument
        if (Test-Path -LiteralPath $JUnitResultFileName) {
            try {
                $doc.Load($JUnitResultFileName)
            }
            catch {
                $message = "Could not load existing JUnit file '$JUnitResultFileName': $($_.Exception.Message)"
                throw [System.IO.InvalidDataException]::new($message, $_.Exception)
            }

            $suites = $doc.DocumentElement
            if (-not $suites -or $suites.LocalName -ne 'testsuites') {
                $rootName = if ($suites) { "'$($suites.LocalName)'" } else { "no root element" }
                throw "Existing JUnit file '$JUnitResultFileName' has $rootName; expected a 'testsuites' root element."
            }
        }
        else {
            $doc.AppendChild($doc.CreateXmlDeclaration("1.0", "UTF-8", $null)) | Out-Null
            $suites = $doc.CreateElement("testsuites")
            $doc.AppendChild($suites) | Out-Null
        }

        $batchParameters = @{
            AlToolPath = $AlToolPath
            Codeunits  = $codeunits
            Company    = $company
            Tenant     = $Tenant
            Connection = $connection
        }
        if (-not [string]::IsNullOrWhiteSpace($CoverageOutputPath)) {
            $batchParameters.CoverageOutputPath = $CoverageOutputPath
            $batchParameters.CoverageFormats = @($CoverageFormats)
            $batchParameters.CoverageSourceRoots = @($CoverageSourceRoots)
            $batchParameters.CoverageAppPaths = @($CoverageAppPaths)
        }
        $batch = Invoke-AlRunTestsBatch @batchParameters
        $batchResults = $batch.Results
        $allPassed = [bool] $batch.Succeeded
        $batchCoverage = $batch.Coverage
        $batchWarnings = @($batch.Warnings)
        $coverageError = "$($batch.CoverageError)"

        if ($batchCoverage) {
            if ($coverageCompletenessRequested) {
                $CoverageIsComplete.Value = [bool] $batchCoverage.IsComplete
            }
            $coverageState = if ($batchCoverage.IsComplete) { "complete" } else { "incomplete" }
            Write-Host "Code coverage for app '$AppName': mode=line, state=$coverageState, artifacts='$CoverageOutputPath'."
            foreach ($diagnostic in $batchWarnings) {
                if ($null -eq $diagnostic) {
                    continue
                }
                $diagnosticText = if ($diagnostic -is [string]) {
                    "$diagnostic"
                }
                elseif ($diagnostic -is [hashtable] -and $diagnostic.ContainsKey("message")) {
                    "$($diagnostic.message)"
                }
                else {
                    ConvertTo-Json -InputObject $diagnostic -Depth 5 -Compress
                }
                if (-not [string]::IsNullOrWhiteSpace($diagnosticText)) {
                    OutputWarning -message "Code coverage for app '$AppName': $diagnosticText"
                }
            }
        }

        $idx = 0
        foreach ($cu in $codeunits) {
            $idx++
            $methods = @($cu.Tests | ForEach-Object { "$_" })
            $cuResults = $batchResults["$($cu.Id)"]
            if ($null -eq $cuResults) { $cuResults = @() }

            $failed = Add-JUnitTestSuite -Doc $doc -TestSuitesNode $suites -Codeunit $cu `
                -RequestedMethods $methods -MethodResults $cuResults -ExtensionId $ExtensionId `
                -AppName $AppName -Hostname $hostname

            if ($failed -gt 0) { $allPassed = $false }

            Write-Host ("[{0}/{1}] cu {2} '{3}' -> {4} failed result(s) from {5} requested method(s)" -f `
                    $idx, $codeunits.Count, $cu.Id, $cu.Name, $failed, $methods.Count)
        }
        Write-Host ("Run for app '{0}': {1} codeunit(s) in {2}s real al wall-clock." -f `
                $AppName, $codeunits.Count, [Math]::Round([double] $batch.ElapsedSec, 2))

        $dir = [System.IO.Path]::GetDirectoryName($JUnitResultFileName)
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $doc.Save($JUnitResultFileName)
        Write-Host "Wrote JUnit results for app '$AppName' to $JUnitResultFileName"

        if (-not [string]::IsNullOrWhiteSpace($coverageError)) {
            throw $coverageError
        }

        return $allPassed
    }
    finally {
        # Do not retain container credentials after the run.
        Remove-Item Env:\BC_SERVER_USERNAME -ErrorAction SilentlyContinue
        Remove-Item Env:\BC_SERVER_PASSWORD -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function Invoke-AlToolTestRun
