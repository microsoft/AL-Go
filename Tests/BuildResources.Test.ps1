[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock parameters match BCH callback signatures.')]
param()

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot '..\Actions\.Modules\BuildResources.psm1' -Resolve) -Force -DisableNameChecking

Describe 'Build resource ownership' {
    InModuleScope BuildResources {
        BeforeAll {
            function docker { throw 'Unexpected Docker invocation' }
            function New-BcContainer { param($containerName, [string] $containerOwnerId) }
            function Remove-BcContainer { param($containerName, [string] $containerOwnerId) }
            function Run-AlPipeline {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '', Justification = 'The stub matches the BCH command name.')]
                param([string] $containerOwnerId)
            }
        }

        BeforeEach {
            $script:previousEnvironment = @{}
            foreach ($name in @('_ALGoBuildId', 'containerName', 'GITHUB_ENV')) {
                $script:previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            }
            $env:_ALGoBuildId = $null
            $env:containerName = $null
            $env:GITHUB_ENV = Join-Path $TestDrive "$([guid]::NewGuid()).env"
            $script:containerExists = $false
            $script:containerOwnerId = ''
            Mock docker {
                $global:LASTEXITCODE = 0
                if ($args[0] -eq 'container') {
                    $ownershipFilters = @($args | Where-Object { "$_" -like 'label=*' })
                    if ($script:containerExists -and
                        ($ownershipFilters.Count -eq 0 -or
                            ($ownershipFilters.Count -eq 1 -and
                                $ownershipFilters[0] -ceq "label=bccontainerhelper.owner-id=$env:_ALGoBuildId" -and
                                $script:containerOwnerId -ceq $env:_ALGoBuildId))) {
                        'a' * 64
                    }
                }
                else {
                    throw "Unexpected Docker arguments: $args"
                }
            }
            Mock Remove-BcContainer { $script:containerExists = $false }
        }

        AfterEach {
            foreach ($name in $script:previousEnvironment.Keys) {
                [Environment]::SetEnvironmentVariable($name, $script:previousEnvironment[$name])
            }
        }

        It 'Persists a short container name and reuses the full owner identity across actions' {
            Initialize-BuildResources
            $id = $env:_ALGoBuildId
            $name = Get-BuildContainerName
            $id | Should -Match '^[a-f0-9]{32}$'
            $name | Should -Match '^bc[a-f0-9]{12}$'
            $env:containerName | Should -BeExactly $name
            Get-Content -LiteralPath $env:GITHUB_ENV -Encoding UTF8 | Should -Contain "_ALGoBuildId=$id"
            Get-Content -LiteralPath $env:GITHUB_ENV -Encoding UTF8 | Should -Contain "containerName=$name"
            $env:containerName = $null
            Initialize-BuildResources
            $env:_ALGoBuildId | Should -BeExactly $id
            $env:containerName | Should -BeExactly $name
        }

        It 'Gives parallel jobs and reruns different names even in the same project and workflow run' {
            $names = @()
            foreach ($execution in 1..3) {
                $env:_ALGoBuildId = $null
                Initialize-BuildResources
                $names += Get-BuildContainerName
            }
            @($names | Select-Object -Unique).Count | Should -Be 3
        }

        It 'Reuses the persisted job identity in a later PowerShell process' {
            Initialize-BuildResources
            $modulePath = (Get-Module BuildResources).Path.Replace("'", "''")
            $command = "`$ProgressPreference = 'SilentlyContinue'; Import-Module '$modulePath' -DisableNameChecking; Write-Output (`"`$env:_ALGoBuildId|`$env:containerName`")"
            $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $executable = (Get-Process -Id $PID).Path
            $result = & $executable -NoProfile -NonInteractive -EncodedCommand $encodedCommand
            $LASTEXITCODE | Should -Be 0
            $result | Should -BeExactly "$env:_ALGoBuildId|$env:containerName"
        }

        It 'Does not allocate an identity when reading missing or invalid ownership' {
            { Get-BuildContainerName } | Should -Throw '*identity is missing or invalid*'
            Test-Path -LiteralPath $env:GITHUB_ENV | Should -BeFalse
            $env:_ALGoBuildId = '../foreign'
            { Initialize-BuildResources } | Should -Throw '*identity is missing or invalid*'
            Test-Path -LiteralPath $env:GITHUB_ENV | Should -BeFalse
        }

        It 'Rejects a name not assigned to the job before inspecting or removing it' {
            Initialize-BuildResources
            { Remove-BuildContainer -parameters @{ containerName = 'foreign' } } | Should -Throw '*not assigned*'
            Should -Invoke docker -Times 0
            Should -Invoke Remove-BcContainer -Times 0
        }

        It 'Rejects diagnostics for a foreign or unlabelled container even when its short name collides: <OwnerId>' -TestCases @(
            @{ OwnerId = '' }
            @{ OwnerId = 'ffffffffffffffffffffffffffffffff' }
            @{ OwnerId = 'FOREIGN-OWNER' }
        ) {
            param($OwnerId)
            Initialize-BuildResources
            $script:containerExists = $true
            $script:containerOwnerId = $OwnerId
            $parameters = @{ containerName = (Get-BuildContainerName) }
            { Get-OwnedBuildContainer -containerName $parameters.containerName } | Should -Throw '*does not belong*'
            Should -Invoke Remove-BcContainer -Times 0
        }

        It 'Allows diagnostics only when the BCH owner label matches the full job identity' {
            $env:_ALGoBuildId = 'abcdef0123456789abcdef0123456789'
            Initialize-BuildResources
            $script:containerExists = $true
            $script:containerOwnerId = $env:_ALGoBuildId
            Get-OwnedBuildContainer -containerName (Get-BuildContainerName) | Should -BeExactly ('a' * 64)
            $script:containerOwnerId = $env:_ALGoBuildId.ToUpperInvariant()
            { Get-OwnedBuildContainer -containerName (Get-BuildContainerName) } | Should -Throw '*does not belong*'
        }

        It 'Rejects another full owner ID even when shortened container names collide' {
            $env:_ALGoBuildId = '0123456789ab' + ('0' * 20)
            Initialize-BuildResources
            $firstName = Get-BuildContainerName
            $script:containerExists = $true
            $script:containerOwnerId = $env:_ALGoBuildId
            $env:_ALGoBuildId = '0123456789ab' + ('f' * 20)
            Initialize-BuildResources
            Get-BuildContainerName | Should -BeExactly $firstName
            { Get-OwnedBuildContainer -containerName $firstName } | Should -Throw '*does not belong*'
        }

        It 'Delegates removal and ownership enforcement to native BCH' {
            Initialize-BuildResources
            $script:containerExists = $true
            $script:containerOwnerId = $env:_ALGoBuildId
            Remove-BuildContainer -parameters @{ containerName = (Get-BuildContainerName) }
            Should -Invoke Remove-BcContainer -Times 1 -Exactly -ParameterFilter {
                $containerName -eq $env:containerName -and
                $containerOwnerId -ceq $env:_ALGoBuildId
            }
        }

        It 'Passes ownership expectations even when the protected container is absent' {
            Initialize-BuildResources
            Remove-BuildContainer -parameters @{ containerName = (Get-BuildContainerName) }
            Should -Invoke Remove-BcContainer -Times 1 -ParameterFilter {
                $containerOwnerId -ceq $env:_ALGoBuildId
            }
        }

        It 'Propagates native BCH ownership or Docker errors' {
            Initialize-BuildResources
            Mock Remove-BcContainer { throw 'BCH ownership check failed' }
            { Remove-BuildContainer -parameters @{ containerName = (Get-BuildContainerName) } } | Should -Throw '*BCH ownership check failed*'
        }

        It 'Surfaces Docker failures rather than treating an unavailable daemon as an absent container' {
            Initialize-BuildResources
            Mock docker { $global:LASTEXITCODE = 1; 'daemon unavailable' }
            { Get-OwnedBuildContainer -containerName (Get-BuildContainerName) } | Should -Throw '*Unable to find*daemon unavailable*'
            Should -Invoke Remove-BcContainer -Times 0
        }

        It 'Surfaces an inspection failure without removing the container' {
            Initialize-BuildResources
            $script:containerExists = $true
            Mock docker { $global:LASTEXITCODE = 1; 'inspection failed' } -ParameterFilter { $args -contains "label=bccontainerhelper.owner-id=$env:_ALGoBuildId" }
            { Get-OwnedBuildContainer -containerName (Get-BuildContainerName) } | Should -Throw '*Unable to inspect*'
            Should -Invoke Remove-BcContainer -Times 0
        }

        It 'Passes only the job owner ID through native parameters without wrapping callbacks' {
            Initialize-BuildResources
            $createCallback = { param($parameters) New-BcContainer @parameters }
            $removeCallback = { param($parameters) Remove-BcContainer @parameters }
            $pipeline = @{
                NewBcContainer = $createCallback
                RemoveBcContainer = $removeCallback
            }
            $pipeline += Get-BuildContainerParameters
            $pipeline.containerOwnerId | Should -BeOfType ([string])
            $pipeline.containerOwnerId | Should -BeExactly $env:_ALGoBuildId
            $pipeline.Keys.Count | Should -Be 3
            $pipeline.NewBcContainer | Should -Be $createCallback
            $pipeline.RemoveBcContainer | Should -Be $removeCallback
        }

        It 'Fails explicitly on BCH without native ownership support: <Command>' -TestCases @(
            @{ Command = 'Run-AlPipeline' }
            @{ Command = 'New-BcContainer' }
            @{ Command = 'Remove-BcContainer' }
        ) {
            param($Command)
            Initialize-BuildResources
            $script:unsupportedCommand = $Command
            Mock Get-Command {
                $parameters = @{ containerOwnerId = $null }
                if ($Name -eq $script:unsupportedCommand) {
                    $parameters = @{}
                }
                [PSCustomObject]@{ Parameters = $parameters }
            } -ParameterFilter { $Name -in @('Run-AlPipeline', 'New-BcContainer', 'Remove-BcContainer') }
            { Get-BuildContainerParameters } | Should -Throw '*Update BcContainerHelper*'
            Should -Invoke Remove-BcContainer -Times 0
        }

    }
}
