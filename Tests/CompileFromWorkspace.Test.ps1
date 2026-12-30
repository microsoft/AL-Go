[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock/callback parameters must match function signatures')]
param()

$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

. (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
Import-Module (Join-Path $PSScriptRoot '../Actions/.Modules/CompileFromWorkspace.psm1' -Resolve) -DisableNameChecking -Force

Describe 'CompileFromWorkspace.psm1 Tests' {
    BeforeAll {
        <#
        .SYNOPSIS
            Creates a realistic AL-Go project structure for testing.
        .DESCRIPTION
            Sets up a complete AL-Go project with .AL-Go/settings.json, app folders with app.json files,
            and test folders following the standard AL-Go conventions.

            The created folder structure mirrors a real AL-Go repository:

            BaseFolder/
            ├── .AL-Go/
            │   └── settings.json          # Contains country, appFolders, testFolders, bcptTestFolders
            ├── MyApp/                     # App folder (one per entry in AppFolders)
            │   └── app.json               # App manifest with id, name, publisher, version, dependencies, idRanges
            └── MyApp.Test/                # Test folder (one per entry in TestFolders)
                └── app.json               # Test app manifest

        .PARAMETER BaseFolder
            The root folder where the project structure will be created.
        .PARAMETER ProjectName
            Optional project name for multi-project repos. If empty, creates single-project structure at BaseFolder.
        .PARAMETER AppFolders
            Array of hashtables defining app folders. Each hashtable can have:
            - Name (required): Folder name for the app
            - Id: App GUID (auto-generated if not specified)
            - Publisher: Publisher name (defaults to "Test Publisher")
            - Version: App version (defaults to "1.0.0.0")
        .PARAMETER TestFolders
            Array of hashtables defining test folders. Same structure as AppFolders.
        .PARAMETER Settings
            Additional settings to merge into .AL-Go/settings.json.
        .OUTPUTS
            Returns the project path (BaseFolder or BaseFolder/ProjectName).
        .EXAMPLE
            # Create a simple single-app project
            $projectPath = New-ALGoTestProject -BaseFolder $TestDrive -AppFolders @(
                @{ Name = "MyApp"; Id = "11111111-1111-1111-1111-111111111111"; Version = "1.0.0.0" }
            )
        #>
        function script:New-ALGoTestProject {
            param(
                [Parameter(Mandatory = $true)]
                [string] $BaseFolder,
                [Parameter(Mandatory = $false)]
                [string] $ProjectName = "",
                [Parameter(Mandatory = $false)]
                [array] $AppFolders = @(),
                [Parameter(Mandatory = $false)]
                [array] $TestFolders = @(),
                [Parameter(Mandatory = $false)]
                [hashtable] $Settings = @{}
            )

            $projectPath = if ($ProjectName) { Join-Path $BaseFolder $ProjectName } else { $BaseFolder }
            $alGoFolder = Join-Path $projectPath ".AL-Go"

            New-Item -Path $alGoFolder -ItemType Directory -Force | Out-Null

            $defaultSettings = @{
                country = "us"
                appFolders = @($AppFolders | ForEach-Object { $_['Name'] })
                testFolders = @($TestFolders | ForEach-Object { $_['Name'] })
                bcptTestFolders = @()
            }

            foreach ($key in $Settings.Keys) {
                $defaultSettings[$key] = $Settings[$key]
            }

            $defaultSettings | ConvertTo-Json -Depth 10 | Set-Content -Path (Join-Path $alGoFolder "settings.json") -Encoding UTF8

            foreach ($app in $AppFolders) {
                $appFolder = Join-Path $projectPath $app['Name']
                New-Item -Path $appFolder -ItemType Directory -Force | Out-Null

                $appJson = @{
                    id = if ($app['Id']) { $app['Id'] } else { [guid]::NewGuid().ToString() }
                    name = $app['Name']
                    publisher = if ($app['Publisher']) { $app['Publisher'] } else { "Test Publisher" }
                    version = if ($app['Version']) { $app['Version'] } else { "1.0.0.0" }
                    dependencies = @()
                    platform = "1.0.0.0"
                    application = "22.0.0.0"
                    idRanges = @(@{ from = 50000; to = 50100 })
                }

                $appJson | ConvertTo-Json -Depth 10 | Set-Content -Path (Join-Path $appFolder "app.json") -Encoding UTF8
            }

            foreach ($testApp in $TestFolders) {
                $testFolder = Join-Path $projectPath $testApp['Name']
                New-Item -Path $testFolder -ItemType Directory -Force | Out-Null

                $testAppJson = @{
                    id = if ($testApp['Id']) { $testApp['Id'] } else { [guid]::NewGuid().ToString() }
                    name = $testApp['Name']
                    publisher = if ($testApp['Publisher']) { $testApp['Publisher'] } else { "Test Publisher" }
                    version = if ($testApp['Version']) { $testApp['Version'] } else { "1.0.0.0" }
                    dependencies = @()
                    platform = "1.0.0.0"
                    application = "22.0.0.0"
                    idRanges = @(@{ from = 60000; to = 60100 })
                }

                $testAppJson | ConvertTo-Json -Depth 10 | Set-Content -Path (Join-Path $testFolder "app.json") -Encoding UTF8
            }

            return $projectPath
        }
    }

    Describe 'Get-CodeAnalyzers' {
        It 'Returns empty array when no analyzers are enabled' {
            $settings = @{
                enableCodeCop = $false
                enableAppSourceCop = $false
                enablePerTenantExtensionCop = $false
                enableUICop = $false
            }

            $result = Get-CodeAnalyzers -Settings $settings

            @($result).Count | Should -Be 0
        }

        It 'Returns CodeCop when enableCodeCop is true' {
            $settings = @{
                enableCodeCop = $true
                enableAppSourceCop = $false
                enablePerTenantExtensionCop = $false
                enableUICop = $false
            }

            $result = Get-CodeAnalyzers -Settings $settings

            $result | Should -Contain 'CodeCop'
            @($result).Count | Should -Be 1
        }

        It 'Returns AppSourceCop when enableAppSourceCop is true' {
            $settings = @{
                enableCodeCop = $false
                enableAppSourceCop = $true
                enablePerTenantExtensionCop = $false
                enableUICop = $false
            }

            $result = Get-CodeAnalyzers -Settings $settings

            $result | Should -Contain 'AppSourceCop'
            @($result).Count | Should -Be 1
        }

        It 'Returns PTECop when enablePerTenantExtensionCop is true' {
            $settings = @{
                enableCodeCop = $false
                enableAppSourceCop = $false
                enablePerTenantExtensionCop = $true
                enableUICop = $false
            }

            $result = Get-CodeAnalyzers -Settings $settings

            $result | Should -Contain 'PTECop'
            @($result).Count | Should -Be 1
        }

        It 'Returns UICop when enableUICop is true' {
            $settings = @{
                enableCodeCop = $false
                enableAppSourceCop = $false
                enablePerTenantExtensionCop = $false
                enableUICop = $true
            }

            $result = Get-CodeAnalyzers -Settings $settings

            $result | Should -Contain 'UICop'
            @($result).Count | Should -Be 1
        }

        It 'Returns all analyzers when all are enabled' {
            $settings = @{
                enableCodeCop = $true
                enableAppSourceCop = $true
                enablePerTenantExtensionCop = $true
                enableUICop = $true
            }

            $result = Get-CodeAnalyzers -Settings $settings

            $result | Should -Contain 'CodeCop'
            $result | Should -Contain 'AppSourceCop'
            $result | Should -Contain 'PTECop'
            $result | Should -Contain 'UICop'
            @($result).Count | Should -Be 4
        }
    }

    Describe 'Get-BuildMetadata' {
        It 'Returns GitHub Actions metadata when running in GitHub Actions' {
            $env:GITHUB_ACTIONS = 'true'
            $env:GITHUB_SERVER_URL = 'https://github.com'
            $env:GITHUB_REPOSITORY = 'owner/repo'
            $env:GITHUB_SHA = 'def456'
            $env:GITHUB_RUN_ID = '12345'

            $result = Get-BuildMetadata

            $result.SourceRepositoryUrl | Should -Be 'https://github.com/owner/repo'
            $result.SourceCommit | Should -Be 'def456'
            $result.BuildBy | Should -Be 'AL-Go for GitHub'
            $result.BuildUrl | Should -Be 'https://github.com/owner/repo/actions/runs/12345'
        }

        AfterEach {
            $env:GITHUB_ACTIONS = $null
            $env:GITHUB_SERVER_URL = $null
            $env:GITHUB_REPOSITORY = $null
            $env:GITHUB_SHA = $null
            $env:GITHUB_RUN_ID = $null
        }
    }

    Describe 'Get-ScriptOverrides' {
        BeforeAll {
            # Get-ScriptOverrides is defined in AL-Go-Helper.ps1 (dot-sourced at file scope).
            # Re-dot-source here so it's available inside Pester's It blocks.
            . (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
            # Trace-Information is from TelemetryHelper.psm1 which isn't loaded in tests
            function Trace-Information { param([string]$Message) }
        }

        It 'Returns empty hashtable when no override scripts exist' {
            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'no-overrides') -AppFolders @(
                @{ Name = "MyApp"; Id = "11111111-1111-1111-1111-111111111111" }
            )
            $alGoFolder = Join-Path $projectPath ".AL-Go"

            $result = Get-ScriptOverrides -ALGoFolderName $alGoFolder -OverrideScriptNames @("PreCompileApp", "PostCompileApp")

            $result.Keys | Should -HaveCount 0
        }

        It 'Returns PreCompileApp override when script exists in .AL-Go folder' {
            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'precompile') -AppFolders @(
                @{ Name = "MyApp"; Id = "22222222-2222-2222-2222-222222222222" }
            )
            $alGoFolder = Join-Path $projectPath ".AL-Go"
            Set-Content -Path (Join-Path $alGoFolder 'PreCompileApp.ps1') -Value @'
Param(
    [ValidateSet('app','testApp')]
    [string] $appType,
    [ref] $compilationParams
)
Write-Host "Pre-compile for $appType"
'@

            $result = Get-ScriptOverrides -ALGoFolderName $alGoFolder -OverrideScriptNames @("PreCompileApp", "PostCompileApp")

            $result.PreCompileApp | Should -Not -BeNullOrEmpty
            $result.Keys | Should -Not -Contain 'PostCompileApp'
        }

        It 'Returns PostCompileApp override when script exists in .AL-Go folder' {
            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'postcompile') -AppFolders @(
                @{ Name = "MyApp"; Id = "33333333-3333-3333-3333-333333333333" }
            )
            $alGoFolder = Join-Path $projectPath ".AL-Go"
            Set-Content -Path (Join-Path $alGoFolder 'PostCompileApp.ps1') -Value @'
Param(
    [string[]] $appFiles,
    [ValidateSet('app','testApp')]
    [string] $appType,
    [hashtable] $compilationParams
)
Write-Host "Post-compile: $($appFiles.Count) apps"
'@

            $result = Get-ScriptOverrides -ALGoFolderName $alGoFolder -OverrideScriptNames @("PreCompileApp", "PostCompileApp")

            $result.Keys | Should -Not -Contain 'PreCompileApp'
            $result.PostCompileApp | Should -Not -BeNullOrEmpty
        }

        It 'Returns both overrides when both scripts exist in .AL-Go folder' {
            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'both-overrides') -AppFolders @(
                @{ Name = "MyApp"; Id = "44444444-4444-4444-4444-444444444444" }
            ) -TestFolders @(
                @{ Name = "MyApp.Test"; Id = "55555555-5555-5555-5555-555555555555" }
            )
            $alGoFolder = Join-Path $projectPath ".AL-Go"

            Set-Content -Path (Join-Path $alGoFolder 'PreCompileApp.ps1') -Value @'
Param(
    [ValidateSet('app','testApp')]
    [string] $appType,
    [ref] $compilationParams
)
Write-Host "Pre-compile for $appType"
'@
            Set-Content -Path (Join-Path $alGoFolder 'PostCompileApp.ps1') -Value @'
Param(
    [string[]] $appFiles,
    [ValidateSet('app','testApp')]
    [string] $appType,
    [hashtable] $compilationParams
)
Write-Host "Post-compile: $($appFiles.Count) apps"
'@

            $result = Get-ScriptOverrides -ALGoFolderName $alGoFolder -OverrideScriptNames @("PreCompileApp", "PostCompileApp")

            $result.Keys | Should -Contain 'PreCompileApp'
            $result.Keys | Should -Contain 'PostCompileApp'
        }
    }

    Describe 'Update-AppJsonProperties' {
        BeforeAll {
            . (Join-Path $PSScriptRoot '../Actions/AL-Go-Helper.ps1' -Resolve)
        }

        It 'Updates version with MajorMinorVersion, BuildNumber and RevisionNumber' {
            $projectPath = New-ALGoTestProject -BaseFolder $TestDrive -AppFolders @(
                @{ Name = "MyApp"; Id = "11111111-1111-1111-1111-111111111111"; Version = "1.0.0.0" }
            )
            $appFolder = Join-Path $projectPath "MyApp"

            Update-AppJsonProperties -Folders @($appFolder) -MajorMinorVersion "2.5" -BuildNumber 100 -RevisionNumber 50

            $updatedAppJson = Get-Content -Path (Join-Path $appFolder 'app.json') | ConvertFrom-Json
            $updatedAppJson.version | Should -Be '2.5.100.50'
        }

        It 'Updates only BuildNumber and RevisionNumber when MajorMinorVersion is not provided' {
            $projectPath = New-ALGoTestProject -BaseFolder $TestDrive -AppFolders @(
                @{ Name = "MyApp2"; Id = "22222222-2222-2222-2222-222222222222"; Version = "1.0.0.0" }
            )
            $appFolder = Join-Path $projectPath "MyApp2"

            Update-AppJsonProperties -Folders @($appFolder) -BuildNumber 200 -RevisionNumber 75

            $updatedAppJson = Get-Content -Path (Join-Path $appFolder 'app.json') | ConvertFrom-Json
            $updatedAppJson.version | Should -Be '1.0.200.75'
        }

        It 'Updates only RevisionNumber when BuildNumber is omitted' {
            $projectPath = New-ALGoTestProject -BaseFolder $TestDrive -AppFolders @(
                @{ Name = "MyApp3"; Id = "33333333-3333-3333-3333-333333333333"; Version = "1.0.42.0" }
            )
            $appFolder = Join-Path $projectPath "MyApp3"

            Update-AppJsonProperties -Folders @($appFolder) -RevisionNumber 99

            $updatedAppJson = Get-Content -Path (Join-Path $appFolder 'app.json') | ConvertFrom-Json
            $updatedAppJson.version | Should -Be '1.0.42.99'
        }

        It 'Applies versioning strategy <Strategy> with build number <BuildNumber>' -TestCases @(
            @{ Strategy = 3; BuildNumber = -1; ExpectedAppVersion = '1.2.42.99'; ExpectedTestVersion = '2.3.17.99' }
            @{ Strategy = 0; BuildNumber = 0; ExpectedAppVersion = '1.2.0.99'; ExpectedTestVersion = '2.3.0.99' }
        ) {
            param($Strategy, $BuildNumber, $ExpectedAppVersion, $ExpectedTestVersion)

            $projectPath = New-ALGoTestProject -BaseFolder $TestDrive `
                -AppFolders @(
                    @{ Name = "VersionedApp"; Version = "1.2.42.5" }
                ) `
                -TestFolders @(
                    @{ Name = "VersionedApp.Test"; Version = "2.3.17.8" }
                )
            $appFolder = Join-Path $projectPath "VersionedApp"
            $testFolder = Join-Path $projectPath "VersionedApp.Test"
            $versionNumber = Get-VersionNumber -Settings @{
                versioningStrategy = $Strategy
                appBuild = $BuildNumber
                appRevision = 99
            }

            Update-AppJsonProperties -Folders @($appFolder, $testFolder) `
                -MajorMinorVersion $versionNumber.MajorMinorVersion `
                -BuildNumber $versionNumber.BuildNumber -RevisionNumber $versionNumber.RevisionNumber

            $appJson = Get-Content -Path (Join-Path $appFolder 'app.json') -Encoding UTF8 | ConvertFrom-Json | ConvertTo-HashTable -recurse
            $testJson = Get-Content -Path (Join-Path $testFolder 'app.json') -Encoding UTF8 | ConvertFrom-Json | ConvertTo-HashTable -recurse
            $appJson.version | Should -Be $ExpectedAppVersion
            $testJson.version | Should -Be $ExpectedTestVersion
        }

        It 'Updates multiple app folders in a project' {
            $projectPath = New-ALGoTestProject -BaseFolder $TestDrive -AppFolders @(
                @{ Name = "App1"; Id = "44444444-4444-4444-4444-444444444444"; Version = "1.0.0.0" }
                @{ Name = "App2"; Id = "55555555-5555-5555-5555-555555555555"; Version = "2.0.0.0" }
            )
            $appFolders = @(
                (Join-Path $projectPath "App1"),
                (Join-Path $projectPath "App2")
            )

            Update-AppJsonProperties -Folders $appFolders -MajorMinorVersion "3.0" -BuildNumber 50 -RevisionNumber 10

            $app1Json = Get-Content -Path (Join-Path $projectPath "App1\app.json") | ConvertFrom-Json
            $app2Json = Get-Content -Path (Join-Path $projectPath "App2\app.json") | ConvertFrom-Json

            $app1Json.version | Should -Be '3.0.50.10'
            $app2Json.version | Should -Be '3.0.50.10'
        }

        It 'Updates app and test folders together' {
            $projectPath = New-ALGoTestProject -BaseFolder $TestDrive `
                -AppFolders @(
                    @{ Name = "MainApp"; Id = "66666666-6666-6666-6666-666666666666"; Version = "1.0.0.0" }
                ) `
                -TestFolders @(
                    @{ Name = "MainApp.Test"; Id = "77777777-7777-7777-7777-777777777777"; Version = "1.0.0.0" }
                )

            $allFolders = @(
                (Join-Path $projectPath "MainApp"),
                (Join-Path $projectPath "MainApp.Test")
            )

            Update-AppJsonProperties -Folders $allFolders -MajorMinorVersion "4.0" -BuildNumber 123 -RevisionNumber 456

            $appJson = Get-Content -Path (Join-Path $projectPath "MainApp\app.json") | ConvertFrom-Json
            $testJson = Get-Content -Path (Join-Path $projectPath "MainApp.Test\app.json") | ConvertFrom-Json

            $appJson.version | Should -Be '4.0.123.456'
            $testJson.version | Should -Be '4.0.123.456'
        }
    }

    Describe 'Build-AppsInWorkspace' {
        BeforeAll {
            # Create a mock compiler folder structure
            $script:mockCompilerFolder = Join-Path $TestDrive 'compiler'
            New-Item -Path $script:mockCompilerFolder -ItemType Directory -Force | Out-Null

            # Create a fake altool executable
            $altoolPath = Join-Path $script:mockCompilerFolder 'altool.exe'
            Set-Content -Path $altoolPath -Value "mock"
        }

        It 'Uses default PackageCachePath when not specified' {
            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace {
                param($ALToolPath, $WorkspaceFile, $PackageCachePath, $OutFolder)
                # Verify PackageCachePath defaults to compiler\symbols
                $PackageCachePath | Should -BeLike '*compiler*symbols'
                return @()
            } -ModuleName CompileFromWorkspace

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj1') -AppFolders @(
                @{ Name = "App1"; Id = "11111111-1111-1111-1111-111111111111" }
            )

            Build-AppsInWorkspace -Folders @((Join-Path $projectPath "App1")) -CompilerFolder $script:mockCompilerFolder
        }

        It 'Uses specified PackageCachePath when provided' {
            $customCachePath = Join-Path $TestDrive 'custom-cache'
            New-Item -Path $customCachePath -ItemType Directory -Force | Out-Null

            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace {
                param($ALToolPath, $WorkspaceFile, $PackageCachePath, $OutFolder)
                $PackageCachePath | Should -Be $customCachePath
                return @()
            } -ModuleName CompileFromWorkspace -ParameterFilter { $PackageCachePath -eq $customCachePath }

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj2') -AppFolders @(
                @{ Name = "App2"; Id = "22222222-2222-2222-2222-222222222222" }
            )

            Build-AppsInWorkspace -Folders @((Join-Path $projectPath "App2")) -CompilerFolder $script:mockCompilerFolder -PackageCachePath $customCachePath
        }

        It 'Caps MaxCpuCount to available processor count' {
            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace {
                param($ALToolPath, $WorkspaceFile, $PackageCachePath, $OutFolder, $AssemblyProbingPaths, $Analyzers, $PreprocessorSymbols, $Features, $GenerateReportLayout, $Ruleset, $SourceRepositoryUrl, $SourceCommit, $BuildBy, $BuildUrl, $ReportSuppressedDiagnostics, $EnableExternalRulesets, $MaxCpuCount)
                # MaxCpuCount should be capped to processor count
                $MaxCpuCount | Should -BeLessOrEqual ([System.Environment]::ProcessorCount)
                return @()
            } -ModuleName CompileFromWorkspace

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj3') -AppFolders @(
                @{ Name = "App3"; Id = "33333333-3333-3333-3333-333333333333" }
            )

            Build-AppsInWorkspace -Folders @((Join-Path $projectPath "App3")) -CompilerFolder $script:mockCompilerFolder -MaxCpuCount 9999
        }

        It 'Invokes PreCompileApp script before compilation' {
            $script:preCompileInvoked = $false

            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace { return @() } -ModuleName CompileFromWorkspace

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj4') -AppFolders @(
                @{ Name = "App4"; Id = "44444444-4444-4444-4444-444444444444" }
            )

            $preCompileScript = {
                param($appType, $compilationParams)
                $script:preCompileInvoked = $true
            }

            Build-AppsInWorkspace -Folders @((Join-Path $projectPath "App4")) -CompilerFolder $script:mockCompilerFolder -PreCompileApp $preCompileScript -AppType 'app'

            $script:preCompileInvoked | Should -Be $true
        }

        It 'Invokes PostCompileApp script after compilation' {
            $script:postCompileInvoked = $false

            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace { return @('app1.app', 'app2.app') } -ModuleName CompileFromWorkspace

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj5') -AppFolders @(
                @{ Name = "App5"; Id = "55555555-5555-5555-5555-555555555555" }
            )

            $postCompileScript = {
                param($appFiles, $appType, $compilationParams)
                $script:postCompileInvoked = $true
                @($appFiles).Count | Should -Be 2
            }

            Build-AppsInWorkspace -Folders @((Join-Path $projectPath "App5")) -CompilerFolder $script:mockCompilerFolder -PostCompileApp $postCompileScript -AppType 'app'

            $script:postCompileInvoked | Should -Be $true
        }

        It 'Returns compiled app files from CompileAppsInWorkspace' {
            $expectedApps = @('MyApp_1.0.0.0.app', 'MyApp2_1.0.0.0.app')

            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace { return $expectedApps } -ModuleName CompileFromWorkspace

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj6') -AppFolders @(
                @{ Name = "App6"; Id = "66666666-6666-6666-6666-666666666666" }
            )

            $result = Build-AppsInWorkspace -Folders @((Join-Path $projectPath "App6")) -CompilerFolder $script:mockCompilerFolder

            @($result).Count | Should -Be 2
            $result | Should -Contain 'MyApp_1.0.0.0.app'
            $result | Should -Contain 'MyApp2_1.0.0.0.app'
        }

        It 'Passes analyzers to CompileAppsInWorkspace' {
            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace {
                param($ALToolPath, $WorkspaceFile, $PackageCachePath, $OutFolder, $AssemblyProbingPaths, $Analyzers)
                $Analyzers | Should -Contain 'CodeCop'
                $Analyzers | Should -Contain 'UICop'
                return @()
            } -ModuleName CompileFromWorkspace

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj7') -AppFolders @(
                @{ Name = "App7"; Id = "77777777-7777-7777-7777-777777777777" }
            )

            Build-AppsInWorkspace -Folders @((Join-Path $projectPath "App7")) -CompilerFolder $script:mockCompilerFolder -Analyzers @('CodeCop', 'UICop')
        }

        It 'Accepts bcptApp as AppType for BCPT workspace compilation' {
            Mock Get-ALTool { return (Join-Path $TestDrive 'compiler\altool.exe') } -ModuleName CompileFromWorkspace
            Mock New-WorkspaceFromFolders { } -ModuleName CompileFromWorkspace
            Mock CompileAppsInWorkspace { return @() } -ModuleName CompileFromWorkspace

            $projectPath = New-ALGoTestProject -BaseFolder (Join-Path $TestDrive 'proj-bcpt') -AppFolders @(
                @{ Name = "BcptApp"; Id = "88888888-8888-8888-8888-888888888888" }
            )

            { Build-AppsInWorkspace -Folders @((Join-Path $projectPath "BcptApp")) -CompilerFolder $script:mockCompilerFolder -AppType 'bcptApp' } | Should -Not -Throw
        }
    }

    Describe 'Copy-CompiledAppsToOutput' {
        It 'Returns new files that appeared after compilation' {
            InModuleScope CompileFromWorkspace {
                $packageCache = Join-Path $TestDrive 'cache-copy1'
                $outputFolder = Join-Path $TestDrive 'output-copy1'
                New-Item -Path $packageCache -ItemType Directory -Force | Out-Null

                $filesBefore = @{}

                $appFile = Join-Path $packageCache 'NewApp_1.0.0.0.app'
                Set-Content -Path $appFile -Value 'compiled'

                $result = @(Copy-CompiledAppsToOutput -PackageCachePath $packageCache -OutputFolder $outputFolder -FilesBeforeCompile $filesBefore)

                $result.Count | Should -Be 1
                $result[0] | Should -BeLike '*NewApp_1.0.0.0.app'
                Test-Path (Join-Path $outputFolder 'NewApp_1.0.0.0.app') | Should -Be $true
            }
        }

        It 'Returns modified files with newer timestamps' {
            InModuleScope CompileFromWorkspace {
                $packageCache = Join-Path $TestDrive 'cache-copy2'
                $outputFolder = Join-Path $TestDrive 'output-copy2'
                New-Item -Path $packageCache -ItemType Directory -Force | Out-Null

                $appFile = Join-Path $packageCache 'Existing_1.0.0.0.app'
                Set-Content -Path $appFile -Value 'old'
                $oldTimestamp = (Get-Item $appFile).LastWriteTimeUtc

                $filesBefore = @{ $appFile = $oldTimestamp }

                Start-Sleep -Milliseconds 100
                Set-Content -Path $appFile -Value 'recompiled'

                $result = Copy-CompiledAppsToOutput -PackageCachePath $packageCache -OutputFolder $outputFolder -FilesBeforeCompile $filesBefore

                @($result).Count | Should -Be 1
            }
        }

        It 'Skips unchanged files' {
            InModuleScope CompileFromWorkspace {
                $packageCache = Join-Path $TestDrive 'cache-copy3'
                $outputFolder = Join-Path $TestDrive 'output-copy3'
                New-Item -Path $packageCache -ItemType Directory -Force | Out-Null

                $appFile = Join-Path $packageCache 'Unchanged_1.0.0.0.app'
                Set-Content -Path $appFile -Value 'content'
                $timestamp = (Get-Item $appFile).LastWriteTimeUtc

                $filesBefore = @{ $appFile = $timestamp }

                $result = Copy-CompiledAppsToOutput -PackageCachePath $packageCache -OutputFolder $outputFolder -FilesBeforeCompile $filesBefore

                @($result).Count | Should -Be 0
            }
        }

        It 'Skips copy when PackageCachePath equals OutputFolder' {
            InModuleScope CompileFromWorkspace {
                $sameFolder = Join-Path $TestDrive 'cache-copy4'
                New-Item -Path $sameFolder -ItemType Directory -Force | Out-Null

                $appFile = Join-Path $sameFolder 'App_1.0.0.0.app'
                Set-Content -Path $appFile -Value 'compiled'

                $result = Copy-CompiledAppsToOutput -PackageCachePath $sameFolder -OutputFolder $sameFolder -FilesBeforeCompile @{}

                @($result).Count | Should -Be 1
                Test-Path $appFile | Should -Be $true
            }
        }

        It 'Creates OutputFolder if it does not exist' {
            InModuleScope CompileFromWorkspace {
                $packageCache = Join-Path $TestDrive 'cache-copy5'
                $outputFolder = Join-Path $TestDrive 'output-copy5-new'
                New-Item -Path $packageCache -ItemType Directory -Force | Out-Null

                $appFile = Join-Path $packageCache 'App_1.0.0.0.app'
                Set-Content -Path $appFile -Value 'compiled'

                Test-Path $outputFolder | Should -Be $false

                Copy-CompiledAppsToOutput -PackageCachePath $packageCache -OutputFolder $outputFolder -FilesBeforeCompile @{}

                Test-Path $outputFolder | Should -Be $true
            }
        }
    }

    Describe 'New-BuildOutputFile' {
        It 'Creates build output file from log files' {
            $buildArtifactFolder = Join-Path $TestDrive 'artifacts-build1'
            $logsFolder = Join-Path $buildArtifactFolder 'Logs'
            New-Item -Path $logsFolder -ItemType Directory -Force | Out-Null

            # Create a mock log file
            Set-Content -Path (Join-Path $logsFolder 'compile.log') -Value "[OUT] warning AL0001: Some warning`n[OUT] info AL0002: Some info"

            $outputPath = Join-Path $TestDrive 'BuildOutput1.txt'

            Mock Convert-AlcOutputToAzureDevOps { } -ModuleName CompileFromWorkspace

            $result = New-BuildOutputFile -BuildArtifactFolder $buildArtifactFolder -BuildOutputPath $outputPath -BasePath $TestDrive

            $result | Should -Be $outputPath
            Test-Path $outputPath | Should -Be $true
            $content = Get-Content $outputPath
            $content[0] | Should -Be "AL-Go repository root: $TestDrive"
            $content | Should -Contain 'warning AL0001: Some warning'
        }

        It 'Strips [OUT] prefix from log lines' {
            $buildArtifactFolder = Join-Path $TestDrive 'artifacts-build2'
            $logsFolder = Join-Path $buildArtifactFolder 'Logs'
            New-Item -Path $logsFolder -ItemType Directory -Force | Out-Null

            Set-Content -Path (Join-Path $logsFolder 'compile.log') -Value "[OUT] some output line"

            $outputPath = Join-Path $TestDrive 'BuildOutput2.txt'

            Mock Convert-AlcOutputToAzureDevOps { } -ModuleName CompileFromWorkspace

            New-BuildOutputFile -BuildArtifactFolder $buildArtifactFolder -BuildOutputPath $outputPath

            $content = Get-Content $outputPath
            $content | Should -Contain 'some output line'
            $content | Should -Not -Contain '[OUT] some output line'
        }

        It 'Handles empty artifacts folder with no log files' {
            $buildArtifactFolder = Join-Path $TestDrive 'artifacts-build3'
            New-Item -Path $buildArtifactFolder -ItemType Directory -Force | Out-Null

            $outputPath = Join-Path $TestDrive 'BuildOutput3.txt'

            $result = New-BuildOutputFile -BuildArtifactFolder $buildArtifactFolder -BuildOutputPath $outputPath

            $result | Should -Be $outputPath
            Test-Path $outputPath | Should -Be $true
        }
    }

    Describe 'Get-CustomAnalyzers' {
        It 'Returns empty array when no custom code cops configured' {
            $result = Get-CustomAnalyzers -Settings @{ CustomCodeCops = @() } -CompilerFolder $TestDrive

            @($result).Count | Should -Be 0
        }

        It 'Returns rooted local paths as-is' {
            $rooted = Join-Path $TestDrive 'analyzers/MyAnalyzer.dll'
            $result = Get-CustomAnalyzers -Settings @{ CustomCodeCops = @($rooted) } -CompilerFolder $TestDrive

            @($result).Count | Should -Be 1
            $result | Should -Contain $rooted
        }

        It 'Resolves relative paths against the project folder' {
            $projectFolder = Join-Path $TestDrive 'project-relative'
            New-Item -Path $projectFolder -ItemType Directory -Force | Out-Null

            $settings = @{ CustomCodeCops = @('.alcops/A.dll', '.alcops/B.dll') }
            $result = @(Get-CustomAnalyzers -Settings $settings -CompilerFolder $TestDrive -ProjectFolder $projectFolder)

            $result.Count | Should -Be 2
            foreach ($path in $result) {
                [System.IO.Path]::IsPathRooted($path) | Should -BeTrue
                $path | Should -BeLike "$projectFolder*"
            }
            $result[0] | Should -BeLike '*A.dll'
            $result[1] | Should -BeLike '*B.dll'
        }

        It 'Resolves relative paths even when the analyzer file does not exist yet' {
            # PreCompileApp overrides may download analyzer DLLs after Get-CustomAnalyzers
            # has been called, so resolution must not require the file to exist.
            $projectFolder = Join-Path $TestDrive 'project-missing'
            New-Item -Path $projectFolder -ItemType Directory -Force | Out-Null

            $result = @(Get-CustomAnalyzers `
                -Settings @{ CustomCodeCops = @('.alcops/Not.Yet.Downloaded.dll') } `
                -CompilerFolder $TestDrive `
                -ProjectFolder $projectFolder)

            $result.Count | Should -Be 1
            [System.IO.Path]::IsPathRooted($result[0]) | Should -BeTrue
            $result[0] | Should -BeLike '*Not.Yet.Downloaded.dll'
        }

        It 'Defaults ProjectFolder to the current location when not specified' {
            $projectFolder = Join-Path $TestDrive 'project-default'
            New-Item -Path $projectFolder -ItemType Directory -Force | Out-Null

            Push-Location $projectFolder
            try {
                $result = @(Get-CustomAnalyzers `
                    -Settings @{ CustomCodeCops = @('.alcops/X.dll') } `
                    -CompilerFolder $TestDrive)
            } finally {
                Pop-Location
            }

            $result.Count | Should -Be 1
            $result[0] | Should -BeLike "$projectFolder*X.dll"
        }

        It 'Downloads URL-based analyzers to compiler folder' {
            $compilerFolder = Join-Path $TestDrive 'compiler-analyzers'
            $analyzersBin = Join-Path $compilerFolder 'compiler\extension\bin\Analyzers'
            New-Item -Path $analyzersBin -ItemType Directory -Force | Out-Null

            Mock Invoke-WebRequest {
                param($Uri, $OutFile)
                Set-Content -Path $OutFile -Value 'mock-dll'
            } -ModuleName CompileFromWorkspace

            $result = @(Get-CustomAnalyzers -Settings @{ CustomCodeCops = @('https://example.com/MyAnalyzer.dll') } -CompilerFolder $compilerFolder)

            $result.Count | Should -Be 1
            $result[0] | Should -BeLike '*MyAnalyzer.dll'
        }

        It 'Downloads URL-based analyzers to the flat bin folder when no Analyzers subfolder exists' {
            # Framework-dependent / marketplace-packaged extensions have no Analyzers/ subfolder,
            # so downloads must target the flat bin/ folder instead.
            $compilerFolder = Join-Path $TestDrive 'compiler-flat-layout'
            $binFolder = Join-Path $compilerFolder 'compiler/extension/bin'
            New-Item -Path $binFolder -ItemType Directory -Force | Out-Null

            Mock Invoke-WebRequest {
                param($Uri, $OutFile)
                Set-Content -Path $OutFile -Value 'mock-dll'
            } -ModuleName CompileFromWorkspace

            $result = @(Get-CustomAnalyzers -Settings @{ CustomCodeCops = @('https://example.com/MyAnalyzer.dll') } -CompilerFolder $compilerFolder)

            $result.Count | Should -Be 1
            $result[0] | Should -BeLike '*MyAnalyzer.dll'
            $result[0] | Should -Not -BeLike '*Analyzers*'
            (Split-Path $result[0] -Parent).Replace('/', '\') | Should -Be $binFolder.Replace('/', '\')
        }
    }

    Describe 'Get-AnalyzersForAppType' {
        BeforeAll {
            $script:allAnalyzers = @('CodeCop', 'UICop')
            $script:allCustomAnalyzers = @('C:\Analyzers\MyCop.dll')
        }

        It 'Returns full analyzers for regular apps regardless of enableCodeAnalyzersOnTestApps' {
            foreach ($enabled in @($true, $false)) {
                $result = Get-AnalyzersForAppType -Settings @{ enableCodeAnalyzersOnTestApps = $enabled } -AppType 'app' -Analyzers $allAnalyzers -CustomAnalyzers $allCustomAnalyzers
                @($result.Analyzers) | Should -Be $allAnalyzers
                @($result.CustomAnalyzers) | Should -Be $allCustomAnalyzers
            }
        }

        It 'Returns full analyzers for test apps when enableCodeAnalyzersOnTestApps is true' {
            foreach ($appType in @('testApp', 'bcptApp')) {
                $result = Get-AnalyzersForAppType -Settings @{ enableCodeAnalyzersOnTestApps = $true } -AppType $appType -Analyzers $allAnalyzers -CustomAnalyzers $allCustomAnalyzers
                @($result.Analyzers) | Should -Be $allAnalyzers
                @($result.CustomAnalyzers) | Should -Be $allCustomAnalyzers
            }
        }

        It 'Disables built-in AND custom analyzers for test and BCPT apps when enableCodeAnalyzersOnTestApps is false' {
            foreach ($appType in @('testApp', 'bcptApp')) {
                $result = Get-AnalyzersForAppType -Settings @{ enableCodeAnalyzersOnTestApps = $false } -AppType $appType -Analyzers $allAnalyzers -CustomAnalyzers $allCustomAnalyzers
                @($result.Analyzers).Count | Should -Be 0
                @($result.CustomAnalyzers).Count | Should -Be 0
            }
        }

        It 'Treats a missing enableCodeAnalyzersOnTestApps setting as disabled for test apps' {
            $result = Get-AnalyzersForAppType -Settings @{} -AppType 'testApp' -Analyzers $allAnalyzers -CustomAnalyzers $allCustomAnalyzers
            @($result.Analyzers).Count | Should -Be 0
            @($result.CustomAnalyzers).Count | Should -Be 0
        }
    }

    Describe 'Get-ALTool' {
        It 'Finds altool in the platform-specific subfolder (win32/linux)' {
            $cf = Join-Path $TestDrive 'altool-platform'
            InModuleScope CompileFromWorkspace -Parameters @{ CompilerFolder = $cf } {
                param($CompilerFolder)
                $script:alTool = $null
                $binFolder = Join-Path $CompilerFolder "compiler/extension/bin"
                $toolRelative = if ($IsLinux) { "linux/altool" } else { "win32/altool.exe" }
                $expected = Join-Path $binFolder $toolRelative
                New-Item -Path (Split-Path $expected -Parent) -ItemType Directory -Force | Out-Null
                Set-Content -Path $expected -Value 'tool'
                Set-Content -Path (Join-Path $binFolder 'altool.dll') -Value 'managed tool'

                Get-ALTool -CompilerFolder $CompilerFolder | Should -Be $expected
            }
        }

        It 'Prefers the flat native executable over a framework-dependent DLL' {
            $cf = Join-Path $TestDrive 'altool-flat'
            InModuleScope CompileFromWorkspace -Parameters @{ CompilerFolder = $cf } {
                param($CompilerFolder)
                $script:alTool = $null
                $binFolder = Join-Path $CompilerFolder "compiler/extension/bin"
                $toolRelative = if ($IsLinux) { "altool" } else { "altool.exe" }
                $expected = Join-Path $binFolder $toolRelative
                New-Item -Path (Split-Path $expected -Parent) -ItemType Directory -Force | Out-Null
                Set-Content -Path $expected -Value 'tool'
                Set-Content -Path (Join-Path $binFolder 'altool.dll') -Value 'managed tool'

                Get-ALTool -CompilerFolder $CompilerFolder | Should -Be $expected
            }
        }

        It 'Finds a framework-dependent DLL in the <Layout> layout without a native executable' -TestCases @(
            @{ Layout = 'flat' }
            @{ Layout = 'platform' }
        ) {
            param($Layout)
            InModuleScope CompileFromWorkspace -Parameters @{ CompilerFolder = (Join-Path $TestDrive "altool-dll-$Layout"); Layout = $Layout } {
                param($CompilerFolder, $Layout)
                $script:alTool = $null
                $binFolder = Join-Path $CompilerFolder 'compiler/extension/bin'
                if ($Layout -eq 'platform') {
                    $platform = if ($IsLinux) { 'linux' } else { 'win32' }
                    $binFolder = Join-Path $binFolder $platform
                }
                New-Item -Path $binFolder -ItemType Directory -Force | Out-Null
                $expected = Join-Path $binFolder 'altool.dll'
                Set-Content -Path $expected -Value 'managed tool'

                Get-ALTool -CompilerFolder $CompilerFolder | Should -Be $expected
                Get-ALTool -CompilerFolder $CompilerFolder | Should -Be $expected
            }
        }

        It 'Supports a flat package containing a managed DLL and only a Windows apphost' {
            InModuleScope CompileFromWorkspace -Parameters @{ CompilerFolder = (Join-Path $TestDrive 'altool-windows-apphost') } {
                param($CompilerFolder)
                $script:alTool = $null
                $binFolder = Join-Path $CompilerFolder 'compiler/extension/bin'
                New-Item -Path $binFolder -ItemType Directory -Force | Out-Null
                Set-Content -Path (Join-Path $binFolder 'altool.dll') -Value 'managed tool'
                Set-Content -Path (Join-Path $binFolder 'altool.exe') -Value 'Windows apphost'
                $expected = Join-Path $binFolder $(if ($IsLinux) { 'altool.dll' } else { 'altool.exe' })

                Get-ALTool -CompilerFolder $CompilerFolder | Should -Be $expected
            }
        }

        It 'Throws when no AL tool is found in the compiler folder' {
            $cf = Join-Path $TestDrive 'altool-missing'
            InModuleScope CompileFromWorkspace -Parameters @{ CompilerFolder = $cf } {
                param($CompilerFolder)
                $script:alTool = $null
                New-Item -Path (Join-Path $CompilerFolder "compiler/extension/bin") -ItemType Directory -Force | Out-Null

                { Get-ALTool -CompilerFolder $CompilerFolder } | Should -Throw "*Could not find AL tool in the compiler folder*"
            }
        }
    }

    Describe 'Invoke-ALTool' {
        BeforeAll {
            $script:fakeToolHost = Join-Path $TestDrive 'AL tool host.ps1'
            Set-Content -Path $script:fakeToolHost -Encoding UTF8 -Value @'
# RunAndCheck passes an array to the command; emulate native argument expansion.
$toolArguments = @($args | ForEach-Object { $_ })
if ($toolArguments -contains '--fail') {
    Write-Output 'Tool failed'
    exit 7
}
ConvertTo-Json -InputObject $toolArguments -Compress
exit 0
'@
        }

        It 'Preserves arguments and stdout for a <Kind> tool' -TestCases @(
            @{ Kind = 'native' }
            @{ Kind = 'managed' }
        ) {
            param($Kind)
            InModuleScope CompileFromWorkspace -Parameters @{ HostPath = $script:fakeToolHost; Kind = $Kind; Root = $TestDrive } {
                param($HostPath, $Kind, $Root)
                $script:hostPath = $HostPath
                Mock dotnet {
                    & $script:hostPath @args
                    $global:LASTEXITCODE = $LASTEXITCODE
                }
                $tool = if ($Kind -eq 'managed') { Join-Path $Root 'Compiler with spaces/altool.dll' } else { $HostPath }
                $arguments = @('workspace', 'create', 'Workspace with spaces.code-workspace', 'App with spaces')

                $output = Invoke-ALTool -ALToolPath $tool -Arguments $arguments | ConvertFrom-Json

                $expected = if ($Kind -eq 'managed') { @($tool) + $arguments } else { $arguments }
                $output.Count | Should -Be $expected.Count
                for ($i = 0; $i -lt $expected.Count; $i++) {
                    $output[$i] | Should -BeExactly $expected[$i]
                }
            }
        }

        It 'Propagates a nonzero exit code from a <Kind> tool' -TestCases @(
            @{ Kind = 'native' }
            @{ Kind = 'managed' }
        ) {
            param($Kind)
            InModuleScope CompileFromWorkspace -Parameters @{ HostPath = $script:fakeToolHost; Kind = $Kind } {
                param($HostPath, $Kind)
                $script:hostPath = $HostPath
                Mock dotnet {
                    & $script:hostPath @args
                    $global:LASTEXITCODE = $LASTEXITCODE
                }
                $tool = if ($Kind -eq 'managed') { 'altool.dll' } else { $HostPath }

                { Invoke-ALTool -ALToolPath $tool -Arguments @('--fail') } | Should -Throw '*failed with exit code 7*'
            }
        }

        It 'Fails explicitly when dotnet is unavailable' {
            InModuleScope CompileFromWorkspace {
                $originalPath = $env:PATH
                $originalExitCode = $global:LASTEXITCODE
                try {
                    $env:PATH = ''
                    $global:LASTEXITCODE = 0
                    { Invoke-ALTool -ALToolPath 'altool.dll' } | Should -Throw '*dotnet*not recognized*'
                }
                finally {
                    $env:PATH = $originalPath
                    $global:LASTEXITCODE = $originalExitCode
                }
            }
        }

        It 'Passes bare dotnet without enumerating executable matches' {
            InModuleScope CompileFromWorkspace {
                Mock Get-Command {
                    return @(
                        @{ Source = '/usr/bin/dotnet' }
                        @{ Source = '/bin/dotnet' }
                    )
                } -ParameterFilter { $Name -eq 'dotnet' }
                Mock RunAndCheck { $script:capturedArguments = @($args) }

                Invoke-ALTool -ALToolPath 'Compiler with spaces/altool.dll' -Arguments @('workspace', 'create', 'Workspace with spaces.code-workspace')

                $script:capturedArguments.Count | Should -Be 5
                $script:capturedArguments[0] | Should -BeOfType ([string])
                $script:capturedArguments[0] | Should -BeExactly 'dotnet'
                $script:capturedArguments[1] | Should -BeExactly 'Compiler with spaces/altool.dll'
                $script:capturedArguments[2] | Should -BeExactly 'workspace'
                $script:capturedArguments[3] | Should -BeExactly 'create'
                $script:capturedArguments[4] | Should -BeExactly 'Workspace with spaces.code-workspace'
                Should -Invoke Get-Command -Times 0 -Exactly -ParameterFilter { $Name -eq 'dotnet' }
            }
        }

        It 'Uses dotnet for manifest extraction, workspace creation, option probing and compilation' {
            InModuleScope CompileFromWorkspace -Parameters @{ Root = (Join-Path $TestDrive 'managed workspace') } {
                param($Root)
                $script:alTool = $null
                $binFolder = Join-Path $Root 'compiler/extension/bin'
                New-Item -Path $binFolder -ItemType Directory -Force | Out-Null
                $tool = Join-Path $binFolder 'altool.dll'
                Set-Content -Path $tool -Value 'managed tool'
                $appFolder = Join-Path $Root 'My App'
                New-Item -Path $appFolder -ItemType Directory -Force | Out-Null
                Set-Content -Path (Join-Path $appFolder 'app.json') -Value '{"id":"my-app"}' -Encoding UTF8
                $workspaceFile = Join-Path $Root 'Test Workspace.code-workspace'
                Set-Content -Path $workspaceFile -Value '{}'
                $baselineApp = Join-Path $Root 'Baseline App.app'
                $errorLogDir = Join-Path $Root 'Error Logs'
                $script:toolCalls = @()
                Mock RunAndCheck {
                    $script:toolCalls += ,@($args)
                    if ($args -contains 'GetPackageManifest') {
                        return '{"Id":"my-app","Version":"1.0.0.0"}'
                    }
                    if ($args -contains '--help') {
                        return '--errorlogdirectory'
                    }
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                New-AppSourceCopJson -CompilerFolder $Root -AppFolders @($appFolder) -BaselineApps @($baselineApp) -Settings @{
                    appSourceCopMandatoryAffixes = @()
                    obsoleteTagMinAllowedMajorMinor = ''
                }
                $resolvedTool = Get-ALTool -CompilerFolder $Root
                New-WorkspaceFromFolders -Folders @($appFolder) -WorkspaceFile $workspaceFile -AltoolPath $resolvedTool
                CompileAppsInWorkspace -ALToolPath $resolvedTool -WorkspaceFile $workspaceFile -MaxCpuCount 1 -OutFolder $Root -PackageCachePath $Root -ErrorLogDirectory $errorLogDir

                $script:toolCalls.Count | Should -Be 4
                foreach ($call in $script:toolCalls) {
                    $call[0] | Should -Be 'dotnet'
                    $call[1] | Should -BeExactly $tool
                }
                $script:toolCalls[0][2] | Should -Be 'GetPackageManifest'
                $script:toolCalls[0][3] | Should -BeExactly $baselineApp
                $script:toolCalls[1][2] | Should -Be 'workspace'
                $script:toolCalls[1][3] | Should -Be 'create'
                $script:toolCalls[1][4] | Should -BeExactly $workspaceFile
                $script:toolCalls[1][5] | Should -BeExactly $appFolder
                $script:toolCalls[2][4] | Should -Be '--help'
                $script:toolCalls[3][2] | Should -Be 'workspace'
                $script:toolCalls[3][3] | Should -Be 'compile'
                $script:toolCalls[3] | Should -Contain '--errorlogdirectory'
                $script:toolCalls[3] | Should -Contain $errorLogDir
                $appSourceCop = Get-Content (Join-Path $appFolder 'AppSourceCop.json') -Raw -Encoding UTF8 | ConvertFrom-Json | ConvertTo-HashTable -recurse
                $appSourceCop.version | Should -Be '1.0.0.0'
            }
        }
    }

    Describe 'Get-AssemblyProbingPaths' {
        It 'Includes Service and Mock Assemblies when dlls folder exists' {
            $compilerFolder = Join-Path $TestDrive 'compiler-probing1'
            $dllsPath = Join-Path $compilerFolder 'dlls'
            New-Item -Path (Join-Path $dllsPath 'Service') -ItemType Directory -Force | Out-Null
            New-Item -Path (Join-Path $dllsPath 'Mock Assemblies') -ItemType Directory -Force | Out-Null
            New-Item -Path (Join-Path $dllsPath 'OpenXML') -ItemType Directory -Force | Out-Null

            Mock Get-DotnetRuntimeVersionInstalled { return $null } -ModuleName CompileFromWorkspace

            $result = Get-AssemblyProbingPaths -CompilerFolder $compilerFolder

            ($result -like '*Service') | Should -Not -BeNullOrEmpty
            ($result -like '*Mock Assemblies') | Should -Not -BeNullOrEmpty
            ($result -like '*OpenXML') | Should -Not -BeNullOrEmpty
        }

        It 'Uses shared folder when it exists' {
            $compilerFolder = Join-Path $TestDrive 'compiler-probing2'
            $dllsPath = Join-Path $compilerFolder 'dlls'
            $sharedPath = Join-Path $dllsPath 'shared'
            New-Item -Path $sharedPath -ItemType Directory -Force | Out-Null
            New-Item -Path (Join-Path $dllsPath 'OpenXML') -ItemType Directory -Force | Out-Null
            New-Item -Path (Join-Path $dllsPath 'Service') -ItemType Directory -Force | Out-Null
            New-Item -Path (Join-Path $dllsPath 'Mock Assemblies') -ItemType Directory -Force | Out-Null

            $result = Get-AssemblyProbingPaths -CompilerFolder $compilerFolder

            ($result -like '*shared') | Should -Not -BeNullOrEmpty
        }

        It 'Passes the major version from manifest.json to Get-DotnetRuntimeVersionInstalled' {
            if ($PSVersionTable.PSVersion.Major -ge 6 -and ($IsLinux -or $IsMacOS)) {
                Set-ItResult -Skipped -Because 'manifest-driven runtime resolution only applies on Windows'
                return
            }

            $compilerFolder = Join-Path $TestDrive 'compiler-probing-manifest'
            $dllsPath = Join-Path $compilerFolder 'dlls'
            New-Item -Path (Join-Path $dllsPath 'OpenXML') -ItemType Directory -Force | Out-Null
            @{ dotNetVersion = '8.0.10' } | ConvertTo-Json | Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Encoding UTF8

            Mock Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -MockWith {
                param($RequiredMajorVersion)
                if ($RequiredMajorVersion -eq 8) { return [System.Version]'8.0.10' }
                return $null
            }

            $result = Get-AssemblyProbingPaths -CompilerFolder $compilerFolder

            ($result -like '*Microsoft.NETCore.App*8.0.10*') | Should -Not -BeNullOrEmpty
            ($result -like '*Microsoft.AspNetCore.App*8.0.10*') | Should -Not -BeNullOrEmpty
            Should -Invoke Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -ParameterFilter { $RequiredMajorVersion -eq 8 }
        }

        It 'Skips versioned .NET probing paths when no installed runtime matches the manifest major' {
            if ($PSVersionTable.PSVersion.Major -ge 6 -and ($IsLinux -or $IsMacOS)) {
                Set-ItResult -Skipped -Because 'manifest-driven runtime resolution only applies on Windows'
                return
            }

            $compilerFolder = Join-Path $TestDrive 'compiler-probing-manifest-no-match'
            $dllsPath = Join-Path $compilerFolder 'dlls'
            New-Item -Path (Join-Path $dllsPath 'OpenXML') -ItemType Directory -Force | Out-Null
            @{ dotNetVersion = '9.0.0' } | ConvertTo-Json | Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Encoding UTF8

            Mock Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -MockWith { return $null }

            $result = Get-AssemblyProbingPaths -CompilerFolder $compilerFolder

            ($result -like '*Microsoft.NETCore.App*') | Should -BeNullOrEmpty
            ($result -like '*Microsoft.AspNetCore.App*') | Should -BeNullOrEmpty
            ($result -like '*OpenXML') | Should -Not -BeNullOrEmpty
            Should -Invoke Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -Times 1
        }

        It 'Skips versioned .NET probing paths when no manifest.json is present' {
            if ($PSVersionTable.PSVersion.Major -ge 6 -and ($IsLinux -or $IsMacOS)) {
                Set-ItResult -Skipped -Because 'manifest-driven runtime resolution only applies on Windows'
                return
            }

            $compilerFolder = Join-Path $TestDrive 'compiler-probing-no-manifest'
            $dllsPath = Join-Path $compilerFolder 'dlls'
            New-Item -Path (Join-Path $dllsPath 'OpenXML') -ItemType Directory -Force | Out-Null

            Mock Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -MockWith { return [System.Version]'8.0.10' }

            $result = Get-AssemblyProbingPaths -CompilerFolder $compilerFolder

            ($result -like '*Microsoft.NETCore.App*') | Should -BeNullOrEmpty
            ($result -like '*OpenXML') | Should -Not -BeNullOrEmpty
            Should -Invoke Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -Times 0
        }

        It 'Ignores a malformed manifest.json and skips versioned .NET probing paths' {
            if ($PSVersionTable.PSVersion.Major -ge 6 -and ($IsLinux -or $IsMacOS)) {
                Set-ItResult -Skipped -Because 'manifest-driven runtime resolution only applies on Windows'
                return
            }

            $compilerFolder = Join-Path $TestDrive 'compiler-probing-manifest-malformed'
            $dllsPath = Join-Path $compilerFolder 'dlls'
            New-Item -Path (Join-Path $dllsPath 'OpenXML') -ItemType Directory -Force | Out-Null
            Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Value 'not-json' -Encoding UTF8

            Mock Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -MockWith { return [System.Version]'8.0.10' }

            $result = Get-AssemblyProbingPaths -CompilerFolder $compilerFolder

            ($result -like '*Microsoft.NETCore.App*') | Should -BeNullOrEmpty
            ($result -like '*OpenXML') | Should -Not -BeNullOrEmpty
            Should -Invoke Get-DotnetRuntimeVersionInstalled -ModuleName CompileFromWorkspace -Times 0
        }
    }

    Describe 'Get-RequiredDotnetMajorVersionFromManifest' {
        It 'Returns 0 when no manifest.json exists' {
            $compilerFolder = Join-Path $TestDrive 'compiler-no-manifest'
            New-Item -Path $compilerFolder -ItemType Directory -Force | Out-Null

            InModuleScope CompileFromWorkspace -Parameters @{ Folder = $compilerFolder } {
                param($Folder)
                Get-RequiredDotnetMajorVersionFromManifest -CompilerFolder $Folder | Should -Be 0
            }
        }

        It 'Returns the major version from manifest.json' {
            $compilerFolder = Join-Path $TestDrive 'compiler-with-manifest'
            New-Item -Path $compilerFolder -ItemType Directory -Force | Out-Null
            @{ dotNetVersion = '8.0.10' } | ConvertTo-Json | Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Encoding UTF8

            InModuleScope CompileFromWorkspace -Parameters @{ Folder = $compilerFolder } {
                param($Folder)
                Get-RequiredDotnetMajorVersionFromManifest -CompilerFolder $Folder | Should -Be 8
            }
        }

        It 'Returns the major version for a 2-segment dotNetVersion' {
            $compilerFolder = Join-Path $TestDrive 'compiler-with-manifest-2segment'
            New-Item -Path $compilerFolder -ItemType Directory -Force | Out-Null
            @{ dotNetVersion = '8.0' } | ConvertTo-Json | Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Encoding UTF8

            InModuleScope CompileFromWorkspace -Parameters @{ Folder = $compilerFolder } {
                param($Folder)
                Get-RequiredDotnetMajorVersionFromManifest -CompilerFolder $Folder | Should -Be 8
            }
        }

        It 'Returns the major version for a single-segment dotNetVersion via the fallback parser' {
            $compilerFolder = Join-Path $TestDrive 'compiler-with-manifest-1segment'
            New-Item -Path $compilerFolder -ItemType Directory -Force | Out-Null
            @{ dotNetVersion = '8' } | ConvertTo-Json | Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Encoding UTF8

            InModuleScope CompileFromWorkspace -Parameters @{ Folder = $compilerFolder } {
                param($Folder)
                Get-RequiredDotnetMajorVersionFromManifest -CompilerFolder $Folder | Should -Be 8
            }
        }

        It 'Returns 0 when manifest.json has no dotNetVersion property' {
            $compilerFolder = Join-Path $TestDrive 'compiler-manifest-no-dotnet'
            New-Item -Path $compilerFolder -ItemType Directory -Force | Out-Null
            @{ version = '26.0.0.0' } | ConvertTo-Json | Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Encoding UTF8

            InModuleScope CompileFromWorkspace -Parameters @{ Folder = $compilerFolder } {
                param($Folder)
                Get-RequiredDotnetMajorVersionFromManifest -CompilerFolder $Folder | Should -Be 0
            }
        }

        It 'Returns 0 when manifest.json is malformed' {
            $compilerFolder = Join-Path $TestDrive 'compiler-manifest-malformed'
            New-Item -Path $compilerFolder -ItemType Directory -Force | Out-Null
            Set-Content -Path (Join-Path $compilerFolder 'manifest.json') -Value '{ not valid json' -Encoding UTF8

            InModuleScope CompileFromWorkspace -Parameters @{ Folder = $compilerFolder } {
                param($Folder)
                Get-RequiredDotnetMajorVersionFromManifest -CompilerFolder $Folder | Should -Be 0
            }
        }
    }

    Describe 'Get-DotnetRuntimeVersionInstalled' {
        # Sample 'dotnet --list-runtimes' output: lines like
        # "Microsoft.AspNetCore.App 6.0.36 [C:\Program Files\dotnet\shared\Microsoft.AspNetCore.App]"
        # We mock the wrapper Get-DotnetListRuntimes to return canned strings.

        It 'Returns the highest installed version matching the requested major' {
            InModuleScope CompileFromWorkspace {
                Mock Get-DotnetListRuntimes {
                    @(
                        'Microsoft.AspNetCore.App 6.0.36 [path]',
                        'Microsoft.AspNetCore.App 8.0.5 [path]',
                        'Microsoft.AspNetCore.App 8.0.10 [path]',
                        'Microsoft.NETCore.App 6.0.36 [path]',
                        'Microsoft.NETCore.App 8.0.5 [path]',
                        'Microsoft.NETCore.App 8.0.10 [path]'
                    )
                }

                $result = Get-DotnetRuntimeVersionInstalled -RequiredMajorVersion 8

                $result | Should -Be ([System.Version]'8.0.10')
            }
        }

        It 'Returns $null when no installed runtime matches the requested major' {
            InModuleScope CompileFromWorkspace {
                Mock Get-DotnetListRuntimes {
                    @(
                        'Microsoft.AspNetCore.App 6.0.36 [path]',
                        'Microsoft.NETCore.App 6.0.36 [path]'
                    )
                }

                Get-DotnetRuntimeVersionInstalled -RequiredMajorVersion 9 | Should -BeNullOrEmpty
            }
        }

        It 'Returns $null when only Microsoft.NETCore.App is installed for the requested major' {
            InModuleScope CompileFromWorkspace {
                Mock Get-DotnetListRuntimes {
                    @(
                        'Microsoft.NETCore.App 8.0.10 [path]'
                    )
                }

                Get-DotnetRuntimeVersionInstalled -RequiredMajorVersion 8 | Should -BeNullOrEmpty
            }
        }

        It 'Returns $null when only Microsoft.AspNetCore.App is installed for the requested major' {
            InModuleScope CompileFromWorkspace {
                Mock Get-DotnetListRuntimes {
                    @(
                        'Microsoft.AspNetCore.App 8.0.10 [path]'
                    )
                }

                Get-DotnetRuntimeVersionInstalled -RequiredMajorVersion 8 | Should -BeNullOrEmpty
            }
        }

        It 'Returns $null when matching versions exist in NETCore.App but not in AspNetCore.App' {
            InModuleScope CompileFromWorkspace {
                Mock Get-DotnetListRuntimes {
                    @(
                        'Microsoft.AspNetCore.App 8.0.5 [path]',
                        'Microsoft.NETCore.App 8.0.10 [path]'
                    )
                }

                # 8.0.10 is only in NETCore.App; 8.0.5 is only in AspNetCore.App; no overlap
                Get-DotnetRuntimeVersionInstalled -RequiredMajorVersion 8 | Should -BeNullOrEmpty
            }
        }

        It 'Returns $null when dotnet --list-runtimes produces no output' {
            InModuleScope CompileFromWorkspace {
                Mock Get-DotnetListRuntimes { return $null }

                Get-DotnetRuntimeVersionInstalled -RequiredMajorVersion 8 | Should -BeNullOrEmpty
            }
        }
    }

    Describe 'CompileAppsInWorkspace argument construction' {
        It 'Includes --analyzers when analyzers are specified' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args1'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -Analyzers @('CodeCop', 'UICop')

                $script:capturedArguments | Should -Contain '--analyzers'
                $script:capturedArguments | Should -Contain 'CodeCop,UICop'
            }
        }

        It 'Includes --customanalyzers when custom analyzers are specified' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args-custom1'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -CustomAnalyzers @('C:\Analyzers\MyCop.dll', 'C:\Analyzers\OtherCop.dll')

                $script:capturedArguments | Should -Contain '--customanalyzers'
                $script:capturedArguments | Should -Contain 'C:\Analyzers\MyCop.dll,C:\Analyzers\OtherCop.dll'
            }
        }

        It 'Omits --customanalyzers when custom analyzers are empty (e.g. enableCodeAnalyzersOnTestApps is false)' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args-custom2'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -CustomAnalyzers @()

                $script:capturedArguments | Should -Not -Contain '--customanalyzers'
            }
        }

        It 'Includes --features when features are specified' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args2'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -Features @('TranslationFile', 'GenerateCaptions')

                $script:capturedArguments | Should -Contain '--features'
                $script:capturedArguments | Should -Contain 'TranslationFile,GenerateCaptions'
            }
        }

        It 'Includes --define when preprocessor symbols are specified' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args3'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -PreprocessorSymbols @('CLEAN', 'DEBUG')

                $script:capturedArguments | Should -Contain '--define'
                $script:capturedArguments | Should -Contain 'CLEAN;DEBUG'
            }
        }

        It 'Includes --ruleset when ruleset is specified' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args4'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -Ruleset 'myruleset.json'

                $script:capturedArguments | Should -Contain '--ruleset'
                $script:capturedArguments | Should -Contain 'myruleset.json'
            }
        }

        It 'Omits --maxcpucount when equal to processor count' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args5'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount ([System.Environment]::ProcessorCount) -OutFolder $outDir -PackageCachePath $outDir

                $script:capturedArguments | Should -Not -Contain '--maxcpucount'
            }
        }

        It 'Always includes --logdirectory' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args6'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir

                $script:capturedArguments | Should -Contain '--logdirectory'
            }
        }

        It 'Includes --errorlogdirectory when ErrorLogDirectory is set and the compiler supports it' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args-errorlog1'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                $errorLogDir = Join-Path $TestDrive 'ErrorLogs'
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }
                # Simulate a compiler that advertises the --errorlogdirectory option in its help
                Mock Test-ALToolWorkspaceCompileSupportsOption { return $true }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -ErrorLogDirectory $errorLogDir

                $script:capturedArguments | Should -Contain '--errorlogdirectory'
                $script:capturedArguments | Should -Contain $errorLogDir
            }
        }

        It 'Omits --errorlogdirectory and warns when the compiler does not support it' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args-errorlog2'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                $errorLogDir = Join-Path $TestDrive 'ErrorLogs'
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }
                Mock OutputWarning {}
                # Simulate a compiler whose help does not mention the option
                Mock Test-ALToolWorkspaceCompileSupportsOption { return $false }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir -ErrorLogDirectory $errorLogDir

                $script:capturedArguments | Should -Not -Contain '--errorlogdirectory'
                Should -Invoke OutputWarning -Times 1
            }
        }

        It 'Omits --errorlogdirectory when ErrorLogDirectory is not set' {
            InModuleScope CompileFromWorkspace {
                $script:capturedArguments = @()
                $wsFile = Join-Path $TestDrive 'test.code-workspace'
                Set-Content -Path $wsFile -Value '{}'
                $outDir = Join-Path $TestDrive 'out-args-errorlog3'
                New-Item -Path $outDir -ItemType Directory -Force | Out-Null
                Mock RunAndCheck {
                    $script:capturedArguments = $args
                }
                Mock Copy-CompiledAppsToOutput { return @() }

                CompileAppsInWorkspace -ALToolPath 'altool.exe' -WorkspaceFile $wsFile -MaxCpuCount 1 -OutFolder $outDir -PackageCachePath $outDir

                $script:capturedArguments | Should -Not -Contain '--errorlogdirectory'
            }
        }
    }

    Describe 'Test-ALToolWorkspaceCompileSupportsOption' {
        BeforeAll {
            # The probe invokes the AL tool's workspace compile --help command. We stand in a fake altool as a
            # .ps1 script (invoked via the call operator on both PS5 and PS7) whose output and exit code we
            # control per test, so the real help-matching and exit-code handling are exercised - not mocked.
            $script:fakeAltool = Join-Path $TestDrive "fake-altool.ps1"
        }

        It 'Returns true when the option appears in the help output and the probe succeeds' {
            Set-Content -Path $script:fakeAltool -Value @'
Write-Output "Usage: altool workspace compile [options]"
Write-Output "  --errorlogdirectory <dir>   Write diagnostics to <dir>"
exit 0
'@
            InModuleScope CompileFromWorkspace -Parameters @{ altool = $script:fakeAltool } {
                param($altool)
                Test-ALToolWorkspaceCompileSupportsOption -ALToolPath $altool -Option 'errorlogdirectory' | Should -BeTrue
            }
        }

        It 'Returns false when the option is absent from the help output' {
            Set-Content -Path $script:fakeAltool -Value @'
Write-Output "Usage: altool workspace compile [options]"
Write-Output "  --outfolder <dir>   Output folder"
exit 0
'@
            InModuleScope CompileFromWorkspace -Parameters @{ altool = $script:fakeAltool } {
                param($altool)
                Test-ALToolWorkspaceCompileSupportsOption -ALToolPath $altool -Option 'errorlogdirectory' | Should -BeFalse
            }
        }

        It 'Returns false when the probe fails (non-zero exit) even if the output contains the option' {
            # An older altool may emit usage text mentioning the option while still failing. A non-zero exit
            # must win so the caller falls back to warn-and-skip rather than passing an unsupported argument.
            Set-Content -Path $script:fakeAltool -Value @'
Write-Output "error: unknown command 'workspace'"
Write-Output "did you mean --errorlogdirectory?"
exit 1
'@
            InModuleScope CompileFromWorkspace -Parameters @{ altool = $script:fakeAltool } {
                param($altool)
                Test-ALToolWorkspaceCompileSupportsOption -ALToolPath $altool -Option 'errorlogdirectory' | Should -BeFalse
            }
        }
    }

    Describe 'New-AppSourceCopJson' {
        BeforeEach {
            # Create app folders with app.json
            $script:appFolder = Join-Path $TestDrive "MyApp"
            New-Item -Path $script:appFolder -ItemType Directory -Force | Out-Null
            @{
                id = "11111111-1111-1111-1111-111111111111"
                name = "MyApp"
                publisher = "Contoso"
                version = "2.0.0.0"
            } | ConvertTo-Json | Set-Content (Join-Path $script:appFolder "app.json")

            $script:baselinePackageCachePath = Join-Path $TestDrive "previousApps"
            New-Item -Path $script:baselinePackageCachePath -ItemType Directory -Force | Out-Null

            # Mock the AL tool to return manifest info from previous apps (matching app ID)
            Mock Get-ALTool { return "altool.exe" } -ModuleName CompileFromWorkspace
            Mock RunAndCheck {
                return '{"Id":"11111111-1111-1111-1111-111111111111","Publisher":"Contoso","Name":"MyApp","Version":"1.0.0.0"}'
            } -ModuleName CompileFromWorkspace
        }

        It 'Creates AppSourceCop.json with baseline version from previous app' {
            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings @{
                appSourceCopMandatoryAffixes = @()
                obsoleteTagMinAllowedMajorMinor = ""
            }

            $result = Get-Content (Join-Path $script:appFolder "AppSourceCop.json") -Raw | ConvertFrom-Json
            $result.version | Should -Be "1.0.0.0"
            $result.baselinePackageCachePath | Should -Be $script:baselinePackageCachePath
            $result.PSObject.Properties.Name | Should -Not -Contain "Publisher"
            $result.PSObject.Properties.Name | Should -Not -Contain "Name"
        }

        It 'Includes mandatory affixes from settings' {
            $settings = @{
                appSourceCopMandatoryAffixes = @("Test", "Contoso")
                obsoleteTagMinAllowedMajorMinor = ""
            }

            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings $settings

            $result = Get-Content (Join-Path $script:appFolder "AppSourceCop.json") -Raw | ConvertFrom-Json
            $result.mandatoryAffixes | Should -Be @("Test", "Contoso")
        }

        It 'Includes obsoleteTagMinAllowedMajorMinor from settings' {
            $settings = @{
                appSourceCopMandatoryAffixes = @()
                obsoleteTagMinAllowedMajorMinor = "24.0"
            }

            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings $settings

            $result = Get-Content (Join-Path $script:appFolder "AppSourceCop.json") -Raw | ConvertFrom-Json
            $result.obsoleteTagMinAllowedMajorMinor | Should -Be "24.0"
        }

        It 'Combines settings and baseline version in one file' {
            $settings = @{
                appSourceCopMandatoryAffixes = @("Test")
                obsoleteTagMinAllowedMajorMinor = "23.0"
            }

            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings $settings

            $result = Get-Content (Join-Path $script:appFolder "AppSourceCop.json") -Raw | ConvertFrom-Json
            $result.version | Should -Be "1.0.0.0"
            $result.mandatoryAffixes | Should -Be @("Test")
            $result.obsoleteTagMinAllowedMajorMinor | Should -Be "23.0"
        }

        It 'Does not create file when no previous app matches and no settings apply' {
            # Ensure no pre-existing AppSourceCop.json
            $copJsonPath = Join-Path $script:appFolder "AppSourceCop.json"
            if (Test-Path $copJsonPath) { Remove-Item $copJsonPath -Force }

            Mock RunAndCheck {
                return '{"Id":"99999999-9999-9999-9999-999999999999","Publisher":"OtherPublisher","Name":"OtherApp","Version":"1.0.0.0"}'
            } -ModuleName CompileFromWorkspace

            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings @{
                appSourceCopMandatoryAffixes = @()
                obsoleteTagMinAllowedMajorMinor = ""
            }

            Test-Path $copJsonPath | Should -Be $false
        }

        It 'Preserves existing AppSourceCop.json when nothing new to write' {
            # Pre-create an AppSourceCop.json with custom settings
            $copJsonPath = Join-Path $script:appFolder "AppSourceCop.json"
            '{"supportedCountries":["us","ca"]}' | Set-Content $copJsonPath

            Mock RunAndCheck {
                return '{"Id":"99999999-9999-9999-9999-999999999999","Publisher":"OtherPublisher","Name":"OtherApp","Version":"1.0.0.0"}'
            } -ModuleName CompileFromWorkspace

            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings @{
                appSourceCopMandatoryAffixes = @()
                obsoleteTagMinAllowedMajorMinor = ""
            }

            Test-Path $copJsonPath | Should -Be $true
            $result = Get-Content $copJsonPath -Raw | ConvertFrom-Json
            $result.supportedCountries | Should -Be @("us", "ca")
        }

        It 'Merges AL-Go settings into existing AppSourceCop.json' {
            # Pre-create an AppSourceCop.json with custom settings
            $copJsonPath = Join-Path $script:appFolder "AppSourceCop.json"
            '{"supportedCountries":["us","ca"],"customSetting":"keep"}' | Set-Content $copJsonPath

            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings @{
                appSourceCopMandatoryAffixes = @("Test")
                obsoleteTagMinAllowedMajorMinor = ""
            }

            $result = Get-Content $copJsonPath -Raw | ConvertFrom-Json
            # AL-Go managed fields are set
            $result.mandatoryAffixes | Should -Be @("Test")
            $result.version | Should -Be "1.0.0.0"
            # User-managed fields are preserved
            $result.supportedCountries | Should -Be @("us", "ca")
            $result.customSetting | Should -Be "keep"
        }

        It 'Handles multiple app folders, only writing for matching ones' {
            $appFolder2 = Join-Path $TestDrive "OtherApp"
            New-Item -Path $appFolder2 -ItemType Directory -Force | Out-Null
            @{
                id = "22222222-2222-2222-2222-222222222222"
                name = "OtherApp"
                publisher = "OtherPublisher"
                version = "1.0.0.0"
            } | ConvertTo-Json | Set-Content (Join-Path $appFolder2 "app.json")

            # RunAndCheck returns app ID matching only MyApp
            New-AppSourceCopJson -AppFolders @($script:appFolder, $appFolder2) -BaselineApps @("dummy.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings @{
                appSourceCopMandatoryAffixes = @()
                obsoleteTagMinAllowedMajorMinor = ""
            }

            # MyApp should have AppSourceCop.json (app ID match)
            Test-Path (Join-Path $script:appFolder "AppSourceCop.json") | Should -Be $true
            # OtherApp should not (no match from RunAndCheck mock)
            Test-Path (Join-Path $appFolder2 "AppSourceCop.json") | Should -Be $false
        }

        It 'Warns and continues when reading manifest fails' {
            Mock RunAndCheck { throw "Failed to read app" } -ModuleName CompileFromWorkspace
            Mock OutputWarning {} -ModuleName CompileFromWorkspace

            New-AppSourceCopJson -AppFolders @($script:appFolder) -BaselineApps @("bad.app") -BaselinePackageCachePath $script:baselinePackageCachePath -CompilerFolder "c:\compiler" -Settings @{
                appSourceCopMandatoryAffixes = @("Test")
                obsoleteTagMinAllowedMajorMinor = ""
            }

            # Should still create the file with just the affixes
            $result = Get-Content (Join-Path $script:appFolder "AppSourceCop.json") -Raw | ConvertFrom-Json
            $result.mandatoryAffixes | Should -Be @("Test")
            Should -Invoke OutputWarning -ModuleName CompileFromWorkspace -Times 1
        }
    }

    Describe 'Test-BaselineAppDownloaded' {
        It 'returns true when a matching app file is in the downloaded list' {
            $appFolder = Join-Path $TestDrive 'baseline-test1'
            New-Item -Path $appFolder -ItemType Directory -Force | Out-Null
            @{ id = "11111111-1111-1111-1111-111111111111"; name = "MyApp"; publisher = "Contoso"; version = "1.0.0.0" } | ConvertTo-Json | Set-Content (Join-Path $appFolder "app.json") -Encoding UTF8

            $result = Test-BaselineAppDownloaded -folder $appFolder -downloadedAppNames @('Contoso_MyApp_1.0.0.0.app', 'Other_Other_2.0.0.0.app')
            $result | Should -Be $true
        }

        It 'returns false when no matching app file is in the downloaded list' {
            $appFolder = Join-Path $TestDrive 'baseline-test2'
            New-Item -Path $appFolder -ItemType Directory -Force | Out-Null
            @{ id = "22222222-2222-2222-2222-222222222222"; name = "MyApp"; publisher = "Contoso"; version = "1.0.0.0" } | ConvertTo-Json | Set-Content (Join-Path $appFolder "app.json") -Encoding UTF8

            $result = Test-BaselineAppDownloaded -folder $appFolder -downloadedAppNames @('Other_Other_2.0.0.0.app')
            $result | Should -Be $false
        }

        It 'returns false when the downloaded list is empty' {
            $appFolder = Join-Path $TestDrive 'baseline-test3'
            New-Item -Path $appFolder -ItemType Directory -Force | Out-Null
            @{ id = "33333333-3333-3333-3333-333333333333"; name = "MyApp"; publisher = "Contoso"; version = "1.0.0.0" } | ConvertTo-Json | Set-Content (Join-Path $appFolder "app.json") -Encoding UTF8

            $result = Test-BaselineAppDownloaded -folder $appFolder -downloadedAppNames @()
            $result | Should -Be $false
        }

        It 'returns false when app.json does not exist' {
            $appFolder = Join-Path $TestDrive 'baseline-test4'
            New-Item -Path $appFolder -ItemType Directory -Force | Out-Null

            $result = Test-BaselineAppDownloaded -folder $appFolder -downloadedAppNames @('Contoso_MyApp_1.0.0.0.app')
            $result | Should -Be $false
        }

        It 'matches by prefix regardless of version number' {
            $appFolder = Join-Path $TestDrive 'baseline-test5'
            New-Item -Path $appFolder -ItemType Directory -Force | Out-Null
            @{ id = "44444444-4444-4444-4444-444444444444"; name = "MyApp"; publisher = "Contoso"; version = "1.0.0.0" } | ConvertTo-Json | Set-Content (Join-Path $appFolder "app.json") -Encoding UTF8

            $result = Test-BaselineAppDownloaded -folder $appFolder -downloadedAppNames @('Contoso_MyApp_99.99.99.99.app')
            $result | Should -Be $true
        }

        It 'matches publisher names containing non-ASCII characters (UTF-8 encoded app.json)' {
            $appFolder = Join-Path $TestDrive 'baseline-test6'
            New-Item -Path $appFolder -ItemType Directory -Force | Out-Null
            $appJsonContent = @{ id = "55555555-5555-5555-5555-555555555555"; name = "MyApp"; publisher = "Müller GmbH"; version = "1.0.0.0" } | ConvertTo-Json
            Set-Content -Path (Join-Path $appFolder "app.json") -Value $appJsonContent -Encoding UTF8

            $result = Test-BaselineAppDownloaded -folder $appFolder -downloadedAppNames @('Müller GmbH_MyApp_1.0.0.0.app')
            $result | Should -Be $true
        }

        It 'strips invalid filename characters from publisher/name before matching' -Skip:(-not $IsWindows) {
            $appFolder = Join-Path $TestDrive 'baseline-test7'
            New-Item -Path $appFolder -ItemType Directory -Force | Out-Null
            @{ id = "66666666-6666-6666-6666-666666666666"; name = "My<App>"; publisher = "Con:toso"; version = "1.0.0.0" } | ConvertTo-Json | Set-Content (Join-Path $appFolder "app.json") -Encoding UTF8

            # The function strips chars from GetInvalidFileNameChars() before comparing,
            # so "Con:toso_My<App>" with `:<>` stripped becomes "Contoso_MyApp"
            $result = Test-BaselineAppDownloaded -folder $appFolder -downloadedAppNames @('Contoso_MyApp_1.0.0.0.app')
            $result | Should -Be $true
        }
    }
}
