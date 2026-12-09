$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

Describe 'Build resource identity' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\Actions\AL-Go-Helper.ps1' -Resolve)
    }

    BeforeEach {
        $script:previousEnvironment = @{}
        foreach ($name in @('_ALGoBuildId', 'containerName', 'GITHUB_ENV')) {
            $script:previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:_ALGoBuildId = $null
        $env:containerName = $null
        $env:GITHUB_ENV = Join-Path $TestDrive "$([guid]::NewGuid()).env"
    }

    AfterEach {
        foreach ($name in $script:previousEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:previousEnvironment[$name])
        }
    }

    It 'Persists a short container name and reuses the job identity across actions' {
        Initialize-BuildResources
        $id = $env:_ALGoBuildId
        $name = GetContainerName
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
            $names += GetContainerName
        }
        @($names | Select-Object -Unique).Count | Should -Be 3
    }

    It 'Reuses the persisted job identity in a later PowerShell process' {
        Initialize-BuildResources
        $helperPath = (Join-Path $PSScriptRoot '..\Actions\AL-Go-Helper.ps1' -Resolve).Replace("'", "''")
        $command = "`$ProgressPreference = 'SilentlyContinue'; . '$helperPath'; Write-Output (`"`$env:_ALGoBuildId|`$(GetContainerName)`")"
        $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $executable = (Get-Process -Id $PID).Path
        $result = & $executable -NoProfile -NonInteractive -EncodedCommand $encodedCommand
        $LASTEXITCODE | Should -Be 0
        $result | Should -BeExactly "$env:_ALGoBuildId|$env:containerName"
    }

    It 'Does not allocate an identity when reading a missing or invalid job identity' {
        { GetContainerName } | Should -Throw '*identity is missing or invalid*'
        Test-Path -LiteralPath $env:GITHUB_ENV | Should -BeFalse
        $env:_ALGoBuildId = '../foreign'
        { Initialize-BuildResources } | Should -Throw '*identity is missing or invalid*'
        Test-Path -LiteralPath $env:GITHUB_ENV | Should -BeFalse
    }
}
