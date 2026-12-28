<#
.SYNOPSIS
    Runs the tests of a test app under test runners that match the RequiredTestIsolation property of its test codeunits.
.DESCRIPTION
    RequiredTestIsolation is read from the symbols of the compiled test app, as BcContainerHelper can only
    filter on the property for one TestType at a time.
#>

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot 'DebugLogHelper.psm1' -Resolve) -DisableNameChecking

$isolationCodeunitTestRunnerId = '130450'
$isolationDisabledTestRunnerId = '130451'

<#
.SYNOPSIS
    Finds the app file with a given app ID.
.PARAMETER appId
    ID of the app to find.
.PARAMETER appName
    Name of the app to find. Only used to try the most likely app files first.
.PARAMETER path
    App files and folders with app files to search. Paths that do not exist are ignored.
.OUTPUTS
    [string] Full path of the first matching app file, or an empty string if there is none.
#>
function Find-TestAppFile {
    Param(
        [Parameter(Mandatory = $true)]
        [string] $appId,
        [string] $appName = '',
        [AllowEmptyCollection()]
        [string[]] $path = @()
    )

    $appFiles = @($path | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.app' -File })
    $expectedNamePart = "_$($appName)_"
    foreach ($appFile in @($appFiles | Sort-Object -Property { -not $_.Name.Contains($expectedNamePart) })) {
        try {
            if ((Get-AppJsonFromAppFile -appFile $appFile.FullName).id -eq $appId) {
                return $appFile.FullName
            }
        }
        catch {
            OutputDebug -message "Unable to read app metadata from '$($appFile.FullName)'. $($_.Exception.Message)"
        }
    }
    return ''
}

function Get-TestCodeunitsFromSymbols {
    Param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject] $symbols
    )

    $members = @($symbols.PSObject.Properties.Name)
    if ($members -contains 'Codeunits') {
        foreach ($codeunit in $symbols.Codeunits) {
            $properties = @{}
            if ($codeunit.PSObject.Properties.Name -contains 'Properties') {
                foreach ($property in $codeunit.Properties) { $properties[$property.Name] = $property.Value }
            }
            if ($properties['Subtype'] -eq 'Test') {
                [PSCustomObject]@{
                    Id                    = [int] $codeunit.Id
                    Name                  = $codeunit.Name
                    RequiredTestIsolation = $(if ($properties['RequiredTestIsolation']) { $properties['RequiredTestIsolation'] } else { 'None' })
                }
            }
        }
    }
    if ($members -contains 'Namespaces') {
        foreach ($namespace in $symbols.Namespaces) { Get-TestCodeunitsFromSymbols -symbols $namespace }
    }
}

<#
.SYNOPSIS
    Gets the test codeunits in a compiled app together with their RequiredTestIsolation.
.PARAMETER appFile
    Path of the compiled test app.
.OUTPUTS
    [PSCustomObject[]] Objects with Id, Name and RequiredTestIsolation, sorted by Id.
#>
function Get-TestCodeunitsFromAppFile {
    Param(
        [Parameter(Mandatory = $true)]
        [string] $appFile
    )

    $appFolder = Join-Path ([System.IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString())
    try {
        Extract-AppFileToFolder -appFilename $appFile -appFolder $appFolder | Out-Null
        $symbols = Get-Content -LiteralPath (Join-Path $appFolder 'SymbolReference.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        return @(Get-TestCodeunitsFromSymbols -symbols $symbols | Sort-Object -Property Id)
    }
    finally {
        Remove-Item -LiteralPath $appFolder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
    Runs the tests of one test app, honoring the RequiredTestIsolation of its test codeunits.
.DESCRIPTION
    Test codeunits with RequiredTestIsolation = Disabled run last, using the test runner without isolation.
    All other test codeunits run first, using the test runner with codeunit isolation. Apps without test
    codeunits requiring Disabled isolation run in a single call.
.PARAMETER parameters
    Parameters for Run-TestsInBcContainer, as supplied to a RunTestsInBcContainer override.
.PARAMETER testAppFile
    Path of the compiled test app. If empty or unreadable, all tests run with codeunit isolation.
.PARAMETER runTests
    Scriptblock running the tests specified by a parameters hashtable and returning whether all tests passed.
.OUTPUTS
    [bool] Whether all tests passed.
#>
function Invoke-TestsWithRequiredIsolation {
    Param(
        [Parameter(Mandatory = $true)]
        [hashtable] $parameters,
        [string] $testAppFile = '',
        [Parameter(Mandatory = $true)]
        [scriptblock] $runTests
    )

    $app = "$($parameters['appName']) ($($parameters['extensionId']))"
    $testCodeunits = @()
    if ($testAppFile) {
        try {
            $testCodeunits = @(Get-TestCodeunitsFromAppFile -appFile $testAppFile)
        }
        catch {
            OutputWarning -message "Unable to read RequiredTestIsolation from '$testAppFile'. All tests in $app will run with codeunit isolation. Error was: $($_.Exception.Message)"
        }
    }
    else {
        OutputWarning -message "Unable to find the app file for $app. All tests in the app will run with codeunit isolation."
    }

    $functionIsolation = @($testCodeunits | Where-Object { $_.RequiredTestIsolation -eq 'Function' })
    if ($functionIsolation.Count -gt 0) {
        OutputWarning -message "Business Central does not include a test runner with function isolation. These test codeunits in $app will run with codeunit isolation: $(@($functionIsolation | ForEach-Object { "$($_.Id) $($_.Name)" }) -join ', ')"
    }

    $isolationDisabled = @($testCodeunits | Where-Object { $_.RequiredTestIsolation -eq 'Disabled' })
    $isolationEnabled = @($testCodeunits | Where-Object { $_.RequiredTestIsolation -ne 'Disabled' })

    # The test tool keeps using the test runner from the previous call unless it is specified, and
    # testCodeunitRange replaces the extensionId filter, so it must only match codeunits in this app.
    $testRuns = @()
    if ($isolationDisabled.Count -eq 0) {
        $testRuns += @{ "testRunnerCodeunitId" = $isolationCodeunitTestRunnerId }
    }
    else {
        if ($isolationEnabled.Count -gt 0) {
            $testRuns += @{ "testRunnerCodeunitId" = $isolationCodeunitTestRunnerId; "testCodeunitRange" = $isolationEnabled.Id -join '|' }
        }
        $testRuns += @{ "testRunnerCodeunitId" = $isolationDisabledTestRunnerId; "testCodeunitRange" = $isolationDisabled.Id -join '|' }
        Write-Host "Running $($isolationEnabled.Count) test codeunit(s) with codeunit isolation, then $($isolationDisabled.Count) with isolation disabled"
    }

    $allTestsPassed = $true
    foreach ($testRun in $testRuns) {
        $testRunParameters = $parameters.Clone()
        foreach ($key in $testRun.Keys) { $testRunParameters[$key] = $testRun[$key] }
        if (-not (& $runTests $testRunParameters)) {
            $allTestsPassed = $false
        }
    }
    return $allTestsPassed
}

Export-ModuleMember -Function Find-TestAppFile, Get-TestCodeunitsFromAppFile, Invoke-TestsWithRequiredIsolation
