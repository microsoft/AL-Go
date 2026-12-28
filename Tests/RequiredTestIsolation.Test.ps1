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

            $script:calls.Count | Should -Be 2
            $script:calls[0].testRunnerCodeunitId | Should -Be '130450'
            $script:calls[0].testCodeunitRange | Should -Be '50101|50102'
            $script:calls[1].testRunnerCodeunitId | Should -Be '130451'
            $script:calls[1].testCodeunitRange | Should -Be '50100|50103'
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
