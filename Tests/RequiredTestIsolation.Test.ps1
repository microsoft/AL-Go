[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock/callback parameters must match function signatures')]
param()

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Describe 'RequiredTestIsolation' {
    BeforeAll {
        $script:stubbedGlobalCommands = @()
        foreach ($commandName in @('Extract-AppFileToFolder', 'Get-AppJsonFromAppFile')) {
            if (-not (Test-Path -LiteralPath "Function:\global:$commandName")) {
                Set-Item -LiteralPath "Function:\global:$commandName" -Value { param($appFilename, $appFolder, $appFile) throw 'This command must be mocked by the test.' }
                $script:stubbedGlobalCommands += $commandName
            }
        }
        Import-Module (Join-Path $PSScriptRoot '../Actions/.Modules/RequiredTestIsolation.psm1' -Resolve) -Force

        function New-CodeunitSymbol {
            param([int] $id, [string] $isolation = '', [string] $subtype = 'Test')
            $properties = @(@{ Name = 'Subtype'; Value = $subtype })
            if ($isolation) { $properties += @{ Name = 'RequiredTestIsolation'; Value = $isolation } }
            return @{ Id = $id; Name = "Codeunit $id"; Properties = $properties }
        }

        function Set-AppSymbols {
            param([hashtable] $symbols)
            $script:symbolsJson = $symbols | ConvertTo-Json -Depth 10
        }
    }

    AfterAll {
        foreach ($commandName in $script:stubbedGlobalCommands) {
            Remove-Item "Function:\global:$commandName" -Force -ErrorAction SilentlyContinue
        }
    }

    BeforeEach {
        Mock -ModuleName RequiredTestIsolation Extract-AppFileToFolder {
            New-Item -Path $appFolder -ItemType Directory | Out-Null
            Set-Content -LiteralPath (Join-Path $appFolder 'SymbolReference.json') -Value $script:symbolsJson -Encoding UTF8
            $script:extractedFolder = $appFolder
        }
        Mock -ModuleName RequiredTestIsolation OutputWarning { $script:warnings += $message }
        $script:warnings = @()
    }

    Context 'Get-TestCodeunitsFromAppFile' {
        It 'Reads RequiredTestIsolation of test codeunits in all namespaces and ignores other codeunits' {
            Set-AppSymbols @{
                Codeunits  = @(
                    (New-CodeunitSymbol -id 50103 -isolation 'Disabled')
                    (New-CodeunitSymbol -id 50100 -subtype 'TestRunner')
                    @{ Id = 50101; Name = 'Without properties' }
                )
                Namespaces = @(
                    @{ Name = 'Outer'; Namespaces = @(@{ Name = 'Inner'; Codeunits = @((New-CodeunitSymbol -id 50102)) }) }
                )
            }

            $testCodeunits = @(Get-TestCodeunitsFromAppFile -appFile 'test.app')

            @($testCodeunits.Id) | Should -Be @(50102, 50103)
            @($testCodeunits.RequiredTestIsolation) | Should -Be @('None', 'Disabled')
        }

        It 'Returns nothing for an app without codeunits and removes the temporary folder' {
            Set-AppSymbols @{ Name = 'Empty' }

            @(Get-TestCodeunitsFromAppFile -appFile 'test.app').Count | Should -Be 0
            $script:extractedFolder | Should -Not -Exist
        }
    }

    Context 'Find-TestAppFile' {
        BeforeEach {
            $script:readAppFiles = @()
            Mock -ModuleName RequiredTestIsolation Get-AppJsonFromAppFile {
                $name = [System.IO.Path]::GetFileName($appFile)
                $script:readAppFiles += $name
                if ($name -like '*Broken*') { throw 'Unsupported package format' }
                return [PSCustomObject]@{ id = "id-of-$name" }
            }
            $script:folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString())
            New-Item -Path $script:folder -ItemType Directory | Out-Null
            foreach ($name in @('A_Broken_1.0.0.0.app', 'A_Other_1.0.0.0.app', 'A_Wanted_1.0.0.0.app', 'readme.txt')) {
                New-Item -Path (Join-Path $script:folder $name) -ItemType File | Out-Null
            }
        }

        It 'Finds an app by ID in a folder and tries the app with the matching name first' {
            Find-TestAppFile -appId 'id-of-A_Wanted_1.0.0.0.app' -appName 'Wanted' -path @($script:folder) |
                Should -Be (Join-Path $script:folder 'A_Wanted_1.0.0.0.app')
            $script:readAppFiles | Should -Be @('A_Wanted_1.0.0.0.app')
        }

        It 'Finds an app specified by path, ignoring missing paths and unreadable apps' {
            $paths = @((Join-Path $script:folder 'missing'), '', (Join-Path $script:folder 'A_Broken_1.0.0.0.app'), (Join-Path $script:folder 'A_Other_1.0.0.0.app'))
            Find-TestAppFile -appId 'id-of-A_Other_1.0.0.0.app' -appName 'Renamed' -path $paths |
                Should -Be (Join-Path $script:folder 'A_Other_1.0.0.0.app')
        }

        It 'Returns an empty string when no app matches' {
            Find-TestAppFile -appId 'unknown' -path @($script:folder) | Should -Be ''
            Find-TestAppFile -appId 'unknown' -path @() | Should -Be ''
        }
    }

    Context 'Invoke-TestsWithRequiredIsolation' {
        BeforeEach {
            $script:calls = @()
            $script:failingRunner = ''
            $script:runTests = {
                param([hashtable] $parameters)
                $script:calls += $parameters
                return $parameters.testRunnerCodeunitId -ne $script:failingRunner
            }
            $script:parameters = @{ extensionId = 'app-id'; appName = 'My Tests'; disabledTests = @('one'); JUnitResultFileName = 'results.xml' }
        }

        It 'Runs codeunits requiring Disabled isolation last, each call with an explicit test runner and exact codeunit IDs' {
            Set-AppSymbols @{ Codeunits = @(
                    (New-CodeunitSymbol -id 50100 -isolation 'Disabled')
                    (New-CodeunitSymbol -id 50101)
                    (New-CodeunitSymbol -id 50102 -isolation 'Codeunit')
                    (New-CodeunitSymbol -id 50103 -isolation 'Disabled')
                )
            }

            Invoke-TestsWithRequiredIsolation -parameters $script:parameters -testAppFile 'test.app' -runTests $script:runTests | Should -BeTrue

            $script:calls.Count | Should -Be 3
            @($script:calls | ForEach-Object { $_.testRunnerCodeunitId }) | Should -Be @('130450', '130450', '130451')
            @($script:calls | ForEach-Object { $_.testCodeunitRange }) | Should -Be @('50102', '50101', '50100|50103')
            @($script:calls | ForEach-Object { "$($_['requiredTestIsolation'])" }) | Should -Be @('Codeunit', '', 'Disabled')
            foreach ($call in $script:calls) {
                $call.extensionId | Should -Be 'app-id'
                $call.disabledTests | Should -Be @('one')
                $call.JUnitResultFileName | Should -Be 'results.xml'
            }
            $script:parameters.ContainsKey('testCodeunitRange') | Should -BeFalse
            $script:warnings.Count | Should -Be 0
        }

        It 'Runs an app without codeunits requiring Disabled isolation in one call without a codeunit filter' {
            Set-AppSymbols @{ Codeunits = @((New-CodeunitSymbol -id 50100), (New-CodeunitSymbol -id 50101 -isolation 'Codeunit')) }

            Invoke-TestsWithRequiredIsolation -parameters $script:parameters -testAppFile 'test.app' -runTests $script:runTests | Should -BeTrue

            $script:calls.Count | Should -Be 1
            $script:calls[0].testRunnerCodeunitId | Should -Be '130450'
            $script:calls[0].ContainsKey('testCodeunitRange') | Should -BeFalse
        }

        It 'Runs an app with only codeunits requiring Disabled isolation in one call' {
            Set-AppSymbols @{ Codeunits = @((New-CodeunitSymbol -id 50100 -isolation 'Disabled')) }

            Invoke-TestsWithRequiredIsolation -parameters $script:parameters -testAppFile 'test.app' -runTests $script:runTests | Should -BeTrue

            $script:calls.Count | Should -Be 1
            $script:calls[0].testRunnerCodeunitId | Should -Be '130451'
            $script:calls[0].testCodeunitRange | Should -Be '50100'
        }

        It 'Runs codeunits requiring Function isolation with codeunit isolation and warns' {
            Set-AppSymbols @{ Codeunits = @((New-CodeunitSymbol -id 50100 -isolation 'Function'), (New-CodeunitSymbol -id 50101 -isolation 'Disabled')) }

            Invoke-TestsWithRequiredIsolation -parameters $script:parameters -testAppFile 'test.app' -runTests $script:runTests | Should -BeTrue

            $script:calls[0].testRunnerCodeunitId | Should -Be '130450'
            $script:calls[0].testCodeunitRange | Should -Be '50100'
            $script:warnings.Count | Should -Be 1
            $script:warnings[0] | Should -BeLike '*function isolation*50100 Codeunit 50100*'
        }

        It 'Runs every codeunit once with the right test runner when testType is <TestType> and the app requires <Isolations>' -TestCases @(
            foreach ($testType in @('', 'IntegrationTest')) {
                @{ TestType = $testType; Isolations = @('None', 'Codeunit') }
                @{ TestType = $testType; Isolations = @('None', 'Codeunit', 'Function') }
                @{ TestType = $testType; Isolations = @('None', 'Codeunit', 'Function', 'Disabled') }
                @{ TestType = $testType; Isolations = @('Disabled') }
            }
        ) {
            param($TestType, $Isolations)
            $script:codeunits = @(for ($i = 0; $i -lt $Isolations.Count; $i++) { @{ Id = 50100 + $i; Isolation = $Isolations[$i] } })
            Set-AppSymbols @{ Codeunits = @($script:codeunits | ForEach-Object { New-CodeunitSymbol -id $_.Id -isolation $_.Isolation }) }
            if ($TestType) { $script:parameters.testType = $TestType }

            # Selects codeunits like page 130455 and codeunit "Test Suite Mgt." in the Test Runner app
            $script:executed = @()
            $selectAndRun = {
                param([hashtable] $parameters)
                $selected = $script:codeunits
                $isolation = "$($parameters['requiredTestIsolation'])"
                if ($parameters['testCodeunitRange']) {
                    $ids = $parameters.testCodeunitRange -split '\|'
                    $selected = @($selected | Where-Object { $ids -contains $_.Id })
                    $isolationFilter = @($(if ($isolation) { $isolation } else { 'None' }))
                }
                else {
                    $isolationFilter = @($(if ($isolation) { $isolation } else { 'None', 'Codeunit' }))
                }
                if ($parameters['testType']) {
                    $selected = @($selected | Where-Object { $isolationFilter -contains $_.Isolation })
                }
                $script:executed += @($selected | ForEach-Object { "$($_.Id):$($parameters.testRunnerCodeunitId)" })
                return $true
            }

            Invoke-TestsWithRequiredIsolation -parameters $script:parameters -testAppFile 'test.app' -runTests $selectAndRun | Should -BeTrue

            $expected = @($script:codeunits | ForEach-Object { "$($_.Id):$(if ($_.Isolation -eq 'Disabled') { '130451' } else { '130450' })" })
            @($script:executed | Sort-Object) | Should -Be $expected
        }

        It 'Runs all tests and returns false when tests fail with test runner <Runner>' -TestCases @(
            @{ Runner = '130450' }
            @{ Runner = '130451' }
        ) {
            param($Runner)
            $script:failingRunner = $Runner
            Set-AppSymbols @{ Codeunits = @((New-CodeunitSymbol -id 50100), (New-CodeunitSymbol -id 50101 -isolation 'Disabled')) }

            Invoke-TestsWithRequiredIsolation -parameters $script:parameters -testAppFile 'test.app' -runTests $script:runTests | Should -BeFalse
            $script:calls.Count | Should -Be 2
        }

        It 'Warns and runs all tests with codeunit isolation when the app file is <Name>' -TestCases @(
            @{ Name = 'not found'; AppFile = '' }
            @{ Name = 'unreadable'; AppFile = 'runtimepackage.app' }
        ) {
            param($AppFile)
            Mock -ModuleName RequiredTestIsolation Extract-AppFileToFolder { throw 'You cannot extract a runtime package' }

            Invoke-TestsWithRequiredIsolation -parameters $script:parameters -testAppFile $AppFile -runTests $script:runTests | Should -BeTrue

            $script:calls.Count | Should -Be 1
            $script:calls[0].testRunnerCodeunitId | Should -Be '130450'
            $script:calls[0].ContainsKey('testCodeunitRange') | Should -BeFalse
            $script:warnings.Count | Should -Be 1
        }
    }
}
