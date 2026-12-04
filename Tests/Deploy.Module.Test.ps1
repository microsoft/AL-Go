Import-Module (Join-Path $PSScriptRoot '../Actions/Github-Helper.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../Actions/.Modules/DebugLogHelper.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../Actions/Deploy/Deploy.psm1') -Force

InModuleScope Deploy { # Allows testing of private functions
    Describe "Deploy" {
        BeforeAll {
            . (Join-Path -Path $PSScriptRoot -ChildPath "../Actions/AL-Go-Helper.ps1" -Resolve)
            DownloadAndImportBcContainerHelper -baseFolder $([System.IO.Path]::GetTempPath())

            $script:appSourceApp1Id = "00000000-0000-0000-0000-000000000001"
            $script:pteApp1Id = "00000000-0000-0000-0000-000000000002"
            $script:appSourceAppTestId = "00000000-0000-0000-0000-000000000003"
            $script:devScopeAppId = "00000000-0000-0000-0000-000000000004"
            $script:notInstalledAppId = "00000000-0000-0000-0000-000000000005"
            $script:project2AppId = "00000000-0000-0000-0000-000000000006"
            $script:prAppId = "00000000-0000-0000-0000-000000000007"
            $script:specialAppId = "00000000-0000-0000-0000-000000000008"
        }

        BeforeEach {
            $script:ptePublishingApi = ''
            # Set up common test environment variables
            $env:GITHUB_WORKSPACE = (Join-Path ([System.IO.Path]::GetTempPath()) "deployModuleTest")
            $env:GITHUB_REPOSITORY = "test/repo"
            $env:GITHUB_REF_NAME = "main"
            $env:GITHUB_API_URL = "https://api.github.com"

            # Mock functions from AL-Go-Helper and Github-Helper
            Mock GetHeaders { return @{ "Authorization" = "Bearer test-token" } }
            Mock InvokeWebRequest {
                param($Uri)
                if ($Uri -like "*/pulls/*") {
                    return @{
                        Content = @{
                            head = @{
                                ref = "feature/test-branch"
                            }
                        } | ConvertTo-Json
                    }
                }
                return @{ Content = "{}" }
            }
            Mock OutputGroupStart { }
            Mock OutputGroupEnd { }
            Mock OutputWarning { }
            Mock Get-AdminCenterInstalledExtensions {
                $exception = [System.Exception]::new('Admin Center access not configured')
                $exception | Add-Member NoteProperty Response ([PSCustomObject]@{ StatusCode = 403 })
                throw $exception
            }
            Mock Get-AppJsonFromAppFile {
                param($appFile)
                switch ($appFile) {
                    { $appFile -like "*AppSourceApp.app" } {
                        return @{
                            id = $script:appSourceApp1Id
                            name = "AppSource App"
                            Version = "2.0.0.0" # Higher version than mocked installed version
                            idRanges = @( @{ from = 100000; to = 199999 } )  # AppSource range
                        }
                    }
                    { $appFile -like "*PTEApp.app" } {
                        return @{
                            id = $script:pteApp1Id
                            name = "PTE App"
                            Version = "2.0.0.0" # Higher version than mocked installed version
                            idRanges = @( @{ from = 50000; to = 99999 } )  # PTE range
                        }
                    }
                    { $appFile -like "*AppSourceApp.Test.app" } {
                        return @{
                            id = $script:appSourceAppTestId
                            name = "AppSource App Test"
                            Version = "1.5.0.0" # Same version as mocked installed version
                            idRanges = @( @{ from = 100000; to = 199999 } )  # AppSource range
                        }
                    }
                    { $appFile -like "*DevScopeApp.app" } {
                        return @{
                            id = $script:devScopeAppId
                            name = "Dev Scope App"
                            Version = "2.0.0.0"
                            idRanges = @( @{ from = 100000; to = 199999 } )  # AppSource range
                        }
                    }
                    { $appFile -like "*Project2App.app" } {
                        return @{
                            id = $script:project2AppId
                            name = "Project 2 App"
                            Version = "1.0.0.0" # Lower version than mocked installed version
                            idRanges = @( @{ from = 100000; to = 199999 } )  # AppSource range
                        }
                    }
                    { $appFile -like "*PRApp.app" } {
                        return @{
                            id = $script:prAppId
                            name = "PR App"
                            Version = "2.0.0.0"
                            idRanges = @( @{ from = 100000; to = 199999 } )  # AppSource range
                        }
                    }
                    { $appFile -like "*NotInstalled.app" } {
                        return @{
                            id = $script:notInstalledAppId
                            name = "Not Installed App"
                            Version = "1.0.0.0"
                        }
                    }
                    { $appFile -like "*SpecialApp.app" } {
                        return @{
                            id = $script:specialAppId
                            name = "Special App"
                            Version = "1.0.0.0"
                        }
                    }
                }
            }
            Mock Get-BcInstalledExtensions {
                return @(
                    @{
                        id = $script:appSourceApp1Id
                        isInstalled = $true
                        versionMajor = 1
                        versionMinor = 0
                        versionBuild = 0
                        versionRevision = 0
                        publishedAs = "Global"
                    },
                    @{
                        id = $script:pteApp1Id
                        isInstalled = $true
                        versionMajor = 1
                        versionMinor = 0
                        versionBuild = 0
                        versionRevision = 0
                        publishedAs = "Tenant"
                    },
                    @{
                        id = $script:appSourceAppTestId
                        isInstalled = $true
                        versionMajor = 1
                        versionMinor = 5
                        versionBuild = 0
                        versionRevision = 0
                        publishedAs = "Global"
                    },
                    @{
                        id = $script:devScopeAppId
                        isInstalled = $true
                        versionMajor = 1
                        versionMinor = 0
                        versionBuild = 0
                        versionRevision = 0
                        publishedAs = "Dev"
                    }
                    @{
                        id = $script:project2AppId
                        isInstalled = $true
                        versionMajor = 2
                        versionMinor = 0
                        versionBuild = 0
                        versionRevision = 0
                        publishedAs = "Global"
                    }
                )
            }
            Mock Sort-AppFilesByDependencies { }
            Mock Install-BcAppFromAppSource {
                $PesterBoundParameters.Keys | Should -Not -Contain 'applicationFamily'
                return $true
            }
            Mock PublishPTEApps { return $true }
            Mock Publish-PerTenantExtensionApps { throw "Dependencies must use the shared AL-Go publisher" }
            Mock Write-Host { }
        }

        AfterEach {
            Remove-Item -Path $env:GITHUB_WORKSPACE -Recurse -Force -ErrorAction SilentlyContinue
        }

        Describe "GetHeadRefFromPRId" {
            It 'Returns correct head ref from PR API response' {
                $result = GetHeadRefFromPRId -repository "test/repo" -prId "123" -token "test-token"

                $result | Should -Be "feature/test-branch"

                Assert-MockCalled GetHeaders -Exactly 1 -ParameterFilter { $token -eq "test-token" }
                Assert-MockCalled InvokeWebRequest -Exactly 1 -ParameterFilter {
                    $Uri -eq "https://api.github.com/repos/test/repo/pulls/123"
                }
            }

            It 'Calls API with correct parameters' {
                GetHeadRefFromPRId -repository "owner/repo" -prId "456" -token "another-token"

                Assert-MockCalled InvokeWebRequest -Exactly 1 -ParameterFilter {
                    $Uri -eq "https://api.github.com/repos/owner/repo/pulls/456"
                }
            }
        }

        Describe "GetDeploymentSettings" {
            BeforeAll {
                $script:deploymentEnvironmentsJson = @{
                    "Sandbox (PROD)" = @{
                        "EnvironmentName" = "sandbox"
                        "Projects" = "*"
                        "excludeAppIds" = @()
                    }
                } | ConvertTo-Json -Depth 10 -Compress
            }

            It 'Returns deployment settings for the environment when no DeployTo setting exists' {
                $result = GetDeploymentSettings -deploymentEnvironmentsJson $script:deploymentEnvironmentsJson -environmentName "Sandbox (PROD)" -settings @{}

                $result.EnvironmentName | Should -Be "sandbox"
                $result.Projects | Should -Be "*"
            }

            It 'Applies DeployTo environment setting overrides and adds new keys' {
                $settings = @{
                    "DeployToSandbox" = @{
                        "Projects" = "ProjectA"
                        "buildMode" = "Special"
                    }
                }
                $result = GetDeploymentSettings -deploymentEnvironmentsJson $script:deploymentEnvironmentsJson -environmentName "Sandbox (PROD)" -settings $settings

                $result.EnvironmentName | Should -Be "sandbox"
                $result.Projects | Should -Be "ProjectA"
                $result.buildMode | Should -Be "Special"
            }
        }

        Describe "GetAppsAndDependenciesFromArtifacts" {
            BeforeEach {
                # Create test artifact folder structure
                $artifactsFolder = Join-Path $env:GITHUB_WORKSPACE "artifacts"
                New-Item -Path $artifactsFolder -ItemType Directory -Force | Out-Null

                # Create project artifact folders
                $projectAppsFolder = Join-Path $artifactsFolder "project1-main-Apps-1.0.0.0"
                $projectTestAppsFolder = Join-Path $artifactsFolder "project1-main-TestApps-1.0.0.0"
                $projectDepsFolder = Join-Path $artifactsFolder "project1-main-Dependencies-1.0.0.0"
                $project2AppsFolder = Join-Path $env:GITHUB_WORKSPACE "artifacts/project2-main-Apps-1.0.0.0"
                $specialBuildModeFolder = Join-Path $env:GITHUB_WORKSPACE "artifacts/project1-main-SpecialApps-1.0.0.0" # For build mode test

                New-Item -Path $projectAppsFolder -ItemType Directory -Force | Out-Null
                New-Item -Path $projectTestAppsFolder -ItemType Directory -Force | Out-Null
                New-Item -Path $projectDepsFolder -ItemType Directory -Force | Out-Null
                New-Item -Path $project2AppsFolder -ItemType Directory -Force | Out-Null
                New-Item -Path $specialBuildModeFolder -ItemType Directory -Force | Out-Null

                # Create test .app files
                New-Item -Path (Join-Path $projectAppsFolder "AppSourceApp.app") -ItemType File -Force | Out-Null
                New-Item -Path (Join-Path $projectAppsFolder "PTEApp.app") -ItemType File -Force | Out-Null
                New-Item -Path (Join-Path $projectTestAppsFolder "AppSourceApp.Test.app") -ItemType File -Force | Out-Null
                New-Item -Path (Join-Path $projectDepsFolder "Dependency.app") -ItemType File -Force | Out-Null
                New-Item -Path (Join-Path $project2AppsFolder "Project2App.app") -ItemType File -Force | Out-Null
                New-Item -Path (Join-Path $specialBuildModeFolder "SpecialApp.app") -ItemType File -Force | Out-Null
            }

            It 'Returns apps and dependencies from artifacts folder' {
                $deploymentSettings = @{
                    Projects = "project1"
                    includeTestAppsInSandboxEnvironment = $false
                    excludeAppIds = @()
                    DependencyInstallMode = "install"
                }

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings

                $apps.Count | Should -Be 2
                $apps | Should -Contain (Join-Path $projectAppsFolder "AppSourceApp.app")
                $apps | Should -Contain (Join-Path $projectAppsFolder "PTEApp.app")

                $dependencies.Count | Should -Be 1
                $dependencies | Should -Contain (Join-Path $projectDepsFolder "Dependency.app")
            }

            It 'Includes test apps when includeTestAppsInSandboxEnvironment is true' {
                $deploymentSettings = @{
                    Projects = "project1"
                    includeTestAppsInSandboxEnvironment = $true
                    excludeAppIds = @()
                    DependencyInstallMode = "install"
                }

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings

                $apps.Count | Should -Be 3
                $apps | Should -Contain (Join-Path $projectTestAppsFolder "AppSourceApp.Test.app")
            }

            It 'Excludes apps with specified IDs' {
                $deploymentSettings = @{
                    Projects = "project1"
                    includeTestAppsInSandboxEnvironment = $false
                    excludeAppIds = @($script:appSourceApp1Id)
                    DependencyInstallMode = "install"
                }

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings

                $apps.Count | Should -Be 1
            }

            It 'Ignores dependencies when DependencyInstallMode is ignore' {
                $deploymentSettings = @{
                    Projects = "project1"
                    includeTestAppsInSandboxEnvironment = $false
                    excludeAppIds = @()
                    DependencyInstallMode = "ignore"
                }

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings

                $dependencies.Count | Should -Be 0
            }

            It 'Handles multiple projects' {
                $deploymentSettings = @{
                    Projects = "project1,project2"
                    includeTestAppsInSandboxEnvironment = $false
                    excludeAppIds = @()
                    DependencyInstallMode = "install"
                }

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings

                $apps.Count | Should -Be 3
                $apps | Should -Contain (Join-Path $project2AppsFolder "Project2App.app")
            }

            It 'Throws error when artifacts folder does not exist' {
                $deploymentSettings = @{
                    Projects = "project1"
                    includeTestAppsInSandboxEnvironment = $false
                    excludeAppIds = @()
                    DependencyInstallMode = "install"
                }

                { GetAppsAndDependenciesFromArtifacts -artifactsFolder "nonexistent" -deploymentSettings $deploymentSettings } | Should -Throw "*was not found*"
            }

            It 'Handles PR artifacts correctly' {
                $deploymentSettings = @{
                    Projects = "project1"
                    includeTestAppsInSandboxEnvironment = $false
                    excludeAppIds = @()
                    DependencyInstallMode = "install"
                }

                # Mock PR artifact scenario
                $artifactsVersion = "PR_123"

                # Mock GetHeadRefFromPRId to return a branch name
                Mock GetHeadRefFromPRId { return "feature_test-branch" }

                # Create PR-style artifact folder
                $prAppsFolder = Join-Path $env:GITHUB_WORKSPACE "artifacts/project1-feature_test-branch-Apps-PR123-20230101"
                New-Item -Path $prAppsFolder -ItemType Directory -Force | Out-Null
                New-Item -Path (Join-Path $prAppsFolder "PRApp.app") -ItemType File -Force | Out-Null

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -token 'token' -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings -artifactsVersion $artifactsVersion

                Assert-MockCalled GetHeadRefFromPRId -Exactly 1
                $apps.Count | Should -Be 1
                $apps | Should -Contain (Join-Path $prAppsFolder "PRApp.app")
            }

            It 'Warns when test apps are requested but not found' {
                $deploymentSettings = @{
                    Projects = "project1"
                    includeTestAppsInSandboxEnvironment = $true
                    excludeAppIds = @()
                    DependencyInstallMode = "install"
                }

                $artifactsFolder = Join-Path $env:GITHUB_WORKSPACE "artifacts"
                $projectTestAppsFolder = Join-Path $artifactsFolder "project1-main-TestApps-1.0.0.0"
                Remove-Item -Path $projectTestAppsFolder -Recurse -Force -ErrorAction SilentlyContinue

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings

                Assert-MockCalled OutputWarning -Exactly 1
            }

            It 'Filters artifacts based on the provided build mode in the deployment settings' {
                $deploymentSettings = @{
                    projects = "project1"
                    includeTestAppsInSandboxEnvironment = $false
                    excludeAppIds = @()
                    DependencyInstallMode = "install"
                    buildMode = "special"
                }

                $apps, $dependencies = GetAppsAndDependenciesFromArtifacts -artifactsFolder "artifacts" -deploymentSettings $deploymentSettings

                $apps.Count | Should -Be 1
                $apps | Should -Contain (Join-Path $specialBuildModeFolder "SpecialApp.app")
            }
        }

        Describe "CheckIfAppNeedsInstallOrUpgrade" {
            It 'Returns install needed when app is not installed and installMode is not ignore' {
                $appJson = @{
                    name = "Test App"
                    Version = "1.0.0.0"
                }
                $installedApp = $null
                $installMode = "install"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $true
                $needsUpgrade | Should -Be $false
                Assert-MockCalled Write-Host -ParameterFilter { $Object -like "*is not installed*" }
            }

            It 'Returns no install needed when app is not installed and installMode is ignore' {
                $appJson = @{
                    name = "Test App"
                    Version = "1.0.0.0"
                }
                $installedApp = $null
                $installMode = "ignore"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $false
                $needsUpgrade | Should -Be $false
            }

            It 'Returns upgrade needed when dependency version is higher and installMode is upgrade' {
                $appJson = @{
                    name = "Test App"
                    Version = "2.0.0.0"
                }
                $installedApp = @{
                    versionMajor = 1
                    versionMinor = 0
                    versionBuild = 0
                    versionRevision = 0
                }
                $installMode = "upgrade"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $false
                $needsUpgrade | Should -Be $true
                Assert-MockCalled Write-Host -ParameterFilter { $Object -like "*Needs upgrade*" }
            }

            It 'Returns no upgrade needed when dependency version is higher but installMode is not upgrade' {
                $appJson = @{
                    name = "Test App"
                    Version = "2.0.0.0"
                }
                $installedApp = @{
                    versionMajor = 1
                    versionMinor = 0
                    versionBuild = 0
                    versionRevision = 0
                }
                $installMode = "install"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $false
                $needsUpgrade | Should -Be $false
                Assert-MockCalled OutputWarning -ParameterFilter { $message -like "*Set DependencyInstallMode to 'upgrade'*" }
            }

            It 'Returns no action needed when dependency version equals installed version' {
                $appJson = @{
                    name = "Test App"
                    Version = "1.0.0.0"
                }
                $installedApp = @{
                    versionMajor = 1
                    versionMinor = 0
                    versionBuild = 0
                    versionRevision = 0
                }
                $installMode = "upgrade"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $false
                $needsUpgrade | Should -Be $false
                Assert-MockCalled Write-Host -ParameterFilter { $Object -like "*is already installed in version*" }
            }

            It 'Returns no action needed when dependency version is lower than installed version' {
                $appJson = @{
                    name = "Test App"
                    Version = "1.0.0.0"
                }
                $installedApp = @{
                    versionMajor = 2
                    versionMinor = 0
                    versionBuild = 0
                    versionRevision = 0
                }
                $installMode = "upgrade"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $false
                $needsUpgrade | Should -Be $false
                Assert-MockCalled Write-Host -ParameterFilter { $Object -like "*is already installed in version*which is higher than*" }
            }

            It 'Handles complex version numbers correctly' {
                $appJson = @{
                    name = "Test App"
                    Version = "1.2.3.4"
                }
                $installedApp = @{
                    versionMajor = 1
                    versionMinor = 2
                    versionBuild = 3
                    versionRevision = 3
                }
                $installMode = "upgrade"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $false
                $needsUpgrade | Should -Be $true
            }

            It 'Handles edge case where installed app has null version properties' {
                $appJson = @{
                    name = "Test App"
                    Version = "1.0.0.0"
                }
                $installedApp = @{
                    versionMajor = 0
                    versionMinor = 0
                    versionBuild = 0
                    versionRevision = 0
                }
                $installMode = "upgrade"

                $needsInstall, $needsUpgrade = CheckIfAppNeedsInstallOrUpgrade -appJson $appJson -installedApp $installedApp -installMode $installMode

                $needsInstall | Should -Be $false
                $needsUpgrade | Should -Be $true
            }
        }

        Describe "CheckInstalledApps" {
            It 'Uses the Admin installed snapshot for higher-version warnings without Automation' {
                $script:ptePublishingApi = 'AdminCenter'
                Mock Get-AdminCenterInstalledExtensions {
                    return [PSCustomObject]@{
                        id = 'admin-app'; displayName = 'Admin App'; isInstalled = $true
                        versionMajor = 2; versionMinor = 1; versionBuild = 3; versionRevision = 4
                    }
                }
                Mock Get-AppJsonFromAppFile { return @{ id = 'admin-app'; name = 'Admin App'; Version = '2.1.3.2' } }

                CheckInstalledApps -bcAuthContext @{} -environment Sandbox -appFiles @('Admin.app')

                Assert-MockCalled Get-AdminCenterInstalledExtensions -Exactly 1 -ParameterFilter {
                    $environment -eq 'Sandbox'
                }
                Assert-MockCalled Get-BcInstalledExtensions -Times 0
                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter { $message -like '*2.1.3.4*higher than 2.1.3.2*' }
            }
            It 'Does not warn when app version matches installed version' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("AppSourceApp.Test.app")

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1 -ParameterFilter {
                    $bcAuthContext.tenantId -eq "test-tenant" -and $environment -eq "test-env"
                }
                Assert-MockCalled Get-AppJsonFromAppFile -Exactly 1 -ParameterFilter {
                    $appFile -eq "AppSourceApp.Test.app"
                }
                # Should not call Write-Host with warning
                Assert-MockCalled Write-Host -Times 0 -ParameterFilter { $Object -like "*::WARNING::*" }
            }

            It 'Does not warn when app version is higher than installed version' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("AppSourceApp.app")

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1
                Assert-MockCalled Get-AppJsonFromAppFile -Exactly 1 -ParameterFilter {
                    $appFile -eq "AppSourceApp.app"
                }
                # Should not call Write-Host with warning for higher version
                Assert-MockCalled Write-Host -Times 0 -ParameterFilter { $Object -like "*::WARNING::*" }
            }

            It 'Warns when app version is lower than installed version' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("Project2App.app")

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1
                Assert-MockCalled Get-AppJsonFromAppFile -Exactly 1 -ParameterFilter {
                    $appFile -eq "Project2App.app"
                }
                # Should call OutputWarning with warning for lower version
                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter {
                    $message -like "*is already installed in version*which is higher than*"
                }
            }

            It 'Does not warn when app is not installed' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("NotInstalled.app")

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1
                Assert-MockCalled Get-AppJsonFromAppFile -Exactly 1 -ParameterFilter {
                    $appFile -eq "NotInstalled.app"
                }
                # Should not call OutputWarning for non-installed app
                Assert-MockCalled OutputWarning -Times 0
            }

            It 'Handles multiple app files correctly' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("AppSourceApp.Test.app", "AppSourceApp.app", "Project2App.app", "NotInstalled.app")

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1
                Assert-MockCalled Get-AppJsonFromAppFile -Exactly 4
                # Should only warn for the lower version app
                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter {
                    $message -like "*Project 2 App is already installed*"
                }
            }

            It 'Handles empty app files array' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @()

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1
                Assert-MockCalled Get-AppJsonFromAppFile -Times 0
                Assert-MockCalled Write-Host -Times 0 -ParameterFilter { $Object -like "*::WARNING::*" }
            }

            It 'Handles complex version comparison correctly' {
                # Mock for complex version scenario
                Mock Get-BcInstalledExtensions {
                    return @(
                        @{
                            id = "complex-version-app"
                            isInstalled = $true
                            versionMajor = 1
                            versionMinor = 2
                            versionBuild = 3
                            versionRevision = 4
                        }
                    )
                }

                Mock Get-AppJsonFromAppFile {
                    return @{
                        id = "complex-version-app"
                        name = "Complex Version App"
                        Version = "1.2.3.2"  # Lower revision number
                    }
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("ComplexVersion.app")

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                # Should warn because 1.2.3.2 < 1.2.3.4
                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter {
                    $message -like "*1.2.3.4*" -and $message -like "*1.2.3.2*"
                }
            }

            It 'Only considers installed extensions' {
                # Mock to return mix of installed and non-installed extensions
                Mock Get-BcInstalledExtensions {
                    return @(
                        @{
                            id = "00000000-0000-0000-0000-000000000001"
                            isInstalled = $true
                            versionMajor = 2
                            versionMinor = 0
                            versionBuild = 0
                            versionRevision = 0
                        },
                        @{
                            id = "00000000-0000-0000-0000-000000000002"
                            isInstalled = $false  # Not installed
                            versionMajor = 3
                            versionMinor = 0
                            versionBuild = 0
                            versionRevision = 0
                        }
                    )
                }

                Mock Get-AppJsonFromAppFile {
                    param($appFile)
                    if ($appFile -like "*App2*") {
                        return @{
                            id = "00000000-0000-0000-0000-000000000002"
                            name = "App 2"
                            Version = "1.0.0.0"
                        }
                    }
                    return @{
                        id = "00000000-0000-0000-0000-000000000001"
                        name = "App 1"
                        Version = "1.0.0.0"
                    }
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("App1.app", "App2.app")

                CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles

                # Should only warn for App1 (which is installed), not App2 (which is not installed)
                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter {
                    $message -like "*App 1*"
                }
                Assert-MockCalled OutputWarning -Times 0 -ParameterFilter {
                    $message -like "*App 2*"
                }
            }

            It 'Throws instead of warning when failOnDowngrade is set and app version is lower than installed version' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("Project2App.app")

                { CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles -failOnDowngrade } |
                    Should -Throw "Downgrade check failed:*Project 2 App*"
                Assert-MockCalled OutputWarning -Times 0
            }

            It 'Does not throw when failOnDowngrade is set and no app is downgraded' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $appFiles = @("AppSourceApp.Test.app", "AppSourceApp.app", "NotInstalled.app")

                { CheckInstalledApps -bcAuthContext $bcAuthContext -environment $environment -appFiles $appFiles -failOnDowngrade } |
                    Should -Not -Throw
            }
        }

        Describe "GetFailOnAppVersionDowngrade" {
            It 'Returns false when the setting is not defined' {
                GetFailOnAppVersionDowngrade -deploymentSettings @{} -settings @{} | Should -BeFalse
            }

            It 'Returns the global setting when DeployTo does not define it' {
                GetFailOnAppVersionDowngrade -deploymentSettings @{} -settings @{ failOnAppVersionDowngrade = $true } | Should -BeTrue
            }

            It 'Prefers the DeployTo setting over the global setting' {
                GetFailOnAppVersionDowngrade -deploymentSettings @{ failOnAppVersionDowngrade = $false } -settings @{ failOnAppVersionDowngrade = $true } | Should -BeFalse
                GetFailOnAppVersionDowngrade -deploymentSettings @{ failOnAppVersionDowngrade = $true } -settings @{ failOnAppVersionDowngrade = $false } | Should -BeTrue
            }
        }

        Describe "InstallOrUpgradeApps" {
            BeforeEach {
                Mock Copy-AppFilesToFolder { }

                Mock Get-ChildItem {
                    param($Path)
                    return @(
                        @{ FullName = Join-Path $Path "AppSourceApp.app" },
                        @{ FullName = Join-Path $Path "PTEApp.app" }
                    )
                }

                Mock New-Item { }
                Mock Remove-Item { }
                Mock Join-Path {
                    param($Path, $ChildPath)
                    return "$Path\$ChildPath"
                }
            }

            It 'Creates and cleans up temporary directory' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(
                        @{ FullName = Join-Path $Path "AppSourceApp.app" }
                    )
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("AppSourceApp.app")
                $installMode = "install"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled New-Item -Exactly 1 -ParameterFilter {
                    $ItemType -eq "Directory"
                }
                Assert-MockCalled Remove-Item -Exactly 1 -ParameterFilter {
                    $Force -eq $true -and $Recurse -eq $true
                }
            }

            It 'Copies app files to temporary folder' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("AppSourceApp.app", "PTEApp.app")
                $installMode = "install"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Copy-AppFilesToFolder -Exactly 1 -ParameterFilter {
                    $appFiles.Count -eq 2 -and $appFiles -contains "AppSourceApp.app" -and $appFiles -contains "PTEApp.app"
                }
            }

            It 'Gets installed extensions from environment' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(
                        @{ FullName = Join-Path $Path "AppSourceApp.app" }
                    )
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("AppSourceApp.app")
                $installMode = "install"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1 -ParameterFilter {
                    $bcAuthContext.tenantId -eq "test-tenant" -and $environment -eq "test-env"
                }
            }

            It 'Installs AppSource apps via AppSource when upgrade needed' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(
                        @{ FullName = Join-Path $Path "AppSourceApp.app" }
                    )
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("AppSourceApp.app")
                $installMode = "upgrade"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $script:appSourceApp1Id -and $acceptIsvEula -eq $true -and $installOrUpdateNeededDependencies -eq $true
                }
                Assert-MockCalled PublishPTEApps -Times 0
            }

            It 'Publishes PTE apps when upgrade needed' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(
                        @{ FullName = Join-Path $Path "PTEApp.app" }
                    )
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("PTEApp.app")
                $installMode = "upgrade"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Install-BcAppFromAppSource -Times 0
                Assert-MockCalled PublishPTEApps -Exactly 1 -ParameterFilter {
                    $appFiles.Count -eq 1 -and $SchemaSyncMode -eq "Add" -and
                    $bcAuthContext.tenantId -eq "test-tenant" -and $environment -eq "test-env"
                }
            }

            It 'Uses Admin installed PTE dependency checks without requiring Automation' {
                $script:ptePublishingApi = 'AdminCenter'
                Mock Get-ChildItem {
                    param($Path)
                    return @(@{ FullName = Join-Path $Path "PTEApp.app" })
                }
                Mock Get-AdminCenterInstalledExtensions {
                    return [PSCustomObject]@{
                        id = $script:pteApp1Id; displayName = 'PTE App'; isInstalled = $true
                        versionMajor = 1; versionMinor = 0; versionBuild = 0; versionRevision = 0
                        publishedAs = 'tenant'
                    }
                }

                InstallOrUpgradeApps -bcAuthContext @{} -environment Sandbox -apps @('PTEApp.app') -installMode upgrade

                Assert-MockCalled Get-AdminCenterInstalledExtensions -Exactly 1 -ParameterFilter {
                    $environment -eq 'Sandbox'
                }
                Assert-MockCalled Get-BcInstalledExtensions -Times 0
                Assert-MockCalled PublishPTEApps -Exactly 1 -ParameterFilter {
                    $environment -eq 'Sandbox' -and !$PesterBoundParameters.ContainsKey('deploymentTarget')
                }
            }

            It 'Preserves the Dev dependency exclusion using normalized Admin appType' {
                $script:ptePublishingApi = 'AdminCenter'
                Mock Get-ChildItem {
                    param($Path)
                    return @(@{ FullName = Join-Path $Path "DevScopeApp.app" })
                }
                Mock Get-AdminCenterInstalledExtensions {
                    return [PSCustomObject]@{
                        id = $script:devScopeAppId; displayName = 'Dev Scope App'; isInstalled = $true
                        versionMajor = 1; versionMinor = 0; versionBuild = 0; versionRevision = 0
                        publishedAs = 'dev'
                    }
                }

                InstallOrUpgradeApps -bcAuthContext @{} -environment Sandbox -apps @('DevScopeApp.app') -installMode upgrade

                Assert-MockCalled Get-BcInstalledExtensions -Times 0
                Assert-MockCalled Install-BcAppFromAppSource -Times 0
                Assert-MockCalled PublishPTEApps -Times 0
                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter { $message -like '*published in Dev scope*Cannot upgrade*' }
            }

            It 'Delegates PTE dependency publishing without requesting deferred installation' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(@{ FullName = Join-Path $Path "PTEApp.app" })
                }
                Mock PublishPTEApps {
                    $PesterBoundParameters.Keys | Should -Not -Contain 'schedule'
                }

                InstallOrUpgradeApps -bcAuthContext @{ tenantId = "test-tenant" } -environment "test-env" -apps @("PTEApp.app") -installMode "upgrade"

                Assert-MockCalled PublishPTEApps -Exactly 1 -ParameterFilter {
                    $appFiles.Count -eq 1 -and $appFiles[0] -like "*PTEApp.app" -and $SchemaSyncMode -eq "Add"
                }
                Assert-MockCalled Publish-PerTenantExtensionApps -Times 0
            }

            It 'Uses Force schema sync mode when installMode is ForceUpgrade' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(
                        @{ FullName = Join-Path $Path "PTEApp.app" }
                    )
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("PTEApp.app")
                $installMode = "ForceUpgrade"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled PublishPTEApps -Exactly 1 -ParameterFilter {
                    $SchemaSyncMode -eq "Force"
                }
            }

            It 'Propagates shared publishing errors without retrying and cleans up temporary files' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(@{ FullName = Join-Path $Path "PTEApp.app" })
                }
                Mock PublishPTEApps { throw "Publishing authorization failed" }

                { InstallOrUpgradeApps -bcAuthContext @{ tenantId = "test-tenant" } -environment "test-env" -apps @("PTEApp.app") -installMode "upgrade" } | Should -Throw "*Publishing authorization failed*"

                Assert-MockCalled PublishPTEApps -Exactly 1
                Assert-MockCalled Publish-PerTenantExtensionApps -Times 0
                Assert-MockCalled Install-BcAppFromAppSource -Times 0
                Assert-MockCalled Remove-Item -Exactly 1 -ParameterFilter { $Force -and $Recurse }
            }

            It 'Skips AppSource apps published in Dev scope when upgrade needed' {
                Mock Get-ChildItem {
                    param($Path)
                    return @(
                        @{ FullName = Join-Path $Path "DevScopeApp.app" }
                    )
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("DevScopeApp.app")
                $installMode = "upgrade"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should not install AppSource app when it's Dev scoped
                Assert-MockCalled Install-BcAppFromAppSource -Times 0
                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter {
                    $message -like "*is published in Dev scope*"
                }
            }

            It 'Handles mixed AppSource and PTE apps correctly' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("AppSourceApp.app", "PTEApp.app")
                $installMode = "upgrade"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should install AppSource app via AppSource
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $script:appSourceApp1Id
                }
                # Should publish PTE apps
                Assert-MockCalled PublishPTEApps -Exactly 1 -ParameterFilter {
                    $appFiles.Count -eq 1
                }
            }

            It 'Does nothing when no apps need install or upgrade' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("AppSourceApp.app", "PTEApp.app")
                $installMode = "install"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Install-BcAppFromAppSource -Times 0
                Assert-MockCalled PublishPTEApps -Times 0
            }

            It 'Handles empty apps array' {
                Mock Get-ChildItem {
                    return @()
                }

                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @()
                $installMode = "install"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Copy-AppFilesToFolder -Exactly 1 -ParameterFilter {
                    $appFiles.Count -eq 0
                }
                Assert-MockCalled Install-BcAppFromAppSource -Times 0
                Assert-MockCalled PublishPTEApps -Times 0
            }

            It 'Refreshes installed apps list after AppSource installation' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("AppSourceApp.app")
                $installMode = "upgrade"

                InstallOrUpgradeApps -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should call Get-BcInstalledExtensions twice: once initially, once after AppSource install
                Assert-MockCalled Get-BcInstalledExtensions -Exactly 2
            }
        }

        Describe "InstallUnknownDependencies" {
            It 'Installs new AppSource dependency successfully' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $nonInstalledAppId = "00000000-0000-0000-0000-000000000099"
                $apps = @("$($nonInstalledAppId):PTE_App_3.0.0.0.app")
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $nonInstalledAppId
                }
                Assert-MockCalled Get-BcInstalledExtensions -Exactly 2
            }

            It 'Upgrades existing AppSource dependency successfully' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("$($script:appSourceApp1Id):AppSource_App_3.0.0.0.app")
                $installMode = "upgrade"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $script:appSourceApp1Id -and
                    $acceptIsvEula -eq $true -and
                    $installOrUpdateNeededDependencies -eq $true -and
                    $allowInstallationOnProduction -eq $true
                }
            }

            It 'Skips apps marked as EXCLUDE' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $nonInstalledAppId = "00000000-0000-0000-0000-000000000099"
                $apps = @(
                    "$($script:appSourceApp1Id):Microsoft__EXCLUDE_TestApp_1.0.0.0.app",
                    "$($nonInstalledAppId):PTE_App_1.0.0.0.app"
                )
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should only install the non-excluded app
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $nonInstalledAppId
                }
            }

            It 'Handles apps with invalid version format' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $nonInstalledAppId = "00000000-0000-0000-0000-000000000099"
                $apps = @(
                    "$($script:appSourceApp1Id):InvalidVersionApp.app",
                    "$($nonInstalledAppId):PTE_App_1.0.0.0.app"
                )
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should only install the app with valid version
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $nonInstalledAppId
                }
            }

            It 'Warns when trying to upgrade Dev scope app' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("$($script:devScopeAppId):Dev_Scope_App_2.0.0.0.app")
                $installMode = "upgrade"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled OutputWarning -Exactly 1 -ParameterFilter {
                    $message -like "*Dev_Scope_App*" -and $message -like "*Dev scope*"
                }
                Assert-MockCalled Install-BcAppFromAppSource -Times 0
            }

            It 'Handles Dev scope app with trimmed publishedAs value' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("$($script:devScopeAppId):Dev_Scope_App_2.0.0.0.app")
                $installMode = "upgrade"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled OutputWarning -Exactly 1
                Assert-MockCalled Install-BcAppFromAppSource -Times 0
            }

            It 'Refreshes installed apps list after installation' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("$($script:notInstalledAppId):PTE_App_1.0.0.0.app")
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should call Get-BcInstalledExtensions twice: once initially, once after installation
                Assert-MockCalled Get-BcInstalledExtensions -Exactly 2
            }

            It 'Processes multiple apps correctly' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @(
                    "$($script:appSourceApp1Id):AppSource_App_3.0.0.0.app",  # Upgrade
                    "$($script:notInstalledAppId):PTE_App_1.0.0.0.app",              # Install new
                    "$($script:appSourceAppTestId):Microsoft__EXCLUDE_TestApp_1.0.0.0.app"  # Exclude
                )
                $installMode = "upgrade"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should install 2 apps (exclude the EXCLUDE one)
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 2
                Assert-MockCalled Install-BcAppFromAppSource -ParameterFilter { $appId -eq $script:appSourceApp1Id }
                Assert-MockCalled Install-BcAppFromAppSource -ParameterFilter { $appId -eq $notInstalledAppId }
            }

            It 'Handles empty apps array' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @()
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                Assert-MockCalled Install-BcAppFromAppSource -Times 0
                Assert-MockCalled Get-BcInstalledExtensions -Exactly 1
            }

            It 'Handles malformed app string gracefully' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @(
                    "malformed-app-string",
                    "$($script:notInstalledAppId):PTE_App_1.0.0.0.app"
                )
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should only install the valid app
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $script:notInstalledAppId
                }
            }

            It 'Uses CheckIfAppNeedsInstallOrUpgrade correctly for install mode' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("$($script:notInstalledAppId):PTE_App_1.0.0.0.app")
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Since app is not installed and mode is install, should install
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1
            }

            It 'Uses CheckIfAppNeedsInstallOrUpgrade correctly for upgrade mode' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @("$($script:appSourceApp1Id):AppSource_App_3.0.0.0.app")
                $installMode = "upgrade"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Since app is installed with lower version and mode is upgrade, should upgrade
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1
            }

            It 'Handles version parsing edge cases' {
                $bcAuthContext = @{ tenantId = "test-tenant" }
                $environment = "test-env"
                $apps = @(
                    "$($script:notInstalledAppId):App_With_Multiple_Versions_1.0.0.0_2.0.0.0.app",
                    "$($script:pteApp1Id):App_No_Version.app",
                    "$($script:appSourceAppTestId):App_Short_Version_1.0.app"
                )
                $installMode = "install"

                InstallUnknownDependencies -bcAuthContext $bcAuthContext -environment $environment -apps $apps -installMode $installMode

                # Should only install the app with properly formatted version (first one)
                Assert-MockCalled Install-BcAppFromAppSource -Exactly 1 -ParameterFilter {
                    $appId -eq $script:notInstalledAppId
                }
            }
        }
    }
}
