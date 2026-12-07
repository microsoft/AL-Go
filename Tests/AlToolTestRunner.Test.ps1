[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock/callback parameters must match function signatures')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Test-only credential')]
param()

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot '../Actions/.Modules/DebugLogHelper.psm1' -Resolve) -DisableNameChecking -Force
Import-Module (Join-Path $PSScriptRoot '../Actions/RunTests/AlToolTestRunner.psm1' -Resolve) -DisableNameChecking -Force

Describe 'AlToolTestRunner.psm1 Tests' {

    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
        $script:bcContainerHelperModulePaths = @(Get-Module BcContainerHelper | ForEach-Object { $_.Path })
        Get-Module BcContainerHelper | Remove-Module -Force
        $script:stubbedGlobalCommands = @()
        $stubDefinitions = @{
            'ConvertTo-HashTable'               = ${function:ConvertTo-HashTable}
            'Get-TestsFromBcContainer'          = {
                param(
                    [string] $containerName,
                    [string] $tenant,
                    [System.Management.Automation.PSCredential] $credential,
                    [string] $extensionId,
                    [string] $testType,
                    [switch] $ignoreGroups
                )
                throw 'Get-TestsFromBcContainer must be mocked by the test.'
            }
            'Get-BcContainerServerConfiguration' = {
                param([string] $containerName)
                throw 'Get-BcContainerServerConfiguration must be mocked by the test.'
            }
            'Get-CompanyInBcContainer'           = {
                param(
                    [string] $containerName,
                    [string] $tenant
                )
                throw 'Get-CompanyInBcContainer must be mocked by the test.'
            }
        }
        foreach ($commandName in $stubDefinitions.Keys) {
            $functionPath = "Function:\global:$commandName"
            if (-not (Test-Path -LiteralPath $functionPath)) {
                Set-Item -LiteralPath $functionPath -Value $stubDefinitions[$commandName]
                $script:stubbedGlobalCommands += $commandName
            }
        }

        # Re-import in the run phase so the module functions are guaranteed to be available even when
        # this file runs in the same Invoke-Pester session as RunTests.Test.ps1. RunTests.psm1
        # imports AlToolTestRunner.psm1 as a nested module with -Force, which removes the standalone
        # module's functions from the global scope during discovery.
        Import-Module (Join-Path $PSScriptRoot '../Actions/RunTests/AlToolTestRunner.psm1' -Resolve) -DisableNameChecking -Force
    }

    AfterAll {
        foreach ($commandName in $script:stubbedGlobalCommands) {
            Remove-Item "Function:\global:$commandName" -Force -ErrorAction SilentlyContinue
        }
        foreach ($modulePath in $script:bcContainerHelperModulePaths) {
            Import-Module $modulePath -Force -DisableNameChecking
        }
    }

    Context 'Module exports' {
        It 'Exports only the RunTests integration functions' {
            @(Get-Command -Module AlToolTestRunner).Name | Sort-Object |
                Should -Be @('Invoke-AlToolTestRun')
        }

    }

    Context 'Get-DisabledTestKeySet' {
        InModuleScope AlToolTestRunner {
        It 'Reads production hashtable entries with scalar, array, duplicate, and wildcard methods' {
            $disabled = @(
                @{ codeunitName = 'My Tests'; method = 'TestOne' },
                @{ codeunitName = 'MY TESTS'; method = @('TestTwo', 'TESTTHREE') },
                @{ codeunitName = 'my tests'; method = 'testone' },
                @{ codeunitName = 'Whole CU'; method = '*' }
            )

            $lookup = Get-DisabledTestKeySet -DisabledTests $disabled

            @($lookup.Methods.Keys | Sort-Object) |
                Should -Be @('my tests::testone', 'my tests::testthree', 'my tests::testtwo')
            @($lookup.Codeunits.Keys) | Should -Be @('whole cu')
            $lookup.Methods.ContainsKey('whole cu::*') | Should -BeFalse
        }

        It 'Returns empty sets for an empty list' {
            $lookup = Get-DisabledTestKeySet -DisabledTests @()
            $lookup.Methods.Count | Should -Be 0
            $lookup.Codeunits.Count | Should -Be 0
        }
        }
    }

    Context 'Get-AlToolTestCodeunits' {
        InModuleScope AlToolTestRunner {
        It 'Enumerates a non-enumerated array as separate codeunits' {
            Mock -ModuleName AlToolTestRunner Get-TestsFromBcContainer {
                return ,@(
                    [PSCustomObject]@{ Id = 60010; Name = 'Integration Tests'; Tests = @('IntegrationTest') },
                    [PSCustomObject]@{ Id = 60011; Name = 'Unit Tests'; Tests = @('UnitTest') },
                    [PSCustomObject]@{ Id = 60012; Name = 'Uncategorized Tests'; Tests = @('OtherTest') }
                )
            }
            $testCodeunitParams = @{
                ContainerName = 'test'
                Credential    = (New-Object System.Management.Automation.PSCredential('admin', (ConvertTo-SecureString 'password' -AsPlainText -Force)))
                ExtensionId   = [Guid]::NewGuid().ToString()
            }

            $codeunits = @(Get-AlToolTestCodeunits @testCodeunitParams)

            $codeunits.Count | Should -Be 3
            @($codeunits.Id) | Should -Be @(60010, 60011, 60012)
            @($codeunits[0].Tests) | Should -Be @('IntegrationTest')
            @($codeunits[1].Tests) | Should -Be @('UnitTest')
            @($codeunits[2].Tests) | Should -Be @('OtherTest')

            $groupsPath = New-AlTestGroupsFile -Codeunits $codeunits
            try {
                (Get-Content -LiteralPath $groupsPath -Raw -Encoding UTF8).Trim() |
                    Should -Be '[{"codeunitId":60010,"testMethods":["IntegrationTest"]},{"codeunitId":60011,"testMethods":["UnitTest"]},{"codeunitId":60012,"testMethods":["OtherTest"]}]'
            }
            finally {
                Remove-Item -LiteralPath $groupsPath -Force -ErrorAction SilentlyContinue
            }
        }

        It 'Enumerates codeunits and filters disabled methods and whole codeunits' {
            Mock -ModuleName AlToolTestRunner Get-TestsFromBcContainer {
                @(
                    [PSCustomObject]@{ Id = '130001'; Name = 'My Tests'; Tests = @('TestOne', 'TestTwo') },
                    [PSCustomObject]@{ Id = '130002'; Name = 'Whole CU'; Tests = @('X', 'Y') }
                )
            }
            $testCodeunitParams = @{
                ContainerName = 'test'
                Credential    = (New-Object System.Management.Automation.PSCredential('admin', (ConvertTo-SecureString 'password' -AsPlainText -Force)))
                ExtensionId   = [Guid]::NewGuid().ToString()
                DisabledTests = @(
                    @{ codeunitName = 'My Tests'; method = 'TestTwo' },
                    @{ codeunitName = 'Whole CU'; method = '*' }
                )
            }

            $codeunits = @(Get-AlToolTestCodeunits @testCodeunitParams)

            $codeunits.Count | Should -Be 1
            $codeunits[0].Name | Should -Be 'My Tests'
            @($codeunits[0].Tests).Count | Should -Be 1
            $codeunits[0].Tests[0] | Should -Be 'TestOne'

            $groupsPath = InModuleScope AlToolTestRunner -Parameters @{ Codeunits = $codeunits } {
                New-AlTestGroupsFile -Codeunits $Codeunits
            }
            try {
                $groupsJson = Get-Content -LiteralPath $groupsPath -Raw -Encoding UTF8
                $groupsJson.TrimStart() | Should -Match '^\['
                $groupsJson.Trim() |
                    Should -Be '[{"codeunitId":130001,"testMethods":["TestOne"]}]'
            }
            finally {
                Remove-Item -LiteralPath $groupsPath -Force -ErrorAction SilentlyContinue
            }
        }

        It 'Filters the production hashtable shape case-insensitively while preserving enabled order' {
            Mock -ModuleName AlToolTestRunner Get-TestsFromBcContainer {
                @(
                    [PSCustomObject]@{
                        Id = 130001; Name = 'My Tests'; Tests = @('TestOne', 'TestTwo', 'TestThree', 'TestFour')
                    },
                    [PSCustomObject]@{ Id = 130002; Name = 'Whole CU'; Tests = @('X', 'Y') },
                    [PSCustomObject]@{ Id = 130003; Name = 'Other Tests'; Tests = @('First', 'Second') }
                )
            }
            $testCodeunitParams = @{
                ContainerName = 'test'
                Credential    = (New-Object System.Management.Automation.PSCredential('admin', (ConvertTo-SecureString 'password' -AsPlainText -Force)))
                ExtensionId   = [Guid]::NewGuid().ToString()
                DisabledTests = @(
                    @{ codeunitName = 'MY TESTS'; method = 'testtwo' },
                    @{ codeunitName = 'my tests'; method = @('TESTTHREE') },
                    @{ codeunitName = 'My Tests'; method = 'TestTwo' },
                    @{ codeunitName = 'whole cu'; method = '*' }
                )
            }

            $codeunits = @(Get-AlToolTestCodeunits @testCodeunitParams)

            $codeunits.Count | Should -Be 2
            @($codeunits.Name) | Should -Be @('My Tests', 'Other Tests')
            @($codeunits[0].Tests) | Should -Be @('TestOne', 'TestFour')
            @($codeunits[1].Tests) | Should -Be @('First', 'Second')
        }

        It 'Omits testType when blank and returns every codeunit' {
            Mock -ModuleName AlToolTestRunner Get-TestsFromBcContainer {
                @([PSCustomObject]@{ Id = 130001; Name = 'My Tests'; Tests = @('TestOne') })
            }
            $testCodeunitParams = @{
                ContainerName = 'test'
                Credential    = (New-Object System.Management.Automation.PSCredential('admin', (ConvertTo-SecureString 'password' -AsPlainText -Force)))
                ExtensionId   = [Guid]::NewGuid().ToString()
                TestType      = ''
            }

            $codeunits = @(Get-AlToolTestCodeunits @testCodeunitParams)
            $codeunits.Count | Should -Be 1
            Should -Invoke -ModuleName AlToolTestRunner Get-TestsFromBcContainer -Times 1 -Exactly -ParameterFilter {
                -not $PSBoundParameters.ContainsKey('testType')
            }
        }

        It 'Passes a supported testType to BcContainerHelper' {
            Mock -ModuleName AlToolTestRunner Get-TestsFromBcContainer {
                @([PSCustomObject]@{ Id = 130001; Name = 'Integration Tests'; Tests = @('TestOne') })
            }
            $testCodeunitParams = @{
                ContainerName = 'test'
                Credential    = (New-Object System.Management.Automation.PSCredential('admin', (ConvertTo-SecureString 'password' -AsPlainText -Force)))
                ExtensionId   = [Guid]::NewGuid().ToString()
                TestType      = 'IntegrationTest'
            }

            $codeunits = @(Get-AlToolTestCodeunits @testCodeunitParams)

            $codeunits.Count | Should -Be 1
            Should -Invoke -ModuleName AlToolTestRunner Get-TestsFromBcContainer -Times 1 -Exactly -ParameterFilter {
                $testType -eq 'IntegrationTest'
            }
        }

        It 'Rejects an unsupported built-in testType before calling BcContainerHelper' {
            Mock -ModuleName AlToolTestRunner Get-TestsFromBcContainer {
                throw 'BcContainerHelper should not be called'
            }
            $testCodeunitParams = @{
                ContainerName = 'test'
                Credential    = (New-Object System.Management.Automation.PSCredential('admin', (ConvertTo-SecureString 'password' -AsPlainText -Force)))
                ExtensionId   = [Guid]::NewGuid().ToString()
                TestType      = 'Legacy'
            }

            { Get-AlToolTestCodeunits @testCodeunitParams } |
                Should -Throw "*Unsupported testType 'Legacy'*UnitTest*IntegrationTest*Uncategorized*"
            Should -Invoke -ModuleName AlToolTestRunner Get-TestsFromBcContainer -Times 0 -Exactly
        }
        }
    }

    Context 'Get-AlToolConnection' {
        InModuleScope AlToolTestRunner {
        It 'Reads server instance and developer services port from the container configuration' {
            Mock -ModuleName AlToolTestRunner Get-BcContainerServerConfiguration {
                [PSCustomObject]@{ ServerInstance = 'MyBC'; DeveloperServicesPort = 7145 }
            }

            $connection = Get-AlToolConnection -ContainerName 'mycontainer'

            $connection.Server | Should -Be 'http://mycontainer'
            $connection.ServerInstance | Should -Be 'MyBC'
            $connection.Port | Should -Be 7145
        }

        It 'Falls back to conventional defaults when configuration cannot be read' {
            Mock -ModuleName AlToolTestRunner Get-BcContainerServerConfiguration { throw 'no such container' }

            $connection = Get-AlToolConnection -ContainerName 'mycontainer'

            $connection.Server | Should -Be 'http://mycontainer'
            $connection.ServerInstance | Should -Be 'BC'
            $connection.Port | Should -Be 7049
        }
        }

    }

    Context 'Get-AlToolCompany' {
        InModuleScope AlToolTestRunner {
        It 'Honors an explicitly requested company name without querying the container' {
            Mock -ModuleName AlToolTestRunner Get-CompanyInBcContainer { throw 'should not be called' }
            $company = Get-AlToolCompany -ContainerName 'test' -Tenant 'default' -CompanyName 'CRONUS'
            $company | Should -Be 'CRONUS'
        }

        It 'Falls back to the container default company, preferring an evaluation company' {
            Mock -ModuleName AlToolTestRunner Get-CompanyInBcContainer {
                @(
                    [PSCustomObject]@{ companyName = 'CRONUS Real'; evaluationCompany = $false },
                    [PSCustomObject]@{ companyName = 'CRONUS Eval'; evaluationCompany = $true }
                )
            }
            $company = Get-AlToolCompany -ContainerName 'test' -Tenant 'default'
            $company | Should -Be 'CRONUS Eval'
        }
        }
    }

    Context 'ConvertFrom-AlTestGroupsOutput' {
        InModuleScope AlToolTestRunner {
        It 'Maps pass, fail, and skip result occurrences by codeunit' {
            $failureOutput = "assertion failed`nAL Callstack:`nline one; detail`nline two"
            $response = @{
                succeeded = $false
                message   = 'One or more tests failed.'
                data      = @{
                    results = @(
                        @{ codeunitId = 130001; methodName = 'SameName'; status = 'passed'; output = ''; durationMs = 11 },
                        @{ codeunitId = 130001; methodName = 'Fails'; status = 'failed'; output = $failureOutput; durationMs = 12 },
                        @{ codeunitId = 130002; methodName = 'SameName'; status = 'skipped'; output = ''; durationMs = 0 }
                    )
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)

            $parsed.Succeeded | Should -BeFalse
            $parsed.Message | Should -Be 'One or more tests failed.'
            @($parsed.Results['130001']).Count | Should -Be 2
            ($parsed.Results['130001'] | Where-Object MethodName -eq 'SameName').Outcome | Should -Be 'Pass'
            ($parsed.Results['130002'] | Where-Object MethodName -eq 'SameName').Outcome | Should -Be 'Skip'
            $failedResult = $parsed.Results['130001'] | Where-Object MethodName -eq 'Fails'
            $failedResult.Outcome | Should -Be 'Fail'
            $failedResult.Message | Should -BeExactly 'Test failed'
            $failedResult.Stacktrace | Should -BeExactly $failureOutput
        }

        It 'Uses a stable message and preserves multiline output without a callstack marker' {
            $failureOutput = "`n  plain failure  `nsecond line; still diagnostic`nthird line"
            $response = @{
                succeeded = $false
                data      = @{
                    results = @(
                        @{ codeunitId = 130001; methodName = 'Fails'; status = 'failed'; output = $failureOutput; durationMs = 12 }
                    )
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)
            $failedResult = $parsed.Results['130001'][0]

            $failedResult.Message | Should -BeExactly 'Test failed'
            $failedResult.Stacktrace | Should -BeExactly $failureOutput
        }

        It 'Uses a stable message and preserves empty failed output' {
            $response = @{
                succeeded = $false
                data      = @{
                    results = @(
                        @{ codeunitId = 130001; methodName = 'Fails'; status = 'failed'; output = ''; durationMs = 12 }
                    )
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)

            $parsed.Results['130001'][0].Message | Should -BeExactly 'Test failed'
            $parsed.Results['130001'][0].Stacktrace | Should -BeExactly ''
        }

        It 'Uses a stable message and preserves whitespace-only failed output' {
            $response = @{
                succeeded = $false
                data      = @{
                    results = @(
                        @{ codeunitId = 130001; methodName = 'Fails'; status = 'failed'; output = "`n  `n"; durationMs = 12 }
                    )
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)

            $parsed.Results['130001'][0].Message | Should -BeExactly 'Test failed'
            $parsed.Results['130001'][0].Stacktrace | Should -BeExactly "`n  `n"
        }

        It 'Preserves every duplicate result occurrence in response order' {
            $response = @{
                succeeded = $true
                data      = @{
                    results = @(
                        @{ codeunitId = 130001; methodName = 'Duplicate'; status = 'passed'; output = ''; durationMs = 1 },
                        @{ codeunitId = 130001; methodName = 'Duplicate'; status = 'failed'; output = 'failed'; durationMs = 2 },
                        @{ codeunitId = 130001; methodName = 'Duplicate'; status = 'passed'; output = ''; durationMs = 3 }
                    )
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)

            @($parsed.Results['130001']).Count | Should -Be 3
            @($parsed.Results['130001'].Outcome) | Should -Be @('Pass', 'Fail', 'Pass')
            @($parsed.Results['130001'].Ms) | Should -Be @(1, 2, 3)
        }

        It 'Parses durationMs values beyond the Int32 range as Int64' {
            $response = @{
                succeeded = $true
                data      = @{
                    results = @(
                        @{
                            codeunitId = 130001
                            methodName = 'LongRunning'
                            status     = 'passed'
                            output     = ''
                            durationMs = 3000000000
                        }
                    )
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)

            $parsed.Results['130001'][0].Ms | Should -Be ([long] 3000000000)
            $parsed.Results['130001'][0].Ms.GetType() | Should -Be ([long])
        }

        It 'Accepts a skipped missing-codeunit sentinel with a blank method name' {
            $response = @{
                succeeded = $true
                data      = @{
                    results = @(
                        @{ codeunitId = 0; methodName = ''; status = 'skipped'; output = ''; durationMs = 0 }
                    )
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)

            $parsed.Results['0'][0].MethodName | Should -Be ''
            $parsed.Results['0'][0].Outcome | Should -Be 'Skip'
        }

        It 'Preserves incomplete structured coverage diagnostics and warnings' {
            $response = @{
                succeeded = $true
                warnings  = @('top-level warning')
                data      = @{
                    results  = @(
                        @{ codeunitId = 130001; methodName = 'TestOne'; status = 'passed'; output = ''; durationMs = 1 }
                    )
                    coverage = @{
                        artifacts       = @('coverage.bc.json', 'coverage.cobertura.xml')
                        diagnostics     = @('source mapping incomplete')
                        isComplete      = $false
                        coveredLines    = 10
                        uncoveredLines  = 2
                        coveredMethods  = 3
                        uncoveredMethods = 1
                    }
                }
            } | ConvertTo-Json -Depth 6

            $parsed = ConvertFrom-AlTestGroupsOutput -OutputLines @($response)

            $parsed.Coverage.IsComplete | Should -BeFalse
            $parsed.Coverage.Diagnostics | Should -Be @('source mapping incomplete')
            $parsed.Warnings | Should -Be @('top-level warning')
        }
        }
    }

    Context 'New-AlTestGroupsFile' {
        It 'Rejects an invalid codeunit ID' -TestCases @(
            @{ Id = ' ' }
            @{ Id = 'not-a-number' }
            @{ Id = '2147483648' }
        ) {
            param($Id)

            InModuleScope AlToolTestRunner -Parameters @{ CodeunitId = $Id } {
                {
                    New-AlTestGroupsFile -Codeunits @(
                        [PSCustomObject]@{ Id = $CodeunitId; Tests = @('TestOne') }
                    )
                } | Should -Throw "*must be a valid Int32 value*"
            }
        }
    }

    Context 'Invoke-AlRunTestsBatch' {
        BeforeEach {
            $script:batchCodeunits = @(
                [PSCustomObject]@{ Id = '130001'; Name = 'First Tests'; Tests = @('TestOne', 'TestTwo') },
                [PSCustomObject]@{ Id = '130002'; Name = 'Second Tests'; Tests = @('TestThree') }
            )
            $script:batchConnection = @{ Server = 'http://test'; ServerInstance = 'BC'; Port = 7049 }
            $script:batchAlToolPath = 'C:\dotnet-tools\al.exe'
            $script:capturedBatchArguments = $null
            $script:capturedTestGroupsPath = $null
            $script:capturedTestGroupsJson = $null
            Mock -ModuleName AlToolTestRunner OutputDebug {}
        }

        It 'Uses one testgroups invocation with the exact enabled method lists and removes the temporary file' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $script:capturedBatchArguments = @($ArgumentList)
                $testGroupsIndex = [Array]::IndexOf($ArgumentList, '--testgroups')
                $script:capturedTestGroupsPath = $ArgumentList[$testGroupsIndex + 1]
                $script:capturedTestGroupsJson = Get-Content -LiteralPath $script:capturedTestGroupsPath -Raw -Encoding UTF8
                $stdout = @{
                    succeeded = $true
                    data      = @{
                        results = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'passed'; output = ''; durationMs = 1 },
                            @{ codeunitId = 130001; methodName = 'TestTwo'; status = 'passed'; output = ''; durationMs = 2 },
                            @{ codeunitId = 130002; methodName = 'TestThree'; status = 'passed'; output = ''; durationMs = 3 }
                        )
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@()
                    Output         = [string[]]@($stdout)
                    ExitCode       = [int] 0
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                $result = Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                    -Tenant 'default' -Connection $Connection
                $result.Results['130001'].Count | Should -Be 2
                $result.Results['130002'].Count | Should -Be 1
                $result.ElapsedSec | Should -BeGreaterOrEqual 0
            }

            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlNativeCommand -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq $script:batchAlToolPath
            }
            $script:capturedBatchArguments[0] | Should -Be 'runtests'
            $script:capturedBatchArguments | Should -Contain '--testgroups'
            $script:capturedBatchArguments | Should -Not -Contain '--project'
            $script:capturedBatchArguments | Should -Not -Contain '--raw'
            $script:capturedBatchArguments | Should -Not -Contain '--testmethods'
            $script:capturedBatchArguments | Should -Not -Contain '--coverage-scope'
            $script:capturedBatchArguments | Should -Not -Contain '130001'
            $script:capturedBatchArguments | Should -Not -Contain '130002'
            $script:capturedTestGroupsJson.Trim() |
                Should -Be '[{"codeunitId":130001,"testMethods":["TestOne","TestTwo"]},{"codeunitId":130002,"testMethods":["TestThree"]}]'
            Test-Path -LiteralPath $script:capturedTestGroupsPath | Should -BeFalse
            Should -Invoke -ModuleName AlToolTestRunner OutputDebug -Times 0 -Exactly
        }

        It 'Passes coverage formats, source roots, and app packages to one isolated output folder' {
            $script:coverageOutputPath = Join-Path $TestDrive 'coverage-app-one'
            $script:coverageSourceRootOne = Join-Path $TestDrive 'App'
            $script:coverageSourceRootTwo = Join-Path $TestDrive 'Test'
            $script:coverageAppOne = Join-Path $TestDrive 'AppOne.app'
            $script:coverageAppTwo = Join-Path $TestDrive 'AppTwo.app'
            New-Item -Path $script:coverageSourceRootOne -ItemType Directory -Force | Out-Null
            New-Item -Path $script:coverageSourceRootTwo -ItemType Directory -Force | Out-Null
            Set-Content -LiteralPath $script:coverageAppOne -Value 'app-one' -Encoding UTF8
            Set-Content -LiteralPath $script:coverageAppTwo -Value 'app-two' -Encoding UTF8
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $script:capturedBatchArguments = @($ArgumentList)
                New-Item -Path $script:coverageOutputPath -ItemType Directory -Force | Out-Null
                Set-Content -Path (Join-Path $script:coverageOutputPath 'coverage.bc.json') -Value '{}' -Encoding UTF8
                Set-Content -Path (Join-Path $script:coverageOutputPath 'coverage.cobertura.xml') -Value '<coverage />' -Encoding UTF8
                $stdout = @{
                    succeeded = $true
                    data      = @{
                        results  = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'passed'; output = ''; durationMs = 1 },
                            @{ codeunitId = 130001; methodName = 'TestTwo'; status = 'passed'; output = ''; durationMs = 2 },
                            @{ codeunitId = 130002; methodName = 'TestThree'; status = 'passed'; output = ''; durationMs = 3 }
                        )
                        coverage = @{
                            artifacts       = @('coverage.bc.json', 'coverage.cobertura.xml')
                            diagnostics     = @()
                            isComplete      = $true
                            coveredLines    = 20
                            uncoveredLines  = 5
                            coveredMethods  = 6
                            uncoveredMethods = 1
                        }
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@()
                    Output         = [string[]]@($stdout)
                    ExitCode       = [int] 0
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits     = $script:batchCodeunits
                Connection    = $script:batchConnection
                OutputPath    = $script:coverageOutputPath
                SourceRootOne = $script:coverageSourceRootOne
                SourceRootTwo = $script:coverageSourceRootTwo
                CoverageAppOne = $script:coverageAppOne
                CoverageAppTwo = $script:coverageAppTwo
            } {
                $result = Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits `
                    -Company 'CRONUS' -Tenant 'default' -Connection $Connection `
                    -CoverageOutputPath $OutputPath -CoverageFormats @('bc-json', 'cobertura') `
                    -CoverageSourceRoots @($SourceRootOne, $SourceRootTwo) `
                    -CoverageAppPaths @($CoverageAppOne, $CoverageAppTwo, $CoverageAppOne)
                $result.Coverage.IsComplete | Should -BeTrue
            }

            $coverageIndex = [Array]::IndexOf($script:capturedBatchArguments, '--coverage')
            $script:capturedBatchArguments[$coverageIndex + 1] | Should -Be 'line'
            $coverageScopeIndex = [Array]::IndexOf(
                $script:capturedBatchArguments,
                '--coverage-scope'
            )
            @($script:capturedBatchArguments | Where-Object { $_ -eq '--coverage-scope' }).Count |
                Should -Be 1
            $script:capturedBatchArguments[$coverageScopeIndex + 1] | Should -Be 'sources'
            $coverageOutputIndex = [Array]::IndexOf($script:capturedBatchArguments, '--coverage-output')
            $script:capturedBatchArguments[$coverageOutputIndex + 1] | Should -Be $script:coverageOutputPath
            @($script:capturedBatchArguments | Where-Object { $_ -eq '--coverage-format' }).Count | Should -Be 2
            @($script:capturedBatchArguments | Where-Object { $_ -eq '--coverage-source-root' }).Count | Should -Be 2
            @($script:capturedBatchArguments | Where-Object { $_ -eq '--coverage-app' }).Count | Should -Be 2
            $script:capturedBatchArguments -join "`n" | Should -Match ([regex]::Escape($script:coverageSourceRootOne))
            $script:capturedBatchArguments -join "`n" | Should -Match ([regex]::Escape($script:coverageSourceRootTwo))
            $script:capturedBatchArguments -join "`n" | Should -Match ([regex]::Escape($script:coverageAppOne))
            $script:capturedBatchArguments -join "`n" | Should -Match ([regex]::Escape($script:coverageAppTwo))
        }

        It 'Requires BC JSON whenever coverage output is requested' {
            $coverageOutputPath = Join-Path $TestDrive 'coverage-cobertura-only'

            InModuleScope AlToolTestRunner -Parameters @{ OutputPath = $coverageOutputPath } {
                {
                    Initialize-AlToolCoverageOutput -CoverageOutputPath $OutputPath `
                        -CoverageFormats @('cobertura')
                } | Should -Throw '*bc-json coverage format is required*'
            }
        }

        It 'Uses a temporary response file when coverage arguments exceed the Windows command-line limit' {
            $script:coverageOutputPath = Join-Path $TestDrive 'coverage-large-arguments'
            $script:responseFilePath = ""
            $script:responseFileLines = @()
            $longSourceRoots = @(0..319 | ForEach-Object {
                    Join-Path $TestDrive "source root $($_)-$('segment' * 8)"
                })
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $script:capturedBatchArguments = @($ArgumentList)
                $script:responseFilePath = "$($ArgumentList[0])".Substring(1)
                $script:responseFileLines = @(Get-Content -LiteralPath $script:responseFilePath -Encoding UTF8)
                New-Item -Path $script:coverageOutputPath -ItemType Directory -Force | Out-Null
                Set-Content -Path (Join-Path $script:coverageOutputPath 'coverage.bc.json') -Value '{}' -Encoding UTF8
                $stdout = @{
                    succeeded = $true
                    data      = @{
                        results  = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'passed'; output = ''; durationMs = 1 }
                        )
                        coverage = @{
                            artifacts        = @('coverage.bc.json')
                            diagnostics      = @()
                            isComplete       = $true
                            coveredLines     = 1
                            uncoveredLines   = 0
                            coveredMethods   = 1
                            uncoveredMethods = 0
                        }
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@()
                    Output         = [string[]]@($stdout)
                    ExitCode       = [int] 0
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits   = $script:batchCodeunits
                Connection  = $script:batchConnection
                OutputPath  = $script:coverageOutputPath
                SourceRoots = $longSourceRoots
            } {
                $result = Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits `
                    -Company 'CRONUS International Ltd.' -Tenant 'default' -Connection $Connection `
                    -CoverageOutputPath $OutputPath -CoverageFormats @('bc-json') `
                    -CoverageSourceRoots $SourceRoots
                $result.Coverage.IsComplete | Should -BeTrue
            }

            $script:capturedBatchArguments.Count | Should -Be 1
            $script:capturedBatchArguments[0] | Should -BeLike '@*.rsp'
            $script:responseFileLines[0] | Should -Be 'runtests'
            $coverageScopeIndex = [Array]::IndexOf($script:responseFileLines, '--coverage-scope')
            @($script:responseFileLines | Where-Object { $_ -eq '--coverage-scope' }).Count |
                Should -Be 1
            $script:responseFileLines[$coverageScopeIndex + 1] | Should -Be 'sources'
            @($script:responseFileLines | Where-Object { $_ -eq '--coverage-source-root' }).Count |
                Should -Be $longSourceRoots.Count
            @($script:responseFileLines | Where-Object { $_ -like '"*source root*"' }).Count |
                Should -Be $longSourceRoots.Count
            Test-Path -LiteralPath $script:responseFilePath | Should -BeFalse
            Should -Invoke -ModuleName AlToolTestRunner OutputDebug -Times 1 -Exactly -ParameterFilter {
                $message -like 'Using an AlTool response file for * arguments.'
            }
        }

        It 'Rejects a missing coverage app package before invoking AlTool' {
            $script:coverageOutputPath = Join-Path $TestDrive 'coverage-missing-app'
            $missingCoverageApp = Join-Path $TestDrive 'Missing.app'

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits = $script:batchCodeunits
                Connection = $script:batchConnection
                OutputPath = $script:coverageOutputPath
                MissingCoverageApp = $missingCoverageApp
            } {
                {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits `
                        -Company 'CRONUS' -Tenant 'default' -Connection $Connection `
                        -CoverageOutputPath $OutputPath -CoverageFormats @('bc-json') `
                        -CoverageAppPaths @($MissingCoverageApp)
                } | Should -Throw "*Code coverage app package*does not exist*"
            }
        }

        It 'Retains coverage artifacts when tests fail with exit code one' {
            $script:coverageOutputPath = Join-Path $TestDrive 'coverage-failed-tests'
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                New-Item -Path $script:coverageOutputPath -ItemType Directory -Force | Out-Null
                Set-Content -Path (Join-Path $script:coverageOutputPath 'coverage.bc.json') -Value '{}' -Encoding UTF8
                $stdout = @{
                    succeeded = $false
                    data      = @{
                        results  = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'failed'; output = 'failed'; durationMs = 1 }
                        )
                        coverage = @{
                            artifacts       = @('coverage.bc.json')
                            diagnostics     = @()
                            isComplete      = $true
                            coveredLines    = 1
                            uncoveredLines  = 1
                            coveredMethods  = 1
                            uncoveredMethods = 1
                        }
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@()
                    Output         = [string[]]@($stdout)
                    ExitCode       = [int] 1
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
                OutputPath = $script:coverageOutputPath
            } {
                $result = Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits `
                    -Company 'CRONUS' -Tenant 'default' -Connection $Connection `
                    -CoverageOutputPath $OutputPath -CoverageFormats @('bc-json')
                $result.Succeeded | Should -BeFalse
            }

            Test-Path -LiteralPath (Join-Path $script:coverageOutputPath 'coverage.bc.json') |
                Should -BeTrue
        }

        It 'Leaves fixed coverage artifact validation to the coordinator' {
            $script:coverageOutputPath = Join-Path $TestDrive 'coverage-missing-artifact'
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $stdout = @{
                    succeeded = $true
                    data      = @{
                        results  = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'passed'; output = ''; durationMs = 1 }
                        )
                        coverage = @{
                            artifacts       = @('coverage.bc.json')
                            diagnostics     = @('export failed')
                            isComplete      = $false
                            coveredLines    = 1
                            uncoveredLines  = 0
                            coveredMethods  = 1
                            uncoveredMethods = 0
                        }
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@()
                    Output         = [string[]]@($stdout)
                    ExitCode       = [int] 0
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
                OutputPath = $script:coverageOutputPath
            } {
                $result = Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits `
                    -Company 'CRONUS' -Tenant 'default' -Connection $Connection `
                    -CoverageOutputPath $OutputPath -CoverageFormats @('bc-json')
                $result.CoverageError | Should -BeNullOrEmpty
                $result.Coverage.IsComplete | Should -BeFalse
                $result.Results['130001'][0].Outcome | Should -Be 'Pass'
            }
        }

        It 'Writes successful native stderr only to debug output' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $stdout = @{
                    succeeded = $true
                    data      = @{
                        results = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'passed'; output = ''; durationMs = 1 },
                            @{ codeunitId = 130001; methodName = 'TestTwo'; status = 'passed'; output = ''; durationMs = 2 },
                            @{ codeunitId = 130002; methodName = 'TestThree'; status = 'passed'; output = ''; durationMs = 3 }
                        )
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@('informational diagnostic', 'server trace')
                    Output         = [string[]]@($stdout, 'informational diagnostic', 'server trace')
                    ExitCode       = [int] 0
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                $result = Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                    -Tenant 'default' -Connection $Connection
                $result.Succeeded | Should -BeTrue
            }

            Should -Invoke -ModuleName AlToolTestRunner OutputDebug -Times 1 -Exactly -ParameterFilter {
                $message -like 'al runtests stderr:*informational diagnostic*server trace*'
            }
        }

        It 'Parses valid failed-test JSON when AlTool exits with code one' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $stdout = @{
                    succeeded = $false
                    data      = @{
                        results = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'failed'; output = 'failed'; durationMs = 4 },
                            @{ codeunitId = 130001; methodName = 'TestTwo'; status = 'passed'; output = ''; durationMs = 5 },
                            @{ codeunitId = 130002; methodName = 'TestThree'; status = 'skipped'; output = ''; durationMs = 0 }
                        )
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@('test diagnostics')
                    Output         = [string[]]@($stdout, 'test diagnostics')
                    ExitCode       = [int] 1
                }
            }
            Mock -ModuleName AlToolTestRunner Write-Host {}

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                $result = Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                    -Tenant 'default' -Connection $Connection
                $result.Succeeded | Should -BeFalse
                ($result.Results['130001'] | Where-Object MethodName -eq 'TestOne').Outcome | Should -Be 'Fail'
                ($result.Results['130001'] | Where-Object MethodName -eq 'TestTwo').Outcome | Should -Be 'Pass'
                ($result.Results['130002'] | Where-Object MethodName -eq 'TestThree').Outcome | Should -Be 'Skip'
            }

            Should -Invoke -ModuleName AlToolTestRunner Write-Host -Times 0 -Exactly -ParameterFilter {
                "$Object" -like '::warning::*'
            }
            Should -Invoke -ModuleName AlToolTestRunner OutputDebug -Times 1 -Exactly -ParameterFilter {
                $message -like 'al runtests stderr:*test diagnostics*'
            }
        }

        It 'Terminates when AlTool exits above one despite complete passing JSON' {
            Mock -ModuleName AlToolTestRunner ConvertFrom-AlTestGroupsOutput {
                throw 'structured response should not be parsed'
            }
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $stdout = @{
                    succeeded = $false
                    data      = @{
                        results = @(
                            @{ codeunitId = 130001; methodName = 'TestOne'; status = 'passed'; output = ''; durationMs = 1 },
                            @{ codeunitId = 130001; methodName = 'TestTwo'; status = 'passed'; output = ''; durationMs = 2 },
                            @{ codeunitId = 130002; methodName = 'TestThree'; status = 'skipped'; output = ''; durationMs = 0 }
                        )
                    }
                } | ConvertTo-Json -Depth 6
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@('transport failed')
                    Output         = [string[]]@($stdout, 'transport failed')
                    ExitCode       = [int] 9
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                        -Tenant 'default' -Connection $Connection
                } | Should -Throw '*process failure*unexpected code 9*stderr: transport failed*'
            }
            Should -Invoke -ModuleName AlToolTestRunner ConvertFrom-AlTestGroupsOutput -Times 0 -Exactly
        }

        It 'Surfaces stderr when AlTool fails before serializing a ToolResponse' {
            Mock -ModuleName AlToolTestRunner ConvertFrom-AlTestGroupsOutput {
                throw 'empty stdout should not be parsed'
            }
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@()
                    StandardError  = [string[]]@('no response diagnostic')
                    Output         = [string[]]@('no response diagnostic')
                    ExitCode       = [int] 1
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                        -Tenant 'default' -Connection $Connection
                } | Should -Throw '*al runtests failed: no response diagnostic*exit code 1*'
            }
            Should -Invoke -ModuleName AlToolTestRunner ConvertFrom-AlTestGroupsOutput -Times 0 -Exactly
        }

        It 'Reports the exit code when AlTool returns no stdout or stderr' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@()
                    StandardError  = [string[]]@()
                    Output         = [string[]]@()
                    ExitCode       = [int] 1
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                        -Tenant 'default' -Connection $Connection
                } | Should -Throw '*no structured stdout or stderr*exit code 1*'
            }
        }

        It 'Surfaces the failed-envelope message and stderr when results are absent' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $stdout = @{
                    succeeded = $false
                    message   = 'The company could not be opened.'
                } | ConvertTo-Json -Depth 5
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@('The company could not be opened.', 'server refused the connection')
                    Output         = [string[]]@($stdout, 'The company could not be opened.', 'server refused the connection')
                    ExitCode       = [int] 1
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                try {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                        -Tenant 'default' -Connection $Connection
                    throw 'Expected Invoke-AlRunTestsBatch to fail.'
                }
                catch {
                    $_.Exception.Message | Should -BeLike '*The company could not be opened*'
                    $_.Exception.Message | Should -BeLike '*server refused the connection*'
                }
            }
        }

        It 'Does not repeat stderr that exactly matches a failed-envelope message' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $stdout = @{
                    succeeded = $false
                    message   = 'The company could not be opened.'
                } | ConvertTo-Json
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@($stdout)
                    StandardError  = [string[]]@('The company could not be opened.')
                    Output         = [string[]]@($stdout, 'The company could not be opened.')
                    ExitCode       = [int] 1
                }
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                        -Tenant 'default' -Connection $Connection
                } | Should -Throw 'al runtests failed: The company could not be opened.'
            }
        }

        It 'Terminates with stdout and stderr when the batch response is malformed' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $testGroupsIndex = [Array]::IndexOf($ArgumentList, '--testgroups')
                $script:capturedTestGroupsPath = $ArgumentList[$testGroupsIndex + 1]
                return [PSCustomObject]@{
                    StandardOutput = [string[]]@('{not-json')
                    StandardError  = [string[]]@('parse diagnostic')
                    Output         = [string[]]@('{not-json', 'parse diagnostic')
                    ExitCode       = [int] 1
                }
            }
            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                        -Tenant 'default' -Connection $Connection
                } | Should -Throw '*protocol failure*could not be parsed as JSON*stdout: {not-json*stderr: parse diagnostic*'
            }

            Test-Path -LiteralPath $script:capturedTestGroupsPath | Should -BeFalse
        }

        It 'Removes the testgroups file when native invocation fails' {
            Mock -ModuleName AlToolTestRunner Invoke-AlNativeCommand {
                $testGroupsIndex = [Array]::IndexOf($ArgumentList, '--testgroups')
                $script:capturedTestGroupsPath = $ArgumentList[$testGroupsIndex + 1]
                throw 'native invocation failed'
            }

            InModuleScope AlToolTestRunner -Parameters @{
                Codeunits  = $script:batchCodeunits
                Connection = $script:batchConnection
            } {
                {
                    Invoke-AlRunTestsBatch -AlToolPath 'C:\dotnet-tools\al.exe' -Codeunits $Codeunits -Company 'CRONUS' `
                        -Tenant 'default' -Connection $Connection
                } | Should -Throw '*native invocation failed*'
            }

            Test-Path -LiteralPath $script:capturedTestGroupsPath | Should -BeFalse
        }
    }

    Context 'Invoke-AlToolTestRun parameter contract' {
        BeforeAll {
            $script:requiredParameterCredential = New-Object System.Management.Automation.PSCredential(
                'admin',
                (ConvertTo-SecureString 'password' -AsPlainText -Force)
            )
            $script:requiredParameterExtensionId = [Guid]::NewGuid().ToString()
            $script:requiredParameterResultFile = Join-Path $TestDrive 'RequiredParameters.xml'
            $script:requiredParameterModulePath = (Resolve-Path (
                    Join-Path $PSScriptRoot '../Actions/RunTests/AlToolTestRunner.psm1'
                )).Path
            $script:requiredParameterPowerShell = (Get-Process -Id $PID).Path
        }

        It 'Declares only the explicit runner contract and marks required values mandatory' {
            $command = Get-Command Invoke-AlToolTestRun

            $command.Parameters.ContainsKey('Parameters') | Should -BeFalse
            foreach ($parameterName in @('ContainerName', 'Credential', 'ExtensionId', 'JUnitResultFileName')) {
                $parameterAttribute = $command.Parameters[$parameterName].Attributes |
                    Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] } |
                    Select-Object -First 1
                $parameterAttribute.Mandatory | Should -BeTrue
            }
            $command.Parameters.DisabledTests.ParameterType | Should -Be ([hashtable[]])
            $command.Parameters.TestType.ParameterType | Should -Be ([string])
            $command.Parameters.AlToolPath.ParameterType | Should -Be ([string])
            $command.Parameters.ContainsKey('CoverageMode') | Should -BeFalse
            $command.Parameters.CoverageOutputPath.ParameterType | Should -Be ([string])
            $command.Parameters.CoverageFormats.ParameterType | Should -Be ([string[]])
            $command.Parameters.CoverageSourceRoots.ParameterType | Should -Be ([string[]])
            $command.Parameters.CoverageAppPaths.ParameterType | Should -Be ([string[]])
            $command.Parameters.CoverageIsComplete.ParameterType | Should -Be ([ref])
        }

        It 'Rejects calls that omit required parameter <ParameterName>' -TestCases @(
            @{ ParameterName = 'ContainerName' }
            @{ ParameterName = 'Credential' }
            @{ ParameterName = 'ExtensionId' }
            @{ ParameterName = 'JUnitResultFileName' }
        ) {
            param($ParameterName)

            $parameterExpressions = [ordered]@{
                ContainerName       = "-ContainerName 'test'"
                Credential          = '-Credential $credential'
                ExtensionId         = "-ExtensionId '$($script:requiredParameterExtensionId)'"
                JUnitResultFileName = "-JUnitResultFileName '$($script:requiredParameterResultFile)'"
            }
            $null = $parameterExpressions.Remove($ParameterName)
            $escapedModulePath = $script:requiredParameterModulePath.Replace("'", "''")
            $childScript = @"
`$ErrorActionPreference = 'Stop'
Import-Module '$escapedModulePath' -Force
`$credential = New-Object System.Management.Automation.PSCredential(
    'admin',
    (ConvertTo-SecureString 'password' -AsPlainText -Force)
)
Invoke-AlToolTestRun $($parameterExpressions.Values -join ' ')
"@
            $encodedScript = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
            $standardOutputPath = Join-Path $TestDrive "$ParameterName-stdout.txt"
            $standardErrorPath = Join-Path $TestDrive "$ParameterName-stderr.txt"

            $process = Start-Process -FilePath $script:requiredParameterPowerShell -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encodedScript
            ) -RedirectStandardOutput $standardOutputPath -RedirectStandardError $standardErrorPath -Wait -PassThru
            $bindingOutput = @(
                Get-Content -LiteralPath $standardOutputPath -Raw -ErrorAction SilentlyContinue
                Get-Content -LiteralPath $standardErrorPath -Raw -ErrorAction SilentlyContinue
            ) -join "`n"

            $process.ExitCode | Should -Not -Be 0
            $bindingOutput | Should -Match ([regex]::Escape($ParameterName))
        }

        It 'Rejects a blank JUnitResultFileName' -TestCases @(
            @{ Value = $null }
            @{ Value = '' }
            @{ Value = ' ' }
        ) {
            param($Value)

            {
                Invoke-AlToolTestRun -ContainerName 'test' -Credential $script:requiredParameterCredential `
                    -ExtensionId $script:requiredParameterExtensionId -JUnitResultFileName $Value
            } | Should -Throw
        }
    }

    Context 'Invoke-AlToolTestRun batch behavior' {
        BeforeEach {
            $script:testRunCredential = New-Object System.Management.Automation.PSCredential(
                'admin',
                (ConvertTo-SecureString 'password' -AsPlainText -Force)
            )
            $script:testRunParameters = @{
                ContainerName       = 'test'
                Credential          = $script:testRunCredential
                ExtensionId         = [Guid]::NewGuid().ToString()
                AppName             = 'Test App'
                AlToolPath          = Join-Path $TestDrive 'al'
                JUnitResultFileName = Join-Path $TestDrive 'TestResults.xml'
            }
            $script:testRunCodeunit = [PSCustomObject]@{
                Id    = 130001
                Name  = 'My Tests'
                Tests = @('TestOne')
            }
            Remove-Item -LiteralPath (Join-Path $TestDrive 'TestResults.xml') -Force -ErrorAction SilentlyContinue

            Mock -ModuleName AlToolTestRunner Get-AlToolConnection {
                return @{ Server = 'http://test'; ServerInstance = 'BC'; Port = 7049 }
            }
            Mock -ModuleName AlToolTestRunner Get-AlToolCompany { return 'CRONUS' }
            Mock -ModuleName AlToolTestRunner Get-AlToolTestCodeunits { return @($script:testRunCodeunit) }
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{ '130001' = @(
                            @{ MethodName = 'TestOne'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' }
                        ) }
                    Succeeded     = $true
                    ElapsedSec    = 0.1
                    Coverage      = $null
                    Warnings      = @()
                    CoverageError = ""
                }
            }
            Mock -ModuleName AlToolTestRunner OutputWarning {}
            Mock -ModuleName AlToolTestRunner Write-Host {}
        }

        It 'Creates a new testsuites document when the result file does not exist' {
            $junitFile = $script:testRunParameters.JUnitResultFileName
            Test-Path -LiteralPath $junitFile | Should -BeFalse

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            [xml] $junit = Get-Content -LiteralPath $junitFile -Raw -Encoding UTF8
            $junit.DocumentElement.LocalName | Should -Be 'testsuites'
            $junit.SelectNodes('testsuites/testsuite').Count | Should -Be 1
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='TestOne']") | Should -Not -BeNullOrEmpty
        }

        It 'Accepts an omitted app name and omits the optional JUnit appName property' {
            $null = $script:testRunParameters.Remove('AppName')

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            [xml] $junit = Get-Content -LiteralPath $script:testRunParameters.JUnitResultFileName -Raw -Encoding UTF8
            $junit.SelectSingleNode("testsuites/testsuite/properties/property[@name='extensionid']") |
                Should -Not -BeNullOrEmpty
            $junit.SelectSingleNode("testsuites/testsuite/properties/property[@name='appName']") |
                Should -BeNullOrEmpty
        }

        It 'Resolves AlTool through the shared helper when a direct call omits the path' {
            $null = $script:testRunParameters.Remove('AlToolPath')
            Mock -ModuleName AlToolTestRunner GetAlToolPath {
                return 'C:\dotnet-tools\al.exe'
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            Should -Invoke -ModuleName AlToolTestRunner GetAlToolPath -Times 1 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 1 -Exactly -ParameterFilter {
                $AlToolPath -eq 'C:\dotnet-tools\al.exe'
            }
        }

        It 'Uses a supplied full AlTool path without resolving it again' {
            $script:testRunParameters.AlToolPath = 'D:\shared-tools\al.exe'

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 1 -Exactly -ParameterFilter {
                $AlToolPath -eq 'D:\shared-tools\al.exe'
            }
        }

        It 'Writes complete empty BC JSON when no runnable codeunits are discovered' {
            $coverageOutputPath = Join-Path (Join-Path $TestDrive 'CodeCoverage') 'empty-bc-json'
            New-Item -Path $coverageOutputPath -ItemType Directory -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $coverageOutputPath 'coverage.bc.json') `
                -Value '{"stale":true}' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $coverageOutputPath 'coverage.cobertura.xml') `
                -Value '<stale />' -Encoding UTF8
            $script:testRunParameters.CoverageOutputPath = $coverageOutputPath
            $script:testRunParameters.CoverageFormats = @('bc-json')
            $coverageIsComplete = $null
            $script:testRunParameters.CoverageIsComplete = [ref] $coverageIsComplete
            Mock -ModuleName AlToolTestRunner Get-AlToolTestCodeunits { return @() }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            $coverageIsComplete | Should -BeTrue
            $reportPath = Join-Path $coverageOutputPath 'coverage.bc.json'
            Test-Path -LiteralPath $reportPath -PathType Leaf | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $coverageOutputPath 'coverage.cobertura.xml') |
                Should -BeFalse
            $report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 |
                ConvertFrom-Json
            $report.schemaVersion | Should -Be '1.0'
            $report.coverageMode | Should -Be 'line'
            $report.complete | Should -BeTrue
            foreach ($property in @('diagnostics', 'sources', 'tests', 'procedureEdges', 'methods', 'lines')) {
                @($report.$property).Count | Should -Be 0
            }
            Test-Path -LiteralPath $script:testRunParameters.JUnitResultFileName | Should -BeFalse
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 0 -Exactly
        }

        It 'Writes valid empty BC JSON and Cobertura when both formats are requested' {
            $coverageOutputPath = Join-Path (Join-Path $TestDrive 'CodeCoverage') 'empty-both'
            $script:testRunParameters.CoverageOutputPath = $coverageOutputPath
            $script:testRunParameters.CoverageFormats = @('bc-json', 'cobertura')
            $coverageIsComplete = $null
            $script:testRunParameters.CoverageIsComplete = [ref] $coverageIsComplete
            Mock -ModuleName AlToolTestRunner Get-AlToolTestCodeunits { return @() }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            $coverageIsComplete | Should -BeTrue
            [xml] $cobertura = Get-Content -LiteralPath (
                Join-Path $coverageOutputPath 'coverage.cobertura.xml'
            ) -Raw -Encoding UTF8
            $cobertura.DocumentElement.LocalName | Should -Be 'coverage'
            $cobertura.coverage.'line-rate' | Should -Be '1'
            $cobertura.coverage.'lines-covered' | Should -Be '0'
            $cobertura.coverage.'lines-valid' | Should -Be '0'
            $cobertura.SelectSingleNode('/coverage/sources') | Should -Not -BeNullOrEmpty
            $cobertura.SelectSingleNode('/coverage/packages') | Should -Not -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $coverageOutputPath 'coverage.bc.json') |
                Should -BeTrue
            Test-Path -LiteralPath $script:testRunParameters.JUnitResultFileName | Should -BeFalse
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 0 -Exactly
        }

        It 'Preserves the no-codeunit behavior when coverage is not requested' {
            $coverageOutputPath = Join-Path (Join-Path $TestDrive 'CodeCoverage') 'not-requested'
            Mock -ModuleName AlToolTestRunner Get-AlToolTestCodeunits { return @() }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            Test-Path -LiteralPath $coverageOutputPath | Should -BeFalse
            Test-Path -LiteralPath $script:testRunParameters.JUnitResultFileName | Should -BeFalse
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner Get-AlToolConnection -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner Get-AlToolCompany -Times 0 -Exactly
        }

        It 'Returns incomplete coverage state and logs only top-level warnings' {
            $coverageOutputPath = Join-Path (Join-Path $TestDrive 'CodeCoverage') 'test-run'
            $script:coverageAppPath = Join-Path $TestDrive 'Coverage.app'
            Set-Content -LiteralPath $script:coverageAppPath -Value 'coverage-app' -Encoding UTF8
            $script:testRunParameters.CoverageOutputPath = $coverageOutputPath
            $script:testRunParameters.CoverageFormats = @('bc-json')
            $script:testRunParameters.CoverageSourceRoots = @((Join-Path $TestDrive 'App'))
            $script:testRunParameters.CoverageAppPaths = @($script:coverageAppPath)
            $coverageIsComplete = $null
            $script:testRunParameters.CoverageIsComplete = [ref] $coverageIsComplete
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{ '130001' = @(
                            @{ MethodName = 'TestOne'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' }
                        ) }
                    Succeeded  = $true
                    ElapsedSec = 0.1
                    Coverage   = @{
                        Diagnostics = @(
                            'No source file was found for AL object 5:130002.',
                            'source note'
                        )
                        IsComplete  = $false
                    }
                    Warnings      = @('tool warning')
                    CoverageError = ""
                }
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            $coverageIsComplete | Should -BeFalse
            Should -Invoke -ModuleName AlToolTestRunner OutputWarning -Times 1 -Exactly -ParameterFilter {
                $message -like '*tool warning*'
            }
            Should -Invoke -ModuleName AlToolTestRunner OutputWarning -Times 0 -Exactly -ParameterFilter {
                $message -like '*130002*' -or $message -like '*source note*'
            }
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 1 -Exactly -ParameterFilter {
                @($CoverageAppPaths).Count -eq 1 -and $CoverageAppPaths[0] -eq $script:coverageAppPath
            }
        }

        It 'Returns complete coverage state independently of failed tests' {
            $coverageOutputPath = Join-Path (Join-Path $TestDrive 'CodeCoverage') 'failed-tests'
            $script:testRunParameters.CoverageOutputPath = $coverageOutputPath
            $script:testRunParameters.CoverageFormats = @('bc-json')
            $coverageIsComplete = $null
            $script:testRunParameters.CoverageIsComplete = [ref] $coverageIsComplete
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{ '130001' = @(
                            @{ MethodName = 'TestOne'; Outcome = 'Fail'; Ms = 1; Message = 'failed'; Stacktrace = '' }
                        ) }
                    Succeeded  = $false
                    ElapsedSec = 0.1
                    Coverage   = @{
                        Diagnostics = @()
                        IsComplete  = $true
                    }
                    Warnings      = @()
                    CoverageError = ""
                }
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeFalse

            $coverageIsComplete | Should -BeTrue
        }

        It 'Writes JUnit before surfacing a supported-server coverage failure' {
            $script:testRunParameters.CoverageOutputPath = Join-Path $TestDrive 'failed-coverage'
            $script:testRunParameters.CoverageFormats = @('bc-json')
            $coverageIsComplete = $true
            $script:testRunParameters.CoverageIsComplete = [ref] $coverageIsComplete
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results       = @{ '130001' = @(
                            @{ MethodName = 'TestOne'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' }
                        ) }
                    Succeeded     = $true
                    ElapsedSec    = 0.1
                    Coverage      = $null
                    Warnings      = @()
                    CoverageError = 'AlTool coverage failure. Structured coverage data was missing.'
                }
            }

            { Invoke-AlToolTestRun @script:testRunParameters } |
                Should -Throw '*AlTool coverage failure*'

            $coverageIsComplete | Should -BeNullOrEmpty
            [xml] $junit = Get-Content -LiteralPath $script:testRunParameters.JUnitResultFileName `
                -Raw -Encoding UTF8
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='TestOne']") |
                Should -Not -BeNullOrEmpty
        }

        It 'Runs all codeunits for an app in exactly one batch' {
            $script:testRunParameters.TestType = 'UnitTest'
            $secondCodeunit = [PSCustomObject]@{ Id = 130002; Name = 'Other Tests'; Tests = @('TestTwo') }
            Mock -ModuleName AlToolTestRunner Get-AlToolTestCodeunits {
                return @($script:testRunCodeunit, $secondCodeunit)
            }
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{
                        '130001' = @(@{ MethodName = 'TestOne'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' })
                        '130002' = @(@{ MethodName = 'TestTwo'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' })
                    }
                    Succeeded     = $true
                    ElapsedSec    = 0.1
                    Coverage      = $null
                    Warnings      = @()
                    CoverageError = ""
                }
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            Should -Invoke -ModuleName AlToolTestRunner Get-AlToolTestCodeunits -Times 1 -Exactly -ParameterFilter {
                $ContainerName -eq 'test' -and
                $Credential.UserName -eq 'admin' -and
                $ExtensionId -eq $script:testRunParameters.ExtensionId -and
                $Tenant -eq 'default' -and
                $TestType -eq 'UnitTest' -and
                $DisabledTests.Count -eq 0
            }
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 1 -Exactly -ParameterFilter {
                $Codeunits.Count -eq 2 -and
                "$($Codeunits[0].Id)" -eq '130001' -and
                "$($Codeunits[1].Id)" -eq '130002'
            }
        }

        It 'Keeps pass, fail, and skip outcomes from the single batch' {
            $script:testRunCodeunit.Tests = @('Passing', 'Failing', 'Skipped')
            $junitFile = Join-Path $TestDrive 'TestResults.xml'
            $script:testRunParameters.JUnitResultFileName = $junitFile
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{ '130001' = @(
                            @{ MethodName = 'Passing'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' },
                            @{ MethodName = 'Failing'; Outcome = 'Fail'; Ms = 2; Message = 'primary failure'; Stacktrace = 'stack' },
                            @{ MethodName = 'Skipped'; Outcome = 'Skip'; Ms = 0; Message = ''; Stacktrace = '' }
                        ) }
                    Succeeded     = $false
                    ElapsedSec    = 0.1
                    Coverage      = $null
                    Warnings      = @()
                    CoverageError = ""
                }
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeFalse

            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 1 -Exactly
            [xml] $junit = Get-Content -Path $junitFile -Raw
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='Passing']/failure") | Should -BeNullOrEmpty
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='Failing']/failure").GetAttribute('message') |
                Should -BeExactly 'Test failed'
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='Skipped']/skipped") | Should -Not -BeNullOrEmpty
        }

        It 'Turns a partial valid batch into a final missing-result JUnit failure' {
            $script:testRunCodeunit.Tests = @('Reported', 'Missing')
            $junitFile = Join-Path $TestDrive 'TestResults.xml'
            $script:testRunParameters.JUnitResultFileName = $junitFile
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{ '130001' = @(
                            @{ MethodName = 'Reported'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' }
                        ) }
                    Succeeded     = $false
                    ElapsedSec    = 0.1
                    Coverage      = $null
                    Warnings      = @()
                    CoverageError = ""
                }
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeFalse

            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 1 -Exactly
            [xml] $junit = Get-Content -Path $junitFile -Raw
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='Reported']/failure") | Should -BeNullOrEmpty
            $missingFailure = $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='Missing']/failure")
            $missingFailure.GetAttribute('message') | Should -Be 'No result produced by al runtests'
        }

        It 'Reports a failed batch envelope after preserving complete JUnit results' {
            $junitFile = Join-Path $TestDrive 'TestResults.xml'
            $script:testRunParameters.JUnitResultFileName = $junitFile
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{ '130001' = @(
                            @{ MethodName = 'TestOne'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' }
                        ) }
                    Succeeded     = $false
                    ElapsedSec    = 0.1
                    Coverage      = $null
                    Warnings      = @()
                    CoverageError = ""
                }
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeFalse

            [xml] $junit = Get-Content -Path $junitFile -Raw
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='TestOne']") | Should -Not -BeNullOrEmpty
            $junit.SelectSingleNode("testsuites/testsuite/testcase[@name='TestOne']/failure") | Should -BeNullOrEmpty
        }

        It 'Emits exact duplicate results and includes a duplicate failure in allPassed' {
            $script:testRunCodeunit.Tests = @('Duplicate')
            $junitFile = Join-Path $TestDrive 'TestResults.xml'
            $script:testRunParameters.JUnitResultFileName = $junitFile
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                return @{
                    Results    = @{ '130001' = @(
                            @{ MethodName = 'Duplicate'; Outcome = 'Pass'; Ms = 1; Message = ''; Stacktrace = '' },
                            @{ MethodName = 'Duplicate'; Outcome = 'Fail'; Ms = 2; Message = 'second occurrence failed'; Stacktrace = 'stack' }
                        ) }
                    Succeeded     = $false
                    ElapsedSec    = 0.1
                    Coverage      = $null
                    Warnings      = @()
                    CoverageError = ""
                }
            }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeFalse

            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 1 -Exactly
            [xml] $junit = Get-Content -Path $junitFile -Raw
            $cases = @($junit.SelectNodes("testsuites/testsuite/testcase[@name='Duplicate']"))
            $cases.Count | Should -Be 2
            @($cases | Where-Object { $null -ne $_.SelectSingleNode('failure') }).Count | Should -Be 1
            $cases[1].SelectSingleNode('failure').GetAttribute('message') | Should -BeExactly 'Test failed'
            $junit.SelectNodes("testsuites/testsuite/testcase/failure[@message='No result produced by al runtests']").Count |
                Should -Be 0
        }

        It 'Clears runtime credentials when batch execution fails' {
            $previousUserName = $env:BC_SERVER_USERNAME
            $previousPassword = $env:BC_SERVER_PASSWORD
            Mock -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch {
                throw 'batch failed'
            }

            try {
                { Invoke-AlToolTestRun @script:testRunParameters } | Should -Throw '*batch failed*'
                Test-Path Env:\BC_SERVER_USERNAME | Should -BeFalse
                Test-Path Env:\BC_SERVER_PASSWORD | Should -BeFalse
            }
            finally {
                if ($null -ne $previousUserName) {
                    $env:BC_SERVER_USERNAME = $previousUserName
                }
                if ($null -ne $previousPassword) {
                    $env:BC_SERVER_PASSWORD = $previousPassword
                }
            }
        }

        It 'Clears runtime credentials after successful batch execution' {
            $previousUserName = $env:BC_SERVER_USERNAME
            $previousPassword = $env:BC_SERVER_PASSWORD
            try {
                Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue
                Test-Path Env:\BC_SERVER_USERNAME | Should -BeFalse
                Test-Path Env:\BC_SERVER_PASSWORD | Should -BeFalse
            }
            finally {
                if ($null -eq $previousUserName) {
                    Remove-Item Env:\BC_SERVER_USERNAME -ErrorAction SilentlyContinue
                }
                else {
                    $env:BC_SERVER_USERNAME = $previousUserName
                }
                if ($null -eq $previousPassword) {
                    Remove-Item Env:\BC_SERVER_PASSWORD -ErrorAction SilentlyContinue
                }
                else {
                    $env:BC_SERVER_PASSWORD = $previousPassword
                }
            }
        }

        It 'Skips AlTool when enumeration finds no enabled codeunits' {
            Mock -ModuleName AlToolTestRunner Get-AlToolTestCodeunits { return @() }

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 0 -Exactly
        }

        It 'Preserves a valid existing testsuites document and appends the next app suite' {
            $junitFile = Join-Path $TestDrive 'TestResults.xml'
            $script:testRunParameters.JUnitResultFileName = $junitFile

            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue
            [xml] $firstDocument = Get-Content -LiteralPath $junitFile -Raw -Encoding UTF8
            $firstSuiteXml = $firstDocument.SelectSingleNode('testsuites/testsuite').OuterXml

            $script:testRunParameters.AppName = 'Second Test App'
            Invoke-AlToolTestRun @script:testRunParameters | Should -BeTrue

            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 2 -Exactly
            [xml] $junit = Get-Content -LiteralPath $junitFile -Raw -Encoding UTF8
            $suites = @($junit.SelectNodes('testsuites/testsuite'))
            $suites.Count | Should -Be 2
            $suites[0].OuterXml | Should -Be $firstSuiteXml
            $junit.SelectNodes('testsuites/testsuite/testcase').Count | Should -Be 2
        }

        It 'Fails on malformed accumulated JUnit without replacing the file' {
            $junitFile = $script:testRunParameters.JUnitResultFileName
            $originalContent = '<testsuites><testsuite name="Earlier">'
            Set-Content -LiteralPath $junitFile -Value $originalContent -Encoding UTF8 -NoNewline

            $loadMessage = try {
                Invoke-AlToolTestRun @script:testRunParameters
                ''
            }
            catch {
                $_.Exception.Message
            }

            $loadMessage | Should -Match 'Could not load existing JUnit file'
            $loadMessage | Should -Match ([regex]::Escape($junitFile))
            Get-Content -LiteralPath $junitFile -Raw -Encoding UTF8 | Should -Be $originalContent
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner OutputWarning -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner Write-Host -Times 0 -Exactly -ParameterFilter {
                "$Object" -like '*starting fresh*'
            }
        }

        It 'Fails on an unexpected accumulated JUnit root without replacing the file' {
            $junitFile = $script:testRunParameters.JUnitResultFileName
            $originalContent = '<root><testsuite name="Earlier" /></root>'
            Set-Content -LiteralPath $junitFile -Value $originalContent -Encoding UTF8 -NoNewline

            $loadMessage = try {
                Invoke-AlToolTestRun @script:testRunParameters
                ''
            }
            catch {
                $_.Exception.Message
            }

            $loadMessage | Should -Match 'Existing JUnit file'
            $loadMessage | Should -Match ([regex]::Escape($junitFile))
            $loadMessage | Should -Match "expected a 'testsuites' root element"
            Get-Content -LiteralPath $junitFile -Raw -Encoding UTF8 | Should -Be $originalContent
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner OutputWarning -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner Write-Host -Times 0 -Exactly -ParameterFilter {
                "$Object" -like '*starting fresh*'
            }
        }

        It 'Fails with file context when the accumulated JUnit path cannot be read as a file' {
            $junitPath = Join-Path $TestDrive 'UnreadableResults'
            New-Item -ItemType Directory -Path $junitPath | Out-Null
            $script:testRunParameters.JUnitResultFileName = $junitPath

            $loadMessage = try {
                Invoke-AlToolTestRun @script:testRunParameters
                ''
            }
            catch {
                $_.Exception.Message
            }

            $loadMessage | Should -Match 'Could not load existing JUnit file'
            $loadMessage | Should -Match ([regex]::Escape($junitPath))
            Test-Path -LiteralPath $junitPath -PathType Container | Should -BeTrue
            Should -Invoke -ModuleName AlToolTestRunner Invoke-AlRunTestsBatch -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner OutputWarning -Times 0 -Exactly
            Should -Invoke -ModuleName AlToolTestRunner Write-Host -Times 0 -Exactly -ParameterFilter {
                "$Object" -like '*starting fresh*'
            }
        }
    }

    Context 'Add-JUnitTestSuite' {
        InModuleScope AlToolTestRunner {
        BeforeEach {
            $script:doc = New-Object System.Xml.XmlDocument
            $script:doc.AppendChild($script:doc.CreateXmlDeclaration("1.0", "UTF-8", $null)) | Out-Null
            $script:suites = $script:doc.CreateElement("testsuites")
            $script:doc.AppendChild($script:suites) | Out-Null
        }

        It 'Writes a passing suite with correct counts and no failure nodes' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $methodResults = @(
                @{ MethodName = 'TestA'; Outcome = 'Pass'; Ms = 10; Message = ''; Stacktrace = '' }
            )

            $failed = Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('TestA') -MethodResults $methodResults -ExtensionId 'ext-id' -AppName 'MyApp' `
                -Hostname 'host'

            $failed | Should -Be 0
            $suite = $script:suites.SelectSingleNode('testsuite')
            $suite.GetAttribute('name') | Should -Be '130001 My Tests'
            $suite.GetAttribute('tests') | Should -Be '1'
            $suite.GetAttribute('failures') | Should -Be '0'
            $suite.GetAttribute('time') | Should -Be '0.01'
            $suite.SelectNodes('testcase/failure').Count | Should -Be 0
        }

        It 'Marks a requested method with no result as a failure' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }

            $failed = Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('MissingTest') -MethodResults @() -ExtensionId 'ext-id' -AppName 'MyApp' `
                -Hostname 'host'

            $failed | Should -Be 1
            $suite = $script:suites.SelectSingleNode('testsuite')
            $suite.GetAttribute('failures') | Should -Be '1'
            $suite.SelectSingleNode('testcase/failure').GetAttribute('message') | Should -Match 'No result produced'
        }

        It 'Records a failing method with its message and exact diagnostic output' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $diagnosticText = "line1; detail & context <tag>`nAL Callstack:`nline2 > expected"
            $methodResults = @(
                @{ MethodName = 'TestA'; Outcome = 'Fail'; Ms = 4; Message = 'boom'; Stacktrace = $diagnosticText }
            )

            $failed = Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('TestA') -MethodResults $methodResults -ExtensionId 'ext-id' -AppName 'MyApp' `
                -Hostname 'host'

            $failed | Should -Be 1
            $failureNode = $script:suites.SelectSingleNode('testsuite/testcase/failure')
            $failureNode.GetAttribute('message') | Should -BeExactly 'Test failed'
            $failureNode.InnerText | Should -BeExactly $diagnosticText

            $serialized = $script:doc.OuterXml
            $serialized | Should -Match '&amp;'
            $serialized | Should -Match '&lt;tag&gt;'
            ([xml] $serialized).SelectSingleNode('testsuites/testsuite/testcase/failure').InnerText |
                Should -BeExactly $diagnosticText
        }

        It 'Uses a stable failure message and safe body for empty diagnostic output' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $methodResults = @(
                @{ MethodName = 'TestA'; Outcome = 'Fail'; Ms = 4; Message = 'ignored'; Stacktrace = '' }
            )

            Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('TestA') -MethodResults $methodResults -ExtensionId 'ext' -AppName 'app' -Hostname 'host' | Out-Null

            $failureNode = $script:suites.SelectSingleNode('testsuite/testcase/failure')
            $failureNode.GetAttribute('message') | Should -BeExactly 'Test failed'
            $failureNode.InnerText | Should -BeExactly ''
        }

        It 'Uses a stable failure message and preserves whitespace-only diagnostic output' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $diagnosticText = "`n  `n"
            $methodResults = @(
                @{ MethodName = 'TestA'; Outcome = 'Fail'; Ms = 4; Message = 'ignored'; Stacktrace = $diagnosticText }
            )

            Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('TestA') -MethodResults $methodResults -ExtensionId 'ext' -AppName 'app' -Hostname 'host' | Out-Null

            $failureNode = $script:suites.SelectSingleNode('testsuite/testcase/failure')
            $failureNode.GetAttribute('message') | Should -BeExactly 'Test failed'
            $failureNode.InnerText | Should -BeExactly $diagnosticText
        }

        It 'Records skipped methods in the suite count' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $methodResults = @(
                @{ MethodName = 'TestA'; Outcome = 'Skip'; Ms = 0; Message = ''; Stacktrace = '' }
            )

            $failed = Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('TestA') -MethodResults $methodResults -ExtensionId 'ext-id' -AppName 'MyApp' `
                -Hostname 'host'

            $failed | Should -Be 0
            $suite = $script:suites.SelectSingleNode('testsuite')
            $suite.GetAttribute('tests') | Should -Be '1'
            $suite.GetAttribute('skipped') | Should -Be '1'
            $suite.SelectNodes('testcase/skipped').Count | Should -Be 1
        }

        It 'Sets suite time to the sum of available requested method durations' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $methodResults = @(
                @{ MethodName = 'TestA'; Outcome = 'Pass'; Ms = 1250; Message = ''; Stacktrace = '' },
                @{ MethodName = 'TestB'; Outcome = 'Skip'; Ms = 250; Message = ''; Stacktrace = '' }
            )

            Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('TestA', 'TestB', 'MissingTest') -MethodResults $methodResults `
                -ExtensionId 'ext-id' -AppName 'MyApp' -Hostname 'host' | Out-Null

            $suite = $script:suites.SelectSingleNode('testsuite')
            $suite.GetAttribute('time') | Should -Be '1.5'
            $suite.SelectSingleNode("testcase[@name='MissingTest']").GetAttribute('time') | Should -Be '0'
        }

        It 'Emits every decorated data-driven case and preserves nested brackets' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $methodResults = @(
                @{ MethodName = 'DataTest[Case A]'; Outcome = 'Pass'; Ms = 100; Message = ''; Stacktrace = '' },
                @{ MethodName = 'DataTest[Outer[Inner]]'; Outcome = 'Skip'; Ms = 250; Message = ''; Stacktrace = '' }
            )

            $failed = Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('DataTest') -MethodResults $methodResults -ExtensionId 'ext-id' `
                -AppName 'MyApp' -Hostname 'host'

            $failed | Should -Be 0
            $suite = $script:suites.SelectSingleNode('testsuite')
            $suite.GetAttribute('tests') | Should -Be '2'
            $suite.GetAttribute('skipped') | Should -Be '1'
            $suite.GetAttribute('time') | Should -Be '0.35'
            $suite.SelectSingleNode("testcase[@name='DataTest[Case A]']") | Should -Not -BeNullOrEmpty
            $suite.SelectSingleNode("testcase[@name='DataTest[Outer[Inner]]']") | Should -Not -BeNullOrEmpty
            $suite.SelectNodes("testcase/failure[@message='No result produced by al runtests']").Count | Should -Be 0
        }

        It 'Does not let an unrelated decorated result satisfy a requested base method' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $methodResults = @(
                @{ MethodName = 'OtherTest[Case A]'; Outcome = 'Pass'; Ms = 100; Message = ''; Stacktrace = '' },
                @{ MethodName = 'DataTest[]'; Outcome = 'Pass'; Ms = 100; Message = ''; Stacktrace = '' }
            )

            $failed = Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('DataTest') -MethodResults $methodResults -ExtensionId 'ext-id' `
                -AppName 'MyApp' -Hostname 'host'

            $failed | Should -Be 1
            $suite = $script:suites.SelectSingleNode('testsuite')
            $suite.GetAttribute('tests') | Should -Be '1'
            $suite.SelectSingleNode("testcase[@name='DataTest']/failure").GetAttribute('message') |
                Should -Be 'No result produced by al runtests'
            $suite.SelectSingleNode("testcase[@name='OtherTest[Case A]']") | Should -BeNullOrEmpty
            $suite.SelectSingleNode("testcase[@name='DataTest[]']") | Should -BeNullOrEmpty
        }

        It 'Emits every exact duplicate occurrence including mixed outcomes' {
            $codeunit = [PSCustomObject]@{ Id = 130001; Name = 'My Tests' }
            $methodResults = @(
                @{ MethodName = 'Duplicate'; Outcome = 'Pass'; Ms = 100; Message = ''; Stacktrace = '' },
                @{ MethodName = 'Duplicate'; Outcome = 'Fail'; Ms = 200; Message = 'failed duplicate'; Stacktrace = 'line' }
            )

            $failed = Add-JUnitTestSuite -Doc $script:doc -TestSuitesNode $script:suites -Codeunit $codeunit `
                -RequestedMethods @('Duplicate') -MethodResults $methodResults -ExtensionId 'ext-id' `
                -AppName 'MyApp' -Hostname 'host'

            $failed | Should -Be 1
            $suite = $script:suites.SelectSingleNode('testsuite')
            $suite.GetAttribute('tests') | Should -Be '2'
            $suite.GetAttribute('failures') | Should -Be '1'
            $suite.GetAttribute('time') | Should -Be '0.3'
            $suite.SelectNodes("testcase[@name='Duplicate']").Count | Should -Be 2
            $suite.SelectNodes("testcase/failure[@message='No result produced by al runtests']").Count | Should -Be 0
        }
        }
    }
}
