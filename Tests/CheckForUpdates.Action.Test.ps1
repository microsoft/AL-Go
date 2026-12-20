Get-Module TestActionsHelper | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'TestActionsHelper.psm1')
Import-Module (Join-Path $PSScriptRoot "../Actions/TelemetryHelper.psm1")
Import-Module (Join-Path $PSScriptRoot '../Actions/.Modules/ReadSettings.psm1')
$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

# Computed here (not in BeforeAll) because -Skip: expressions are evaluated at discovery time, and
# these variables are used by -Skip: expressions in Describe blocks throughout this file.
# $IsWindows doesn't exist in Windows PowerShell 5.1, which only ever runs on Windows anyway.
$script:isWindowsPlatform = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
$script:isLinuxPlatform = ($PSVersionTable.PSVersion.Major -ge 6) -and $IsLinux

# Determine if the runner has the capability to create symlinks
$script:hasSymlinkCapability = $true
if ($script:isWindowsPlatform) {
    # Probe once whether this runner can create symlinks; Junctions never need this privilege, SymbolicLinks do
    $probeLinkPath = Join-Path ([System.IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString())
    try {
        New-Item -ItemType SymbolicLink -Path $probeLinkPath -Target $PSScriptRoot -ErrorAction Stop | Out-Null
    }
    catch {
        $script:hasSymlinkCapability = $false
    }
    finally {
        Remove-Item -Path $probeLinkPath -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe "CheckForUpdates Action Tests" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'actionScript', Justification = 'False positive.')]
        $actionScript = GetActionScript -scriptRoot $scriptRoot -scriptName "$actionName.ps1"
    }

    It 'Compile Action' {
        Invoke-Expression $actionScript
    }

    It 'Test action.yaml matches script' {
        $outputs = [ordered]@{
        }
        YamlTest -scriptRoot $scriptRoot -actionName $actionName -actionScript $actionScript -outputs $outputs
    }

    It 'Test that Update AL-Go System Files uses fixes runs-on' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $updateYamlFile = Join-Path $scriptRoot "..\..\Templates\Per Tenant Extension\.github\workflows\UpdateGitHubGoSystemFiles.yaml"
        $updateYaml = [Yaml]::Load($updateYamlFile)
        $updateYaml.content | Where-Object { $_ -like '*runs-on:*' } | ForEach-Object {
            $_.Trim() | Should -Be 'runs-on: windows-latest' -Because "Expected 'runs-on: windows-latest', in order to hardcode runner to windows-latest, but got $_"
        }
    }

    It 'Create Release runs update checks independently but waits for them before finalizing in <template>' -TestCases @(
        @{ template = 'AppSource App' }
        @{ template = 'Per Tenant Extension' }
    ) {
        Param($template)

        . (Join-Path $scriptRoot "yamlclass.ps1")
        $yaml = [Yaml]::Load((Join-Path $scriptRoot "..\..\Templates\$template\.github\workflows\CreateRelease.yaml"))

        $yaml.Get('jobs:/CheckForUpdates:/steps:/- name: Check for updates to AL-Go system files') | Should -Not -BeNullOrEmpty
        $yaml.Get('jobs:/CheckForUpdates:/needs:') | Should -BeNullOrEmpty
        ($yaml.Get('jobs:/CreateRelease:/needs:').content -join '') | Should -Be 'needs: [ ]'
        ($yaml.Get('jobs:/PostProcess:/needs:').content -join '') | Should -Match '\bCheckForUpdates\b'
        ($yaml.Get('jobs:/PostProcess:/if:').content -join '') | Should -Be 'if: always()'
    }
}

Describe "CheckForUpdates Action: runtime behavior" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'scriptPath', Justification = 'False positive.')]
        $scriptPath = Join-Path $scriptRoot "$actionName.ps1"
        . (Join-Path -Path $scriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        $rootFolder = Join-Path $PSScriptRoot "checkForUpdatesRuntimeTests"
        New-Item -Path $rootFolder -ItemType Directory -Force | Out-Null
    }

    AfterAll {
        Remove-Item -Path $rootFolder -Recurse -Force -ErrorAction SilentlyContinue
    }

    BeforeEach {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalGitHubWorkspace', Justification = 'False positive.')]
        $originalGitHubWorkspace = $env:GITHUB_WORKSPACE
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalGitHubRepository', Justification = 'False positive.')]
        $originalGitHubRepository = $env:GITHUB_REPOSITORY
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalGitHubServerUrl', Justification = 'False positive.')]
        $originalGitHubServerUrl = $env:GITHUB_SERVER_URL
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'originalLocation', Justification = 'False positive.')]
        $originalLocation = Get-Location

        $originalSettingsEnvironment = @{}
        foreach ($variableName in @('ALGoOrgSettings', 'ALGoRepoSettings', 'ALGoEnvSettings')) {
            $originalSettingsEnvironment[$variableName] = [Environment]::GetEnvironmentVariable($variableName)
            [Environment]::SetEnvironmentVariable($variableName, $null)
        }

        $testRepoName = 'contoso/check-for-updates-runtime-tests'

        $testTemplateFolder = Join-Path $rootFolder 'template'
        $testWorkspaceFolder = Join-Path $rootFolder 'workspace'
        $testCloneRoot = Join-Path $rootFolder 'clone'

        $testSettings = @{
            templateSha = 'sha123456789'
            templateUrl = 'https://github.com/microsoft/AL-Go-PTE@main'
            type = 'PTE'
            projects = @()
            'runs-on' = 'windows-latest'
            shell = 'powershell'
        }

        $fakeToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('fake-pat'))

        Mock DownloadAndImportBcContainerHelper {}
        Mock DownloadTemplateRepository { return $testTemplateFolder }
        Mock GetSrcFolder { return $testTemplateFolder }
        Mock IsDirectALGo { return $true }
        Mock GetProjectsFromRepository { return @('.') }
        Mock OutputWarning {}
        Mock OutputNotice {}
        Mock RunAndCheck { return 'sha123456789' }
        Mock invoke-git {}
        Mock GetAccessToken { return $fakeToken }
        Mock gh { '[]' }
        Mock CloneIntoNewFolder { Set-Location -Path $testCloneRoot; "https://fake.example.com/$testRepoName.git"; 'update-al-go-system-files/branch' }
        Mock CommitFromNewFolder { return $true }
        Mock UpdateSettingsFile {}

        New-Item -Path $testTemplateFolder -ItemType Directory -Force | Out-Null
        New-Item -Path $testWorkspaceFolder -ItemType Directory -Force | Out-Null
        New-Item -Path $testCloneRoot -ItemType Directory -Force | Out-Null

        New-Item -Path (Join-Path $testWorkspaceFolder '.github') -ItemType Directory -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($testSettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8

        Set-Location $testWorkspaceFolder
        $env:GITHUB_WORKSPACE = $testWorkspaceFolder
        $env:GITHUB_REPOSITORY = $testRepoName
        $env:GITHUB_SERVER_URL = 'https://github.com'
    }

    AfterEach {
        Set-Location $originalLocation
        $env:GITHUB_WORKSPACE = $originalGitHubWorkspace
        $env:GITHUB_REPOSITORY = $originalGitHubRepository
        $env:GITHUB_SERVER_URL = $originalGitHubServerUrl

        foreach ($variableName in $originalSettingsEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($variableName, $originalSettingsEnvironment[$variableName])
        }

        if (Test-Path -LiteralPath $testTemplateFolder) {
            Remove-Item -Path $testTemplateFolder -Recurse -Force
        }
        if (Test-Path -LiteralPath $testWorkspaceFolder) {
            Remove-Item -Path $testWorkspaceFolder -Recurse -Force
        }
        if (Test-Path -LiteralPath $testCloneRoot) {
            Remove-Item -Path $testCloneRoot -Recurse -Force
        }
    }

    It 'Reads initial settings without execution-specific contexts' {
        Mock ReadSettings { [PSCustomObject]$testSettings }
        Mock GetFilesToUpdate { Write-Output @() -NoEnumerate; Write-Output @() -NoEnumerate }

        . $scriptPath -templateUrl $testSettings.templateUrl -downloadLatest $true -update N

        Should -Invoke ReadSettings -Exactly 1 -ParameterFilter {
            $buildMode -ceq '' -and $project -ceq '' -and $workflowName -ceq '' -and
            $userName -ceq '' -and $branchName -ceq '' -and $trigger -ceq '' -and
            ($null -eq $repoName -or $repoName -ceq $env:GITHUB_REPOSITORY)
        }
    }

    It 'Reads, updates and removes with literal bracketed paths' {
        Mock GetFilesToUpdate { Write-Output $testFilesToInclude -NoEnumerate; Write-Output $testFilesToExclude -NoEnumerate }
        $newSource = Join-Path $testTemplateFolder 'New[1].txt'
        $newDestination = Join-Path $testWorkspaceFolder 'New[1].txt'
        Set-Content -LiteralPath $newSource -Value 'new content'
        Set-Content -LiteralPath (Join-Path $testTemplateFolder 'New1.txt') -Value 'wrong source'
        Set-Content -LiteralPath (Join-Path $testWorkspaceFolder 'New1.txt') -Value 'wrong destination'
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'New1.txt') -Value 'keep me'

        $changedSource = Join-Path $testTemplateFolder 'Changed[1].txt'
        $changedDestination = Join-Path $testWorkspaceFolder 'Changed[1].txt'
        Set-Content -LiteralPath $changedSource -Value 'new content'
        Set-Content -LiteralPath $changedDestination -Value 'old content'
        Set-Content -LiteralPath (Join-Path $testTemplateFolder 'Changed1.txt') -Value 'wrong source'
        Set-Content -LiteralPath (Join-Path $testWorkspaceFolder 'Changed1.txt') -Value 'wrong destination'
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Changed[1].txt') -Value 'old content'
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Changed1.txt') -Value 'keep me'

        $unchangedSource = Join-Path $testTemplateFolder 'Same[1].txt'
        $unchangedDestination = Join-Path $testWorkspaceFolder 'Same[1].txt'
        Set-Content -LiteralPath $unchangedSource -Value 'same content'
        Set-Content -LiteralPath $unchangedDestination -Value 'same content'
        Set-Content -LiteralPath (Join-Path $testTemplateFolder 'Same1.txt') -Value 'wrong source'
        Set-Content -LiteralPath (Join-Path $testWorkspaceFolder 'Same1.txt') -Value 'wrong destination'
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Same[1].txt') -Value 'same content'
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Same1.txt') -Value 'keep me'

        $workflowSource = Join-Path $testTemplateFolder 'Workflow[1].yaml'
        $workflowOriginalSource = Join-Path $testTemplateFolder 'WorkflowOriginal[1].yaml'
        $workflowDestination = Join-Path $testWorkspaceFolder 'Workflow[1].yaml'
        $workflowLines = @('jobs:', '  Build:', '    runs-on: [ windows-latest ]')
        $workflowTemplateCustomJobLines = @('  CustomJob-Template:', '    runs-on: [ windows-latest ]')
        $workflowDestinationCustomJobLines = @('  CustomJob-Destination:', '    runs-on: [ windows-latest ]')
        Set-Content -LiteralPath $workflowSource -Value (@('name: Custom') + $workflowLines + $workflowTemplateCustomJobLines)
        Set-Content -LiteralPath $workflowOriginalSource -Value (@('name: Original') + $workflowLines)
        Set-Content -LiteralPath $workflowDestination -Value (@('name: Destination') + $workflowLines + $workflowDestinationCustomJobLines)
        Set-Content -LiteralPath (Join-Path $testTemplateFolder 'Workflow1.yaml') -Value (@('name: Wrong custom') + $workflowLines)
        Set-Content -LiteralPath (Join-Path $testTemplateFolder 'WorkflowOriginal1.yaml') -Value (@('name: Wrong original') + $workflowLines)
        Set-Content -LiteralPath (Join-Path $testWorkspaceFolder 'Workflow1.yaml') -Value (@('name: Wrong destination') + $workflowLines)
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Workflow[1].yaml') -Value (@('name: Old content') + $workflowLines)
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Workflow1.yaml') -Value (@('name: Keep me') + $workflowLines)

        $excludedDestination = Join-Path $testWorkspaceFolder 'Old[1].txt'
        Set-Content -LiteralPath $excludedDestination -Value 'remove me'
        Set-Content -LiteralPath (Join-Path $testWorkspaceFolder 'Old1.txt') -Value 'keep me'
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Old[1].txt') -Value 'remove me'
        Set-Content -LiteralPath (Join-Path $testCloneRoot 'Old1.txt') -Value 'keep me'

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
        $testFilesToInclude = @(
            @{ sourceFullPath = $newSource; originalSourceFullPath = $null; type = ''; destinationFullPath = $newDestination }
            @{ sourceFullPath = $changedSource; originalSourceFullPath = $null; type = ''; destinationFullPath = $changedDestination }
            @{ sourceFullPath = $unchangedSource; originalSourceFullPath = $null; type = ''; destinationFullPath = $unchangedDestination }
            @{ sourceFullPath = $workflowSource; originalSourceFullPath = $workflowOriginalSource; type = 'workflow'; destinationFullPath = (Join-Path $testWorkspaceFolder 'Workflow[1].yaml') }
        )
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToExclude', Justification = 'False positive.')]
        $testFilesToExclude = @(
            @{ destinationFullPath = $excludedDestination }
        )

        . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update Y -updateBranch 'update-al-go-system-files' -token $fakeToken -directCommit $true -actor 'test-actor'

        $updateFiles.Count | Should -Be 3
        $updateFiles[0].DstFile | Should -Be 'New[1].txt'
        $updateFiles[0].content | Should -Be 'new content'
        $updateFiles[1].DstFile | Should -Be 'Changed[1].txt'
        $updateFiles[1].content | Should -Be 'new content'
        $updateFiles[2].DstFile | Should -Be 'Workflow[1].yaml'
        $updateFiles[2].content | Should -Match '(?s)^name: Original.*CustomJob-Template:.*CustomJob-Destination:'
        @($removeFiles).Count | Should -Be 1
        @($removeFiles)[0] | Should -Be (Join-Path '.' 'Old[1].txt')

        Get-Content -LiteralPath (Join-Path $testCloneRoot 'New[1].txt') | Should -Be 'new content'
        Get-Content -LiteralPath (Join-Path $testCloneRoot 'New1.txt') | Should -Be 'keep me'

        Get-Content -LiteralPath (Join-Path $testCloneRoot 'Changed[1].txt') | Should -Be 'new content'
        Get-Content -LiteralPath (Join-Path $testCloneRoot 'Changed1.txt') | Should -Be 'keep me'

        Get-Content -LiteralPath (Join-Path $testCloneRoot 'Same[1].txt') | Should -Be 'same content'
        Get-Content -LiteralPath (Join-Path $testCloneRoot 'Same1.txt') | Should -Be 'keep me'

        Get-Content -LiteralPath (Join-Path $testCloneRoot 'Workflow[1].yaml') -Raw | Should -Match '(?s)^name: Original.*CustomJob-Template:.*CustomJob-Destination:'
        Get-Content -LiteralPath (Join-Path $testCloneRoot 'Workflow1.yaml') -Raw | Should -Match '^name: Keep me'

        Test-Path -LiteralPath (Join-Path $testCloneRoot 'Old[1].txt') | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $testCloneRoot 'Old1.txt') | Should -Be 'keep me'
    }

    It 'Applies workflow customizations from case-distinct original sources on Linux' -Skip:(-not $script:isLinuxPlatform) {
        Mock GetFilesToUpdate { Write-Output $testFilesToInclude -NoEnumerate; Write-Output @() -NoEnumerate }
        $workflowSource = Join-Path $testTemplateFolder 'Workflow.yaml'
        $workflowOriginalSource = Join-Path $testTemplateFolder 'WORKFLOW.yaml'
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'CustomizedYamlSnippet-TemplateRepository.txt') -Destination $workflowSource
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'YamlSnippet.txt') -Destination $workflowOriginalSource

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
        $testFilesToInclude = @(
            @{ sourceFullPath = $workflowSource; originalSourceFullPath = $workflowOriginalSource; type = 'workflow'; destinationFullPath = (Join-Path $testWorkspaceFolder 'Workflow.yaml') }
        )

        . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N

        Should -Invoke OutputWarning -Exactly 1
        Should -Invoke OutputWarning -Exactly 1 -ParameterFilter { $message -like '*There are updates for your AL-Go system*' }
        $updateFiles.Count | Should -Be 1
        $updateFiles[0].DstFile | Should -Be 'Workflow.yaml'
        $updateFiles[0].content | Should -Match 'CustomJob-MyCustomTemplateJob:'
    }

    It 'Applies no workflow customizations from case-distinct original sources on Windows' -Skip:(-not $script:isWindowsPlatform) {
        Mock GetFilesToUpdate { Write-Output $testFilesToInclude -NoEnumerate; Write-Output @() -NoEnumerate }
        $workflowSource = Join-Path $testTemplateFolder 'Workflow.yaml'
        $workflowOriginalSource = Join-Path $testTemplateFolder 'WORKFLOW.yaml'
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'CustomizedYamlSnippet-TemplateRepository.txt') -Destination $workflowSource
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'YamlSnippet.txt') -Destination $workflowOriginalSource

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
        $testFilesToInclude = @(
            @{ sourceFullPath = $workflowSource; originalSourceFullPath = $workflowOriginalSource; type = 'workflow'; destinationFullPath = (Join-Path $testWorkspaceFolder 'Workflow.yaml') }
        )

        . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N

        Should -Invoke OutputWarning -Exactly 1
        Should -Invoke OutputWarning -Exactly 1 -ParameterFilter { $message -like '*There are updates for your AL-Go system*' }
        $updateFiles.Count | Should -Be 1
        $updateFiles[0].DstFile | Should -Be 'Workflow.yaml'
        $updateFiles[0].content | Should -Not -Match 'CustomJob-MyCustomTemplateJob:'
    }

    Context 'Physical path safety' {
        BeforeEach {
            $testFilesToInclude = @()
            $testFilesToExclude = @()
            Mock GetFilesToUpdate { Write-Output $testFilesToInclude -NoEnumerate; Write-Output $testFilesToExclude -NoEnumerate }
        }

        AfterEach {
            $testLinkPaths = @(
                (Join-Path $testTemplateFolder 'redirected')
                (Join-Path $testTemplateFolder 'FOLDER')
                (Join-Path $testTemplateFolder 'file.txt')
                (Join-Path $testWorkspaceFolder 'redirectedInWorkspace')
                (Join-Path $testCloneRoot 'redirectedInClone')
            )
            foreach ($linkPath in $testLinkPaths) {
                $linkItem = Get-Item -LiteralPath $linkPath -Force -ErrorAction SilentlyContinue
                if ($linkItem -and $linkItem.LinkType -in @('Junction', 'SymbolicLink')) {
                    if ($linkItem.PSIsContainer) {
                        [System.IO.Directory]::Delete($linkPath)
                    }
                    else {
                        Remove-Item -LiteralPath $linkPath -Force
                    }
                }
            }
        }

        Context 'Template source folder redirects' {
            BeforeAll {
                $realGetSrcFolder = (Get-Item function:GetSrcFolder).ScriptBlock
            }

            BeforeEach {
                $primaryDownloadFolder = Join-Path $TestDrive 'primaryDownload'
                $primarySourceFolder = Join-Path $primaryDownloadFolder 'repo'
                $originalDownloadFolder = Join-Path $TestDrive 'originalDownload'
                $originalSourceFolder = Join-Path $originalDownloadFolder 'repo/Templates/Per Tenant Extension'
                $externalTemplateFolder = Join-Path $TestDrive 'externalTemplate'
                $rootLinkPath = ''
                $workspaceSettingsHash = (Get-FileHash -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile)).Hash

                New-Item -ItemType Directory -Path (Join-Path $primarySourceFolder '.github/workflows') -Force | Out-Null
                New-Item -ItemType Directory -Path (Join-Path $originalSourceFolder '.github/workflows') -Force | Out-Null

                Mock GetSrcFolder { & $realGetSrcFolder -repoType $repoType -templateUrl $templateUrl -templateFolder $templateFolder -srcPath $srcPath }
                Mock IsDirectALGo { return $templateUrl -like 'https://github.com/*/AL-Go@*' }
                Mock DownloadTemplateRepository { return $primaryDownloadFolder } -ParameterFilter { $templateUrl -eq 'https://github.com/contoso/template@main' }
                Mock DownloadTemplateRepository { return $originalDownloadFolder } -ParameterFilter { $templateUrl -eq 'https://github.com/contoso/AL-Go@main' }
            }

            AfterEach {
                if ($rootLinkPath) {
                    [System.IO.Directory]::Delete($rootLinkPath)
                }
                Remove-Item -LiteralPath $primaryDownloadFolder, $originalDownloadFolder, $externalTemplateFolder -Recurse -Force -ErrorAction SilentlyContinue
            }

            It 'Rejects a primary template source folder redirected through a junction before selecting files' -Skip:(-not $script:isWindowsPlatform) {
                Move-Item -LiteralPath $primarySourceFolder -Destination $externalTemplateFolder
                New-Item -ItemType Junction -Path $primarySourceFolder -Target $externalTemplateFolder | Out-Null
                $rootLinkPath = $primarySourceFolder

                { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage 'Unsafe path blocked: template folder *'

                (Get-FileHash -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile)).Hash | Should -Be $workspaceSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
            }

            It 'Rejects a primary template source folder redirected through a symlink before selecting files' -Skip:(-not $script:hasSymlinkCapability) {
                Move-Item -LiteralPath $primarySourceFolder -Destination $externalTemplateFolder
                New-Item -ItemType SymbolicLink -Path $primarySourceFolder -Target $externalTemplateFolder | Out-Null
                $rootLinkPath = $primarySourceFolder

                { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage 'Unsafe path blocked: template folder *'

                (Get-FileHash -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile)).Hash | Should -Be $workspaceSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
            }

            It 'Rejects an original template source folder redirected through a junction when using a custom template' -Skip:(-not $script:isWindowsPlatform) {
                Set-Content -LiteralPath (Join-Path $primarySourceFolder $RepoSettingsFile) -Value '{"templateUrl":"https://github.com/contoso/AL-Go@main"}' -Encoding UTF8
                Move-Item -LiteralPath $originalSourceFolder -Destination $externalTemplateFolder
                New-Item -ItemType Junction -Path $originalSourceFolder -Target $externalTemplateFolder | Out-Null
                $rootLinkPath = $originalSourceFolder

                { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage 'Unsafe path blocked: original template folder *'

                Should -Invoke DownloadTemplateRepository -Exactly 1 -ParameterFilter { $templateUrl -eq 'https://github.com/contoso/AL-Go@main' }
                (Get-FileHash -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile)).Hash | Should -Be $workspaceSettingsHash
                Test-Path -LiteralPath (Join-Path $testWorkspaceFolder $CustomTemplateRepoSettingsFile) | Should -BeFalse
                Test-Path -LiteralPath (Join-Path $testWorkspaceFolder $CustomTemplateProjectSettingsFile) | Should -BeFalse
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
            }

            It 'Rejects an original template source folder redirected through a symlink when using a custom template' -Skip:(-not $script:hasSymlinkCapability) {
                Set-Content -LiteralPath (Join-Path $primarySourceFolder $RepoSettingsFile) -Value '{"templateUrl":"https://github.com/contoso/AL-Go@main"}' -Encoding UTF8
                Move-Item -LiteralPath $originalSourceFolder -Destination $externalTemplateFolder
                New-Item -ItemType SymbolicLink -Path $originalSourceFolder -Target $externalTemplateFolder | Out-Null
                $rootLinkPath = $originalSourceFolder

                { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage 'Unsafe path blocked: original template folder *'

                Should -Invoke DownloadTemplateRepository -Exactly 1 -ParameterFilter { $templateUrl -eq 'https://github.com/contoso/AL-Go@main' }
                (Get-FileHash -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile)).Hash | Should -Be $workspaceSettingsHash
                Test-Path -LiteralPath (Join-Path $testWorkspaceFolder $CustomTemplateRepoSettingsFile) | Should -BeFalse
                Test-Path -LiteralPath (Join-Path $testWorkspaceFolder $CustomTemplateProjectSettingsFile) | Should -BeFalse
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
            }
        }

        Context 'Template repository settings redirects' {
            BeforeEach {
                Mock IsDirectALGo { return $false }
                $externalFolder = Join-Path $TestDrive 'externalTemplateSettings'
                New-Item -ItemType Directory -Path $externalFolder -Force | Out-Null
                $externalSettingsFile = Join-Path $externalFolder $RepoSettingsFileName
                Set-Content -LiteralPath $externalSettingsFile -Value '{"external":"untouched"}' -Encoding UTF8
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'externalSettingsHash', Justification = 'False positive.')]
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'templateSettingsFile', Justification = 'False positive.')]
                $templateSettingsFile = Join-Path $testTemplateFolder $RepoSettingsFile
            }

            AfterEach {
                $settingsItem = Get-Item -LiteralPath $templateSettingsFile -Force -ErrorAction SilentlyContinue
                if ($settingsItem -and $settingsItem.LinkType) {
                    Remove-Item -LiteralPath $templateSettingsFile -Force
                }

                $githubFolder = Join-Path $testTemplateFolder '.github'
                $githubItem = Get-Item -LiteralPath $githubFolder -Force -ErrorAction SilentlyContinue
                if ($githubItem -and $githubItem.LinkType -in @('Junction', 'SymbolicLink')) {
                    [System.IO.Directory]::Delete($githubFolder)
                }
            }

            It 'Rejects template repository settings redirected through a junction' -Skip:(-not $script:isWindowsPlatform) {
                $githubFolder = Join-Path $testTemplateFolder '.github'
                New-Item -ItemType Junction -Path $githubFolder -Target $externalFolder -Force | Out-Null

                { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: template repository settings '$templateSettingsFile' does not physically resolve to itself*"

                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -Be $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
            }

            It 'Rejects template repository settings redirected through a folder symlink' -Skip:(-not $script:hasSymlinkCapability) {
                $githubFolder = Join-Path $testTemplateFolder '.github'
                New-Item -ItemType SymbolicLink -Path $githubFolder -Target $externalFolder -Force | Out-Null

                { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: template repository settings '$templateSettingsFile' does not physically resolve to itself*"

                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -Be $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
            }

            It 'Rejects template repository settings redirected through a file symlink' -Skip:(-not $script:hasSymlinkCapability) {
                New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
                New-Item -ItemType SymbolicLink -Path $templateSettingsFile -Target $externalSettingsFile -Force | Out-Null

                { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: template repository settings '$templateSettingsFile' does not physically resolve to itself*"

                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -Be $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
            }
        }

        Context 'Clone repository settings redirects' {
            BeforeEach {
                Mock Test-HasSystemFileChanges { return $true }
                $templateFile = Join-Path $testTemplateFolder 'pendingUpdate.txt'
                $workspaceFile = Join-Path $testWorkspaceFolder 'pendingUpdate.txt'
                $cloneFile = Join-Path $testCloneRoot 'pendingUpdate.txt'
                $workspaceRemovalFile = Join-Path $testWorkspaceFolder 'pendingRemoval.txt'
                $cloneRemovalFile = Join-Path $testCloneRoot 'pendingRemoval.txt'
                Set-Content -LiteralPath $templateFile -Value 'new content' -Encoding UTF8
                Set-Content -LiteralPath $workspaceFile -Value 'old content' -Encoding UTF8
                Set-Content -LiteralPath $cloneFile -Value 'old content' -Encoding UTF8
                Set-Content -LiteralPath $workspaceRemovalFile -Value 'keep me' -Encoding UTF8
                Set-Content -LiteralPath $cloneRemovalFile -Value 'keep me' -Encoding UTF8

                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
                $testFilesToInclude = @(
                    @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = $workspaceFile }
                )
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToExclude', Justification = 'False positive.')]
                $testFilesToExclude = @(@{ destinationFullPath = $workspaceRemovalFile })

                $externalFolder = Join-Path $TestDrive 'externalCloneSettings'
                New-Item -ItemType Directory -Path $externalFolder -Force | Out-Null
                $externalSettingsFile = Join-Path $externalFolder $RepoSettingsFileName
                Set-Content -LiteralPath $externalSettingsFile -Value '{"external":"untouched"}' -Encoding UTF8
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'externalSettingsHash', Justification = 'False positive.')]
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'cloneSettingsFile', Justification = 'False positive.')]
                $cloneSettingsFile = Join-Path $testCloneRoot $RepoSettingsFile
            }

            AfterEach {
                $settingsItem = Get-Item -LiteralPath $cloneSettingsFile -Force -ErrorAction SilentlyContinue
                if ($settingsItem -and $settingsItem.LinkType) {
                    Remove-Item -LiteralPath $cloneSettingsFile -Force
                }

                $githubFolder = Join-Path $testCloneRoot '.github'
                $githubItem = Get-Item -LiteralPath $githubFolder -Force -ErrorAction SilentlyContinue
                if ($githubItem -and $githubItem.LinkType -in @('Junction', 'SymbolicLink')) {
                    [System.IO.Directory]::Delete($githubFolder)
                }
            }

            It 'Rejects clone repository settings redirected through a junction before applying changes' -Skip:(-not $script:isWindowsPlatform) {
                $githubFolder = Join-Path $testCloneRoot '.github'
                New-Item -ItemType Junction -Path $githubFolder -Target $externalFolder -Force | Out-Null

                { . $scriptPath -templateUrl $testSettings.templateUrl -downloadLatest $true -update Y -updateBranch 'update-al-go-system-files' -token $fakeToken -directCommit $true -actor 'test-actor' } |
                    Should -Throw -ExpectedMessage "*Unsafe path blocked: repository settings '$cloneSettingsFile' does not physically resolve to itself*"

                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -Be $externalSettingsHash
                Get-Content -LiteralPath $cloneFile | Should -Be 'old content'
                Get-Content -LiteralPath $cloneRemovalFile | Should -Be 'keep me'
                Should -Invoke CloneIntoNewFolder -Exactly 1
                Should -Invoke UpdateSettingsFile -Exactly 0
                Should -Invoke CommitFromNewFolder -Exactly 0
            }

            It 'Rejects clone repository settings redirected through a folder symlink before applying changes' -Skip:(-not $script:hasSymlinkCapability) {
                $githubFolder = Join-Path $testCloneRoot '.github'
                New-Item -ItemType SymbolicLink -Path $githubFolder -Target $externalFolder -Force | Out-Null

                { . $scriptPath -templateUrl $testSettings.templateUrl -downloadLatest $true -update Y -updateBranch 'update-al-go-system-files' -token $fakeToken -directCommit $true -actor 'test-actor' } |
                    Should -Throw -ExpectedMessage "*Unsafe path blocked: repository settings '$cloneSettingsFile' does not physically resolve to itself*"

                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -Be $externalSettingsHash
                Get-Content -LiteralPath $cloneFile | Should -Be 'old content'
                Get-Content -LiteralPath $cloneRemovalFile | Should -Be 'keep me'
                Should -Invoke CloneIntoNewFolder -Exactly 1
                Should -Invoke UpdateSettingsFile -Exactly 0
                Should -Invoke CommitFromNewFolder -Exactly 0
            }

            It 'Rejects clone repository settings redirected through a file symlink before applying changes' -Skip:(-not $script:hasSymlinkCapability) {
                New-Item -ItemType Directory -Path (Join-Path $testCloneRoot '.github') -Force | Out-Null
                New-Item -ItemType SymbolicLink -Path $cloneSettingsFile -Target $externalSettingsFile -Force | Out-Null

                { . $scriptPath -templateUrl $testSettings.templateUrl -downloadLatest $true -update Y -updateBranch 'update-al-go-system-files' -token $fakeToken -directCommit $true -actor 'test-actor' } |
                    Should -Throw -ExpectedMessage "*Unsafe path blocked: repository settings '$cloneSettingsFile' does not physically resolve to itself*"

                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -Be $externalSettingsHash
                Get-Content -LiteralPath $cloneFile | Should -Be 'old content'
                Get-Content -LiteralPath $cloneRemovalFile | Should -Be 'keep me'
                Should -Invoke CloneIntoNewFolder -Exactly 1
                Should -Invoke UpdateSettingsFile -Exactly 0
                Should -Invoke CommitFromNewFolder -Exactly 0
            }
        }

        It 'Rejects an external original source on Linux' -Skip:(-not $script:isLinuxPlatform) {
            $invalidSource = Join-Path $testTemplateFolder 'File.txt'
            $invalidOriginalSource = Join-Path $testTemplateFolder 'file.txt'
            Set-Content -LiteralPath $invalidSource -Value 'safe content'
            $external = Join-Path $TestDrive 'file.txt'
            Set-Content -LiteralPath $external -Value 'external content'
            New-Item -ItemType SymbolicLink -Path $invalidOriginalSource -Target $external | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $invalidSource; originalSourceFullPath = $invalidOriginalSource; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder 'File.txt') }
            )

            { . $scriptPath -templateUrl 'https://github.com/contoso/template@main' -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage 'Unsafe path blocked: original source file *does not physically resolve*'
        }

        It 'CheckForUpdates rejects source files that do not physically resolve to themselves using junctions' -Skip:(-not $script:isWindowsPlatform) {
            # A legitimate file directly in the template folder
            $legitTemplateFile = Join-Path $testTemplateFolder "legit.txt"
            Set-Content -LiteralPath $legitTemplateFile -Value "legit content"

            # Create a redirection folder and a junction pointing back to the template folder
            $redirectedTemplateFolder = Join-Path $testTemplateFolder "redirected"
            $redirectedTemplateFile = Join-Path $redirectedTemplateFolder "redirected.txt"
            New-Item -ItemType Junction -Path $redirectedTemplateFolder -Target $testTemplateFolder -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $legitTemplateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $redirectedTemplateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: source file '*redirected.txt' does not physically resolve*"
        }

        It 'CheckForUpdates rejects original source files that do not physically resolve to themselves using junctions' -Skip:(-not $script:isWindowsPlatform) {
            $legitTemplateFile = Join-Path $testTemplateFolder "legit.txt"
            Set-Content -LiteralPath $legitTemplateFile -Value "legit content"
            $redirectedTemplateFolder = Join-Path $testTemplateFolder "redirected"
            $redirectedTemplateFile = Join-Path $redirectedTemplateFolder "redirected.txt"
            New-Item -ItemType Junction -Path $redirectedTemplateFolder -Target $testTemplateFolder -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $legitTemplateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $legitTemplateFile; originalSourceFullPath = $redirectedTemplateFile; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: original source file '*redirected.txt' does not physically resolve*"
        }

        It 'CheckForUpdates rejects source files that do not physically resolve to themselves using symlinks' -Skip:(-not $script:hasSymlinkCapability) {
            # A legitimate file directly in the template folder
            $legitTemplateFile = Join-Path $testTemplateFolder "legit.txt"
            Set-Content -LiteralPath $legitTemplateFile -Value "legit content"

            # Create a redirection folder and a symbolic link pointing back to the template folder
            $redirectedTemplateFolder = Join-Path $testTemplateFolder "redirected"
            $redirectedTemplateFile = Join-Path $redirectedTemplateFolder "redirected.txt"
            New-Item -ItemType SymbolicLink -Path $redirectedTemplateFolder -Target $testTemplateFolder -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $legitTemplateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $redirectedTemplateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: source file '*redirected.txt' does not physically resolve*"
        }

        It 'CheckForUpdates rejects original source files that do not physically resolve to themselves using symlinks' -Skip:(-not $script:hasSymlinkCapability) {
            $legitTemplateFile = Join-Path $testTemplateFolder "legit.txt"
            Set-Content -LiteralPath $legitTemplateFile -Value "legit content"
            $redirectedTemplateFolder = Join-Path $testTemplateFolder "redirected"
            $redirectedTemplateFile = Join-Path $redirectedTemplateFolder "redirected.txt"
            New-Item -ItemType SymbolicLink -Path $redirectedTemplateFolder -Target $testTemplateFolder -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $legitTemplateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $legitTemplateFile; originalSourceFullPath = $redirectedTemplateFile; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: original source file '*redirected.txt' does not physically resolve*"
        }

        It 'CheckForUpdates rejects source files with case-distinct original sources that do not physically resolve to themselves using symlinks on Linux' -Skip:(-not $script:isLinuxPlatform) {
            $directTemplateFolder = Join-Path $testTemplateFolder "folder"
            $directTemplateFile = Join-Path $directTemplateFolder "file.txt"
            New-Item -ItemType Directory -Path $directTemplateFolder -Force | Out-Null
            Set-Content -LiteralPath $directTemplateFile -Value "direct content"

            $redirectedTemplateFolder = Join-Path $testTemplateFolder "FOLDER"
            $redirectedTemplateFile = Join-Path $redirectedTemplateFolder "file.txt"
            New-Item -ItemType SymbolicLink -Path $redirectedTemplateFolder -Target $testTemplateFolder -Force | Out-Null
            Set-Content -LiteralPath $redirectedTemplateFile -Value "redirected content"

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $directTemplateFile; originalSourceFullPath = $redirectedTemplateFile; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "file.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: original source file '*FOLDER*' does not physically resolve*"
        }

        It 'CheckForUpdates rejects workspace destination files that do not physically resolve to themselves when updating files using junctions' -Skip:(-not $script:isWindowsPlatform) {
            # A file in the template folder
            $templateFile = Join-Path $testTemplateFolder "template.txt"
            Set-Content -LiteralPath $templateFile -Value "template content"

            # A legitimate file directly in the clone folder
            $legitCloneFile = Join-Path $testCloneRoot "legit.txt"

            # Create a redirected folder and a symbolic link pointing back to the workspace folder
            $redirectedWorkspaceFolder = Join-Path $testWorkspaceFolder "redirectedInWorkspace"
            New-Item -ItemType Junction -Path $redirectedWorkspaceFolder -Target $testWorkspaceFolder -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirectedInWorkspace/redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update Y -updateBranch "update-al-go-system-files" -token $fakeToken -directCommit $true -actor "test-actor" } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: destination file '*redirectedInWorkspace*redirected.txt' does not physically resolve*"
            Should -Invoke CloneIntoNewFolder -Exactly 0
            Test-Path -Path $legitCloneFile -PathType Leaf | Should -Be $false
        }

        It 'CheckForUpdates rejects clone destination files that do not physically resolve to themselves when updating files using junctions' -Skip:(-not $script:isWindowsPlatform) {
            $templateFile = Join-Path $testTemplateFolder "template.txt"
            Set-Content -LiteralPath $templateFile -Value "template content"
            $legitCloneFile = Join-Path $testCloneRoot "legit.txt"
            $redirectedCloneFolder = Join-Path $testCloneRoot "redirectedInClone"
            New-Item -ItemType Junction -Path $redirectedCloneFolder -Target $testCloneRoot -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirectedInClone/redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update Y -updateBranch "update-al-go-system-files" -token $fakeToken -directCommit $true -actor "test-actor" } |
                Should -Throw -ExpectedMessage "*Unsafe path blocked: destination file '*redirectedInClone*redirected.txt' does not physically resolve*"

            Should -Invoke CommitFromNewFolder -Exactly 0
            Should -Invoke UpdateSettingsFile -Exactly 0
            Test-Path -Path $legitCloneFile -PathType Leaf | Should -Be $true
            Test-Path -Path (Join-Path $testCloneRoot "redirectedInClone/redirected.txt") -PathType Leaf | Should -Be $false
        }

        It 'CheckForUpdates rejects workspace destination files that do not physically resolve to themselves when updating files using symlinks' -Skip:(-not $script:hasSymlinkCapability) {
            # A file in the template folder
            $templateFile = Join-Path $testTemplateFolder "template.txt"
            Set-Content -LiteralPath $templateFile -Value "template content"

            # A legitimate file directly in the clone folder
            $legitCloneFile = Join-Path $testCloneRoot "legit.txt"

            # Create a redirected folder and a symbolic link pointing back to the workspace folder
            $redirectedWorkspaceFolder = Join-Path $testWorkspaceFolder "redirectedInWorkspace"
            New-Item -ItemType SymbolicLink -Path $redirectedWorkspaceFolder -Target $testWorkspaceFolder -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirectedInWorkspace/redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update Y -updateBranch "update-al-go-system-files" -token $fakeToken -directCommit $true -actor "test-actor" } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: destination file '*redirectedInWorkspace*redirected.txt' does not physically resolve*"
            Should -Invoke CloneIntoNewFolder -Exactly 0
            Test-Path -Path $legitCloneFile -PathType Leaf | Should -Be $false
        }

        It 'CheckForUpdates rejects clone destination files that do not physically resolve to themselves when updating files using symlinks' -Skip:(-not $script:hasSymlinkCapability) {
            $templateFile = Join-Path $testTemplateFolder "template.txt"
            Set-Content -LiteralPath $templateFile -Value "template content"
            $legitCloneFile = Join-Path $testCloneRoot "legit.txt"
            $redirectedCloneFolder = Join-Path $testCloneRoot "redirectedInClone"
            New-Item -ItemType SymbolicLink -Path $redirectedCloneFolder -Target $testCloneRoot -Force | Out-Null

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToInclude', Justification = 'False positive.')]
            $testFilesToInclude = @(
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "legit.txt") }
                @{ sourceFullPath = $templateFile; originalSourceFullPath = $null; type = ''; destinationFullPath = (Join-Path $testWorkspaceFolder "redirectedInClone/redirected.txt") }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update Y -updateBranch "update-al-go-system-files" -token $fakeToken -directCommit $true -actor "test-actor" } |
                Should -Throw -ExpectedMessage "*Unsafe path blocked: destination file '*redirectedInClone*redirected.txt' does not physically resolve*"

            Should -Invoke CommitFromNewFolder -Exactly 0
            Should -Invoke UpdateSettingsFile -Exactly 0
            Test-Path -Path $legitCloneFile -PathType Leaf | Should -Be $true
            Test-Path -Path (Join-Path $testCloneRoot "redirectedInClone/redirected.txt") -PathType Leaf | Should -Be $false
        }

        It 'CheckForUpdates rejects workspace destination files that do not physically resolve to themselves when removing files using junctions' -Skip:(-not $script:isWindowsPlatform) {
            $relativeLegitFile = "legit.txt"
            $relativeRedirectedFolder = "redirectedInWorkspace"
            $relativeRedirectedFile = Join-Path $relativeRedirectedFolder "redirected.txt"

            # Create folders, files and junctions in workspace folder
            New-Item -ItemType Junction -Path (Join-Path $testWorkspaceFolder $relativeRedirectedFolder) -Target $testWorkspaceFolder -Force | Out-Null
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeLegitFile) -Value "legit content" -Force
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeRedirectedFile) -Value "redirected content" -Force

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToExclude', Justification = 'False positive.')]
            $testFilesToExclude = @(
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeLegitFile) }
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeRedirectedFile) }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: destination file '*redirectedInWorkspace*redirected.txt' does not physically resolve*"
        }

        It 'CheckForUpdates rejects clone destination files that do not physically resolve to themselves when removing files using junctions' -Skip:(-not $script:isWindowsPlatform) {
            $relativeLegitFile = "legit.txt"
            $relativeRedirectedInCloneFolder = "redirectedInClone"
            $relativeRedirectedInCloneFile = Join-Path $relativeRedirectedInCloneFolder "redirected.txt"

            # Create folders and files in workspace folder
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeLegitFile) -Value "legit content" -Force
            New-Item -ItemType Directory -Path (Join-Path $testWorkspaceFolder $relativeRedirectedInCloneFolder) -Force | Out-Null
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeRedirectedInCloneFile) -Value "redirected in clone content" -Force

            # Create folders, files and junctions in clone folder
            Set-Content -Path (Join-Path $testCloneRoot $relativeLegitFile) -Value "legit content" -Force
            New-Item -ItemType Junction -Path (Join-Path $testCloneRoot $relativeRedirectedInCloneFolder) -Target $testCloneRoot -Force | Out-Null
            Set-Content -Path (Join-Path $testCloneRoot $relativeRedirectedInCloneFile) -Value "redirected in clone content" -Force

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToExclude', Justification = 'False positive.')]
            $testFilesToExclude = @(
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeLegitFile) }
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeRedirectedInCloneFile) }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update Y -updateBranch "update-al-go-system-files" -token $fakeToken -directCommit $true -actor "test-actor" } |
                Should -Throw -ExpectedMessage "*Unsafe path blocked: destination file '*redirectedInClone*redirected.txt' does not physically resolve*"

            Should -Invoke CommitFromNewFolder -Exactly 0
            Should -Invoke UpdateSettingsFile -Exactly 0

            # The legitimate file was actually removed from the (mocked) clone root; the redirected file was not
            Test-Path -Path (Join-Path $testCloneRoot $relativeLegitFile) -PathType Leaf | Should -Be $false
            Test-Path -Path (Join-Path $testCloneRoot $relativeRedirectedInCloneFile) -PathType Leaf | Should -Be $true
        }

        It 'CheckForUpdates rejects workspace destination files that do not physically resolve to themselves when removing files using symlinks' -Skip:(-not $script:hasSymlinkCapability) {
            $relativeLegitFile = "legit.txt"
            $relativeRedirectedFolder = "redirectedInWorkspace"
            $relativeRedirectedFile = Join-Path $relativeRedirectedFolder "redirected.txt"

            # Create folders, files and symbolic links in workspace folder
            New-Item -ItemType SymbolicLink -Path (Join-Path $testWorkspaceFolder $relativeRedirectedFolder) -Target $testWorkspaceFolder -Force | Out-Null
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeLegitFile) -Value "legit content" -Force
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeRedirectedFile) -Value "redirected content" -Force

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToExclude', Justification = 'False positive.')]
            $testFilesToExclude = @(
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeLegitFile) }
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeRedirectedFile) }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage "Unsafe path blocked: destination file '*redirectedInWorkspace*redirected.txt' does not physically resolve*"
        }

        It 'CheckForUpdates rejects clone destination files that do not physically resolve to themselves when removing files using symlinks' -Skip:(-not $script:hasSymlinkCapability) {
            $relativeLegitFile = "legit.txt"
            $relativeRedirectedInCloneFolder = "redirectedInClone"
            $relativeRedirectedInCloneFile = Join-Path $relativeRedirectedInCloneFolder "redirected.txt"

            # Create folders and files in workspace folder
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeLegitFile) -Value "legit content" -Force
            New-Item -ItemType Directory -Path (Join-Path $testWorkspaceFolder $relativeRedirectedInCloneFolder) -Force | Out-Null
            Set-Content -Path (Join-Path $testWorkspaceFolder $relativeRedirectedInCloneFile) -Value "redirected in clone content" -Force

            # Create folders, files and symbolic links in clone folder
            Set-Content -Path (Join-Path $testCloneRoot $relativeLegitFile) -Value "legit content" -Force
            New-Item -ItemType SymbolicLink -Path (Join-Path $testCloneRoot $relativeRedirectedInCloneFolder) -Target $testCloneRoot -Force | Out-Null
            Set-Content -Path (Join-Path $testCloneRoot $relativeRedirectedInCloneFile) -Value "redirected in clone content" -Force

            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'testFilesToExclude', Justification = 'False positive.')]
            $testFilesToExclude = @(
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeLegitFile) }
                @{ destinationFullPath = (Join-Path $testWorkspaceFolder $relativeRedirectedInCloneFile) }
            )

            { . $scriptPath -templateUrl "https://github.com/contoso/template@main" -downloadLatest $true -update Y -updateBranch "update-al-go-system-files" -token $fakeToken -directCommit $true -actor "test-actor" } |
                Should -Throw -ExpectedMessage "*Unsafe path blocked: destination file '*redirectedInClone*redirected.txt' does not physically resolve*"

            Should -Invoke CommitFromNewFolder -Exactly 0
            Should -Invoke UpdateSettingsFile -Exactly 0

            # The legitimate file was actually removed from the (mocked) clone root; the redirected file was not
            Test-Path -Path (Join-Path $testCloneRoot $relativeLegitFile) -PathType Leaf | Should -Be $false
            Test-Path -Path (Join-Path $testCloneRoot $relativeRedirectedInCloneFile) -PathType Leaf | Should -Be $true
        }

    }

    Context 'Custom template snapshots' {
        BeforeEach {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'repositorySettings', Justification = 'False positive.')]
            $repositorySettings = @{
                templateUrl = 'https://github.com/contoso/template@main'
                templateSha = $testSettings.templateSha
                type = $testSettings.type
                projects = $testSettings.projects
            }
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'templateSettings', Justification = 'False positive.')]
            $templateSettings = $testSettings.Clone()
            Mock IsDirectALGo { return $false }
            $snapshotBackupFolder = Join-Path $rootFolder 'snapshotBackup'
            Mock NewTemporaryFolder {
                New-Item -ItemType Directory -Path $snapshotBackupFolder | Out-Null
                return $snapshotBackupFolder
            }
        }

        It 'Restores <initialState> custom template snapshots after update (fails: <failure>)' -TestCases @(
            @{ initialState = 'changed'; failure = $false }
            @{ initialState = 'unchanged'; failure = $false }
            @{ initialState = 'missing'; failure = $false }
            @{ initialState = 'changed'; failure = $true }
            @{ initialState = 'unchanged'; failure = $true }
            @{ initialState = 'missing'; failure = $true }
        ) {
            Param($initialState, $failure)

            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.AL-Go') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testWorkspaceFolder '.github') -Force | Out-Null

            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($repositorySettings | ConvertTo-Json -Compress) -Encoding UTF8
            $repositoryContent = @{ templateUrl = $testSettings.templateUrl; useProjectDependencies = $true } | ConvertTo-Json -Compress
            $projectContent = '{"buildModes":["Current"]}'
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $RepoSettingsFile) -Value $repositoryContent -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $ALGoSettingsFile) -Value $projectContent -Encoding UTF8

            $snapshots = @(
                @{
                    sourceFullPath = Join-Path $testTemplateFolder $RepoSettingsFile
                    destinationFullPath = Join-Path $testWorkspaceFolder $CustomTemplateRepoSettingsFile
                }
                @{
                    sourceFullPath = Join-Path $testTemplateFolder $ALGoSettingsFile
                    destinationFullPath = Join-Path $testWorkspaceFolder $CustomTemplateProjectSettingsFile
                }
            )
            foreach ($snapshot in $snapshots) {
                $snapshot.updatedContent = Get-ContentLF -Path $snapshot.sourceFullPath
                $snapshot.initialContent = '{"previous":true}'
                if ($initialState -eq 'unchanged') {
                    $snapshot.initialContent = $snapshot.updatedContent
                }
                if ($initialState -ne 'missing') {
                    # Preserve BOM and CRLF to detect byte-changing restoration; Set-ContentLF would normalize them.
                    $snapshotContent = $snapshot.initialContent.Replace("`n", "`r`n") + "`r`n"
                    $snapshotEncoding = if ($PSVersionTable.PSVersion.Major -lt 6) { 'UTF8' } else { 'utf8BOM' }
                    Set-Content -LiteralPath $snapshot.destinationFullPath -Value $snapshotContent -Encoding $snapshotEncoding -NoNewline
                    $snapshot.initialHash = (Get-FileHash -LiteralPath $snapshot.destinationFullPath).Hash
                }
            }

            Mock GetFilesToUpdate {
                foreach ($snapshot in $snapshots) {
                    Get-ContentLF -Path $snapshot.destinationFullPath | Should -BeExactly $snapshot.updatedContent
                }
                if ($failure) {
                    throw 'Mock Failure'
                }
                Write-Output @() -NoEnumerate
                Write-Output @() -NoEnumerate
            }

            if ($failure) {
                { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage 'Mock Failure'
            }
            else {
                . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N
            }
            Should -Invoke GetFilesToUpdate -Exactly 1
            foreach ($snapshot in $snapshots) {
                if ($initialState -eq 'missing') {
                    Test-Path -LiteralPath $snapshot.destinationFullPath | Should -BeFalse
                }
                else {
                    Get-ContentLF -Path $snapshot.destinationFullPath | Should -BeExactly $snapshot.initialContent
                    (Get-FileHash -LiteralPath $snapshot.destinationFullPath).Hash | Should -BeExactly $snapshot.initialHash
                }
            }
            Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
        }

        It 'Restores original custom template snapshots when snapshot handling fails' {
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.AL-Go') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($repositorySettings | ConvertTo-Json -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $RepoSettingsFile) -Value ($templateSettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $ALGoSettingsFile) -Value '{}' -Encoding UTF8
            $originalSnapshotHashes = @{}
            foreach ($snapshotPath in @($CustomTemplateRepoSettingsFile, $CustomTemplateProjectSettingsFile)) {
                $snapshotFile = Join-Path $testWorkspaceFolder $snapshotPath
                Set-Content -LiteralPath $snapshotFile -Value '{"previous":true}' -Encoding UTF8 -NoNewline
                $originalSnapshotHashes[$snapshotFile] = (Get-FileHash -LiteralPath $snapshotFile).Hash
            }

            $customTemplateProjectSettingsSnapshotFile = Join-Path $testWorkspaceFolder $CustomTemplateProjectSettingsFile
            $originalCopyItem = Get-Command Copy-Item -CommandType Cmdlet
            Mock Copy-Item { & $originalCopyItem -LiteralPath $LiteralPath -Destination $Destination -Force }
            Mock Copy-Item { throw 'Snapshot backup failed' } -ParameterFilter {
                $LiteralPath -eq $customTemplateProjectSettingsSnapshotFile -and $Destination.StartsWith($snapshotBackupFolder)
            }

            { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                Should -Throw -ExpectedMessage 'Snapshot backup failed'

            Should -Invoke Copy-Item -Exactly 1 -ParameterFilter {
                $LiteralPath -eq $customTemplateProjectSettingsSnapshotFile -and $Destination.StartsWith($snapshotBackupFolder)
            }
            foreach ($snapshotFile in $originalSnapshotHashes.Keys) {
                (Get-FileHash -LiteralPath $snapshotFile).Hash | Should -BeExactly $originalSnapshotHashes[$snapshotFile]
            }
            Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
        }

        It 'Calculates updates for refreshed custom template snapshots' {
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.AL-Go') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testWorkspaceFolder '.github') -Force | Out-Null

            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($repositorySettings | ConvertTo-Json -Compress) -Encoding UTF8
            $snapshots = @(
                @{
                    sourcePath = $RepoSettingsFile
                    destinationPath = $CustomTemplateRepoSettingsFile
                    initialContent = '{"runs-on":"windows-2022"}'
                    updatedContent = $templateSettings | ConvertTo-Json -Depth 10 -Compress
                }
                @{
                    sourcePath = $ALGoSettingsFile
                    destinationPath = $CustomTemplateProjectSettingsFile
                    initialContent = '{"buildModes":["NextMajor"]}'
                    updatedContent = '{"buildModes":["Current"]}'
                }
            )
            foreach ($snapshot in $snapshots) {
                Set-Content -LiteralPath (Join-Path $testTemplateFolder $snapshot.sourcePath) -Value $snapshot.updatedContent -Encoding UTF8 -NoNewline
                Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $snapshot.destinationPath) -Value $snapshot.initialContent -Encoding UTF8 -NoNewline
            }

            . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N

            foreach ($snapshot in $snapshots) {
                $snapshotUpdates = @($updateFiles | Where-Object { $_.DstFile.Replace('\', '/') -eq $snapshot.destinationPath.Replace('\', '/') })
                $snapshotUpdates.Count | Should -Be 1 -Because 'temporarily refreshed snapshots should still result in an update'
                $snapshotUpdates[0].content | Should -BeExactly $snapshot.updatedContent
            }
        }

        It 'Calculates removals for excluded custom template snapshots based on their original existence' {
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.AL-Go') -Force | Out-Null

            $templateSettings.customALGoFiles = @{
                filesToExclude = @(
                    @{ sourceFolder = '.github'; filter = $RepoSettingsFileName }
                    @{ sourceFolder = '.AL-Go'; filter = $ALGoSettingsFileName }
                )
            }
            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($repositorySettings | ConvertTo-Json -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $RepoSettingsFile) -Value ($templateSettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $ALGoSettingsFile) -Value '{"buildModes":["Current"]}' -Encoding UTF8

            $repositorySnapshotFile = Join-Path $testWorkspaceFolder $CustomTemplateRepoSettingsFile
            $projectSnapshotFile = Join-Path $testWorkspaceFolder $CustomTemplateProjectSettingsFile
            Set-Content -LiteralPath $repositorySnapshotFile -Value '{"previous":true}' -Encoding UTF8 -NoNewline

            . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N

            $removedFileNames = @($removeFiles | ForEach-Object { Split-Path -Path $_ -Leaf })
            $removedFileNames | Should -Contain $CustomTemplateRepoSettingsFileName
            $removedFileNames | Should -Not -Contain $CustomTemplateProjectSettingsFileName
            Get-ContentLF -Path $repositorySnapshotFile | Should -BeExactly '{"previous":true}'
            Test-Path -LiteralPath $projectSnapshotFile -PathType Leaf | Should -BeFalse
        }

        It 'Calculates build depth <expectedDepth> from refreshed custom template project settings snapshot with useProjectDependencies <useProjectDependencies>' -TestCases @(
            @{ useProjectDependencies = $true; expectedDepth = 2 }
            @{ useProjectDependencies = $false; expectedDepth = 1 }
        ) {
            Param($useProjectDependencies, $expectedDepth)

            Mock GetProjectsFromRepository { return @('Base', 'Dependent') }
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.AL-Go') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testWorkspaceFolder '.github') -Force | Out-Null

            $repositorySettings.projects = @('Base', 'Dependent')
            $projectSettings = @{
                useProjectDependencies = $useProjectDependencies
                appFolders = @('app')
                testFolders = @()
                bcptTestFolders = @()
            }
            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($repositorySettings | ConvertTo-Json -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $RepoSettingsFile) -Value ($templateSettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $ALGoSettingsFile) -Value ($projectSettings | ConvertTo-Json -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $CustomTemplateProjectSettingsFile) -Value (@{ useProjectDependencies = -not $useProjectDependencies } | ConvertTo-Json -Compress) -Encoding UTF8

            $baseApp = @{ id = '11111111-1111-1111-1111-111111111111'; name = 'Base'; publisher = 'Contoso'; version = '1.0.0.0' }
            foreach ($projectName in @('Base', 'Dependent')) {
                $projectFolder = Join-Path $testWorkspaceFolder $projectName
                New-Item -ItemType Directory -Path (Join-Path $projectFolder '.AL-Go') -Force | Out-Null
                New-Item -ItemType Directory -Path (Join-Path $projectFolder 'app') -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $projectFolder $ALGoSettingsFile) -Value '{}' -Encoding UTF8
                $app = $baseApp.Clone()
                if ($projectName -eq 'Dependent') {
                    $app.id = '22222222-2222-2222-2222-222222222222'
                    $app.name = 'Dependent'
                    $app.dependencies = @($baseApp)
                }
                Set-Content -LiteralPath (Join-Path $projectFolder 'app/app.json') -Value ($app | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
            }

            . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N

            $depth | Should -Be $expectedDepth
            $buildOrder.Count | Should -Be $expectedDepth
        }

        It 'Calculates workflow updates from refreshed custom template repository settings snapshot' {
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github/workflows') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testWorkspaceFolder '.github') -Force | Out-Null

            $templateSettings.'runs-on' = 'ubuntu-latest'
            $templateSettings.shell = 'pwsh'
            $initialRepoSnapshot = '{"runs-on":"windows-2022","shell":"powershell"}'
            $settingsFiles = @(
                @{ path = Join-Path $testWorkspaceFolder $CustomTemplateRepoSettingsFile; content = $initialRepoSnapshot }
                @{ path = Join-Path $testWorkspaceFolder $RepoSettingsFile; content = ($repositorySettings | ConvertTo-Json -Depth 10 -Compress) }
                @{ path = Join-Path $testTemplateFolder $RepoSettingsFile; content = ($templateSettings | ConvertTo-Json -Depth 10 -Compress) }
            )
            foreach ($settingsFile in $settingsFiles) {
                Set-Content -LiteralPath $settingsFile.path -Value $settingsFile.content -Encoding UTF8 -NoNewline
            }
            Set-Content -LiteralPath (Join-Path $testTemplateFolder '.github/workflows/Build.yaml') -Encoding UTF8 -Value @(
                'name: Snapshot Build'
                'on: workflow_dispatch'
                'jobs:'
                '  Build:'
                '    runs-on: [ windows-latest ]'
                '    steps:'
                '      - name: Build'
                '        shell: powershell'
                '        run: Write-Host build'
            )

            . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N

            $workflowUpdates = @($updateFiles | Where-Object { $_.DstFile.Replace('\', '/') -eq '.github/workflows/Build.yaml' })
            $workflowUpdates.Count | Should -Be 1
            $workflow = [Yaml]::new($workflowUpdates[0].content.Split("`n"))
            ($workflow.Get('jobs:/Build:/runs-on:').content -join '') | Should -Be 'runs-on: [ ubuntu-latest ]'
            ($workflow.Get('jobs:/Build:/steps:/- name: Build/shell:').content -join '') | Should -Be 'shell: pwsh'
            Get-ContentLF -Path (Join-Path $testWorkspaceFolder $CustomTemplateRepoSettingsFile) | Should -BeExactly $initialRepoSnapshot
        }

        It 'Selects file updates using refreshed custom template repository settings snapshot' {
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder 'custom-files') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $testWorkspaceFolder '.github') -Force | Out-Null

            $templateSettings.customALGoFiles = @{
                filesToInclude = @(
                    @{ sourceFolder = 'custom-files'; filter = '*.txt'; destinationFolder = 'selected-files' }
                )
            }
            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($repositorySettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $CustomTemplateRepoSettingsFile) -Value ($testSettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder $RepoSettingsFile) -Value ($templateSettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $testTemplateFolder 'custom-files/Example.txt') -Encoding UTF8 -Value 'Custom file content' -NoNewline

            . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N

            $customFileUpdates = @($updateFiles | Where-Object { $_.DstFile.Replace('\', '/') -eq 'selected-files/Example.txt' })
            $customFileUpdates.Count | Should -Be 1 -Because 'the refreshed customALGoFiles rule must select the file outside the default inclusion rules'
            $customFileUpdates[0].content | Should -BeExactly 'Custom file content'
        }

        Context 'Physical path safety' {
            BeforeEach {
                New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.github') -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $testWorkspaceFolder $RepoSettingsFile) -Value ($repositorySettings | ConvertTo-Json -Compress) -Encoding UTF8
                Set-Content -LiteralPath (Join-Path $testTemplateFolder $RepoSettingsFile) -Value ($templateSettings | ConvertTo-Json -Depth 10 -Compress) -Encoding UTF8
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'externalFolder', Justification = 'False positive.')]
                $externalFolder = Join-Path $TestDrive ([Guid]::NewGuid().ToString())
                Mock GetFilesToUpdate {}
            }

            It 'Rejects custom template snapshot source redirected through a junction' -Skip:(-not $script:isWindowsPlatform) {
                New-Item -ItemType Directory -Path $externalFolder | Out-Null
                $externalSettingsFile = Join-Path $externalFolder 'settings.json'
                Set-Content -LiteralPath $externalSettingsFile -Value '{"external":"untouched"}' -Encoding UTF8
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                $snapshotLinkPath = Join-Path $testTemplateFolder '.AL-Go'
                New-Item -ItemType Junction -Path $snapshotLinkPath -Target $externalFolder | Out-Null

                { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: custom template project settings snapshot source file '*does not physically resolve to itself*"

                @(Get-ChildItem -LiteralPath $externalFolder -File).Count | Should -Be 1
                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -BeExactly $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
                Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
            }

            It 'Rejects custom template snapshot source redirected through a folder symlink' -Skip:(-not $script:hasSymlinkCapability) {
                New-Item -ItemType Directory -Path $externalFolder | Out-Null
                $externalSettingsFile = Join-Path $externalFolder 'settings.json'
                Set-Content -LiteralPath $externalSettingsFile -Value '{"external":"untouched"}' -Encoding UTF8
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                $snapshotLinkPath = Join-Path $testTemplateFolder '.AL-Go'
                New-Item -ItemType SymbolicLink -Path $snapshotLinkPath -Target $externalFolder | Out-Null

                { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: custom template project settings snapshot source file '*does not physically resolve to itself*"

                @(Get-ChildItem -LiteralPath $externalFolder -File).Count | Should -Be 1
                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -BeExactly $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
                Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
            }

            It 'Rejects custom template snapshot source redirected through a file symlink' -Skip:(-not $script:hasSymlinkCapability) {
                New-Item -ItemType Directory -Path $externalFolder | Out-Null
                $externalSettingsFile = Join-Path $externalFolder 'settings.json'
                Set-Content -LiteralPath $externalSettingsFile -Value '{"external":"untouched"}' -Encoding UTF8
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                New-Item -ItemType Directory -Path (Join-Path $testTemplateFolder '.AL-Go') | Out-Null
                $snapshotLinkPath = Join-Path $testTemplateFolder $ALGoSettingsFile
                New-Item -ItemType SymbolicLink -Path $snapshotLinkPath -Target $externalSettingsFile | Out-Null

                { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: custom template project settings snapshot source file '*does not physically resolve to itself*"

                @(Get-ChildItem -LiteralPath $externalFolder -File).Count | Should -Be 1
                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -BeExactly $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
                Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
            }

            It 'Rejects custom template snapshot destination redirected through a junction' -Skip:(-not $script:isWindowsPlatform) {
                $snapshotLinkPath = Join-Path $testWorkspaceFolder '.github'
                Move-Item -LiteralPath $snapshotLinkPath -Destination $externalFolder -Force
                $externalSettingsFile = Join-Path $externalFolder $RepoSettingsFileName
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                New-Item -ItemType Junction -Path $snapshotLinkPath -Target $externalFolder | Out-Null

                # Both snapshots share .github, so the repository snapshot destination is checked first.
                { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: custom template repository settings snapshot destination file '*does not physically resolve to itself*"

                @(Get-ChildItem -LiteralPath $externalFolder -File).Count | Should -Be 1
                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -BeExactly $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
                Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
            }

            It 'Rejects custom template snapshot destination redirected through a folder symlink' -Skip:(-not $script:hasSymlinkCapability) {
                $snapshotLinkPath = Join-Path $testWorkspaceFolder '.github'
                Move-Item -LiteralPath $snapshotLinkPath -Destination $externalFolder -Force
                $externalSettingsFile = Join-Path $externalFolder $RepoSettingsFileName
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                New-Item -ItemType SymbolicLink -Path $snapshotLinkPath -Target $externalFolder | Out-Null

                # Both snapshots share .github, so the repository snapshot destination is checked first.
                { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: custom template repository settings snapshot destination file '*does not physically resolve to itself*"

                @(Get-ChildItem -LiteralPath $externalFolder -File).Count | Should -Be 1
                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -BeExactly $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
                Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
            }

            It 'Rejects custom template snapshot destination redirected through a file symlink' -Skip:(-not $script:hasSymlinkCapability) {
                New-Item -ItemType Directory -Path $externalFolder | Out-Null
                $externalSettingsFile = Join-Path $externalFolder 'settings.json'
                Set-Content -LiteralPath $externalSettingsFile -Value '{"external":"untouched"}' -Encoding UTF8
                $externalSettingsHash = (Get-FileHash -LiteralPath $externalSettingsFile).Hash
                $snapshotLinkPath = Join-Path $testWorkspaceFolder $CustomTemplateProjectSettingsFile
                New-Item -ItemType SymbolicLink -Path $snapshotLinkPath -Target $externalSettingsFile | Out-Null

                { . $scriptPath -templateUrl $repositorySettings.templateUrl -downloadLatest $true -update N } |
                    Should -Throw -ExpectedMessage "Unsafe path blocked: custom template project settings snapshot destination file '*does not physically resolve to itself*"

                @(Get-ChildItem -LiteralPath $externalFolder -File).Count | Should -Be 1
                (Get-FileHash -LiteralPath $externalSettingsFile).Hash | Should -BeExactly $externalSettingsHash
                Should -Invoke GetFilesToUpdate -Exactly 0
                Should -Invoke CloneIntoNewFolder -Exactly 0
                Test-Path -LiteralPath $snapshotBackupFolder | Should -BeFalse
            }
        }
    }
}

Describe "UpdateSettingsFile" {
    BeforeAll {
        $scriptRoot = Join-Path (Join-Path $PSScriptRoot '..') 'Actions'
        . (Join-Path $scriptRoot 'AL-Go-Helper.ps1')
        $scriptRoot = Join-Path $scriptRoot 'CheckForUpdates'
        . (Join-Path $scriptRoot 'CheckForUpdates.HelperFunctions.ps1')
    }

    It 'Updates literal bracketed settings paths with modified result <expectedModified>' -TestCases @(
        @{ templateSha = 'new-sha'; expectedModified = $true }
        @{ templateSha = 'old-sha'; expectedModified = $false }
    ) {
        Param($templateSha, $expectedModified)

        $settingsFile = Join-Path $TestDrive 'clone[1]/AL-Go-Settings.json'
        $decoyFile = Join-Path $TestDrive 'clone1/AL-Go-Settings.json'
        New-Item -ItemType Directory -Path (Split-Path $settingsFile), (Split-Path $decoyFile) -Force | Out-Null
        $settings = @{
            templateUrl = 'https://github.com/contoso/AL-Go@main'
            templateSha = 'old-sha'
            doNotPerformUpgrade = $true
            customALGoFiles = @{ filesToInclude = @(@{ sourceFolder = 'custom' }) }
        }
        $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $settingsFile -Encoding UTF8
        $decoySettings = $settings.Clone()
        $decoySettings.templateSha = 'new-sha'
        $decoySettings.doNotPerformUpgrade = $false
        $decoySettings.customALGoFiles = @{ filesToInclude = @(@{ sourceFolder = 'decoy' }) }
        $decoySettings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $decoyFile -Encoding UTF8
        $initialHash = (Get-FileHash -LiteralPath $settingsFile).Hash
        $decoyHash = (Get-FileHash -LiteralPath $decoyFile).Hash
        $updateSettings = @{ templateUrl = $settings.templateUrl; templateSha = $templateSha }

        UpdateSettingsFile -settingsFile $settingsFile -updateSettings $updateSettings | Should -Be $expectedModified

        $updatedSettings = Get-Content -LiteralPath $settingsFile -Encoding UTF8 | ConvertFrom-Json | ConvertTo-HashTable -recurse
        $updatedSettings.templateUrl | Should -BeExactly $settings.templateUrl
        $updatedSettings.templateSha | Should -BeExactly $templateSha
        $updatedSettings.doNotPerformUpgrade | Should -BeTrue
        $updatedSettings.customALGoFiles.filesToInclude[0].sourceFolder | Should -BeExactly 'custom'
        (Get-FileHash -LiteralPath $decoyFile).Hash | Should -Be $decoyHash
        if (-not $expectedModified) {
            (Get-FileHash -LiteralPath $settingsFile).Hash | Should -Be $initialHash
        }

        Remove-Item -LiteralPath $decoyFile
        $updatedHash = (Get-FileHash -LiteralPath $settingsFile).Hash
        UpdateSettingsFile -settingsFile $settingsFile -updateSettings $updateSettings | Should -BeFalse
        (Get-FileHash -LiteralPath $settingsFile).Hash | Should -Be $updatedHash
    }
}

Describe "Test-HasSystemFileChanges" {
    BeforeAll {
        $scriptRoot = Join-Path (Join-Path $PSScriptRoot '..') 'Actions'
        . (Join-Path $scriptRoot 'AL-Go-Helper.ps1')
        $scriptRoot = Join-Path $scriptRoot 'CheckForUpdates'
        . (Join-Path $scriptRoot 'CheckForUpdates.HelperFunctions.ps1')
    }

    BeforeEach {
        $settingsFile = Join-Path $TestDrive 'AL-Go-Settings.json'
        $templateUrl = 'https://github.com/contoso/AL-Go@main'
        $settings = @{
            templateUrl = $templateUrl
            templateSha = 'old-sha'
        }
        $settings | ConvertTo-Json | Set-Content $settingsFile -Encoding UTF8
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'parameters', Justification = 'Splatted into Test-HasSystemFileChanges in the It blocks.')]
        $parameters = @{
            settingsFile = $settingsFile
            templateUrl = $templateUrl
            updateFiles = @()
            removeFiles = @()
        }
    }

    It 'Identifies a SHA-only update without modifying the settings file' {
        $originalContent = [System.IO.File]::ReadAllBytes($settingsFile)
        Test-HasSystemFileChanges @parameters | Should -BeFalse

        [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($settingsFile)) | Should -Be ([System.Convert]::ToBase64String($originalContent))
    }

    It 'Reads literal bracketed settings paths with template URL change <urlChanged>' -TestCases @(
        @{ urlChanged = $false }
        @{ urlChanged = $true }
    ) {
        Param($urlChanged)

        $settingsFile = Join-Path $TestDrive 'clone[1]/AL-Go-Settings.json'
        $decoyFile = Join-Path $TestDrive 'clone1/AL-Go-Settings.json'
        New-Item -ItemType Directory -Path (Split-Path $settingsFile), (Split-Path $decoyFile) -Force | Out-Null
        $decoySettings = $settings.Clone()
        if ($urlChanged) {
            $settings.templateUrl = 'https://github.com/other/AL-Go@main'
        }
        else {
            $decoySettings.templateUrl = 'https://github.com/other/AL-Go@main'
        }
        $settings | ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding UTF8
        $decoySettings | ConvertTo-Json | Set-Content -LiteralPath $decoyFile -Encoding UTF8
        $initialHash = (Get-FileHash -LiteralPath $settingsFile).Hash
        $decoyHash = (Get-FileHash -LiteralPath $decoyFile).Hash
        $parameters.settingsFile = $settingsFile

        Test-HasSystemFileChanges @parameters | Should -Be $urlChanged

        (Get-FileHash -LiteralPath $settingsFile).Hash | Should -Be $initialHash
        (Get-FileHash -LiteralPath $decoyFile).Hash | Should -Be $decoyHash
        Remove-Item -LiteralPath $decoyFile
        Test-HasSystemFileChanges @parameters | Should -Be $urlChanged
        (Get-FileHash -LiteralPath $settingsFile).Hash | Should -Be $initialHash
    }

    It 'Does not skip updates when <change> are pending' -TestCases @(
        @{ change = 'file updates'; updateFiles = @(@{ DstFile = 'script.ps1'; content = 'new content' }); removeFiles = @() }
        @{ change = 'file removals'; updateFiles = @(); removeFiles = @('obsolete.ps1') }
        @{ change = 'settings updates'; updateFiles = @(@{ DstFile = '.github/AL-Go-Settings.json'; content = '{"doNotPerformUpgrade":true}' }); removeFiles = @() }
    ) {
        Param($change, $updateFiles, $removeFiles)

        $parameters.updateFiles = $updateFiles
        $parameters.removeFiles = $removeFiles
        Test-HasSystemFileChanges @parameters | Should -BeTrue -Because "$change must still be applied"
    }

    It 'Does not skip a template URL or branch change' -TestCases @(
        @{ newTemplateUrl = 'https://github.com/other/AL-Go@main' }
        @{ newTemplateUrl = 'https://github.com/contoso/AL-Go@preview' }
    ) {
        Param($newTemplateUrl)

        $parameters.templateUrl = $newTemplateUrl
        Test-HasSystemFileChanges @parameters | Should -BeTrue
    }

    It 'Does not skip initialization when <missingMetadata> is missing' -TestCases @(
        @{ missingMetadata = 'templateUrl' }
        @{ missingMetadata = 'templateSha' }
    ) {
        Param($missingMetadata)

        $settings.Remove($missingMetadata)
        $settings | ConvertTo-Json | Set-Content $settingsFile -Encoding UTF8

        Test-HasSystemFileChanges @parameters | Should -BeTrue
    }

    It 'Does not skip initialization when the repository settings file is missing' {
        Remove-Item $settingsFile

        Test-HasSystemFileChanges @parameters | Should -BeTrue
    }

    It 'Does not skip initialization when the recorded SHA is empty' {
        $settings.templateSha = ''
        $settings | ConvertTo-Json | Set-Content $settingsFile -Encoding UTF8

        Test-HasSystemFileChanges @parameters | Should -BeTrue
    }

    It 'Reports invalid settings instead of treating them as a no-op' {
        Set-Content $settingsFile -Value '{invalid json' -Encoding UTF8

        { Test-HasSystemFileChanges @parameters } | Should -Throw
    }
}

Describe "YamlClass Tests" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'scriptRoot', Justification = 'False positive.')]
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve

        Mock Trace-Information {}
    }

    It 'Loads only the literal YAML name containing brackets' {
        . (Join-Path $scriptRoot 'yamlclass.ps1')
        $literalFile = Join-Path $TestDrive 'Workflow[1].yaml'
        Set-Content -LiteralPath $literalFile -Value 'name: Correct'
        Set-Content -LiteralPath (Join-Path $TestDrive 'Workflow1.yaml') -Value 'name: Wrong'

        [Yaml]::Load($literalFile).content | Should -Be 'name: Correct'
    }

    It 'Test YamlClass' {
        . (Join-Path $scriptRoot "yamlclass.ps1")
        $yaml = [Yaml]::load((Join-Path $PSScriptRoot 'YamlSnippet.txt'))

        # Yaml file should have 77 entries
        $yaml.content.Count | Should -be 74

        $start = 0; $count = 0
        # Locate lines for permissions section (including permissions: line)
        $yaml.Find('permissions:', [ref] $start, [ref] $count) | Should -be $true
        $start | Should -be 17
        $count | Should -be 5

        # Locate lines for permissions section (excluding permissions: line)
        $yaml.Find('permissions:/', [ref] $start, [ref] $count) | Should -be $true
        $start | Should -be 18
        $count | Should -be 4

        # Get Yaml class for permissions section (excluding permissions: line)
        $yaml.Get('permissions:/').content | ForEach-Object { $_ | Should -not -belike ' *' }

        # Locate section called permissionos (should return false)
        $yaml.Find('permissionos:', [ref] $start, [ref] $count)  | Should -Not -be $true

        # Check checkout step
        ($yaml.Get('jobs:/Initialization:/steps:/- name: Checkout').content -join '') | Should -be "- name: Checkout  uses: actions/checkout@v4  with:    lfs: true"

        # Get Shell line in read Settings step
        ($yaml.Get('jobs:/Initialization:/steps:/- name: Read settings/with:/shell:').content -join '')  | Should -be "shell: powershell"

        # Get Jobs section (without the jobs: line)
        $jobsYaml = $yaml.Get('jobs:/')

        # Locate CheckForUpdates
        $jobsYaml.Find('CheckForUpdates:', [ref] $start, [ref] $count) | Should -be $true
        $start | Should -be 24
        $count | Should -be 19

        # Replace all occurances of 'shell: powershell' with 'shell: pwsh'
        $yaml.ReplaceAll('shell: powershell', 'shell: pwsh')
        $yaml.content[46].Trim() | Should -be 'shell: pwsh'

        # Replace Permissions
        $yaml.Replace('Permissions:/', @('contents: write', 'actions: read'))
        $yaml.content[44].Trim() | Should -be 'shell: pwsh'
        $yaml.content.Count | Should -be 72

        # Get Jobs section (without the jobs: line)
        $jobsYaml = $yaml.Get('jobs:/')
        ($jobsYaml.Get('Initialization:/steps:/- name: Read settings/with:/shell:').content -join '') | Should -be "shell: pwsh"
    }

    It 'Test YamlClass Remove' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlSnippet = @(
            "permissions:",
            "  contents: read",
            "  actions: read",
            "  pull-requests: write",
            "  checks: write"
        )

        $permissionsYaml = [Yaml]::new($yamlSnippet)

        $permissionsContent = $permissionsYaml.Get('permissions:/')
        $permissionsContent.content.Count | Should -be 4
        $permissionsContent.Remove(1, 0) # Remove nothing
        $permissionsContent.content.Count | Should -be 4
        $permissionsContent.content[0].Trim() | Should -be 'contents: read'
        $permissionsContent.content[1].Trim() | Should -be 'actions: read'
        $permissionsContent.content[2].Trim() | Should -be 'pull-requests: write'
        $permissionsContent.content[3].Trim() | Should -be 'checks: write'

        $permissionsContent = $permissionsYaml.Get('permissions:/')
        $permissionsContent.content.Count | Should -be 4
        $permissionsContent.Remove(0, 3) # Remove first 3 lines
        $permissionsContent.content.Count | Should -be 1
        $permissionsContent.content[0].Trim() | Should -be 'checks: write'

        $permissionsContent = $permissionsYaml.Get('permissions:/')
        $permissionsContent.content.Count | Should -be 4
        $permissionsContent.Remove(2, 1) # Remove only the 3rd line
        $permissionsContent.content.Count | Should -be 3
        $permissionsContent.content[0].Trim() | Should -be 'contents: read'
        $permissionsContent.content[1].Trim() | Should -be 'actions: read'
        $permissionsContent.content[2].Trim() | Should -be 'checks: write'

        $permissionsContent = $permissionsYaml.Get('permissions:/')
        $permissionsContent.content.Count | Should -be 4
        $permissionsContent.Remove(2, 4) # Remove more than the number of lines
        $permissionsContent.content.Count | Should -be 2 # Only the first two lines should remain
        $permissionsContent.content[0].Trim() | Should -be 'contents: read'
        $permissionsContent.content[1].Trim() | Should -be 'actions: read'
    }

    It 'Test YamlClass GetCustomJobsFromYaml' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $customizedYaml = [Yaml]::load((Join-Path $PSScriptRoot 'CustomizedYamlSnippet-All.txt'))
        $nonCustomizedYaml = [Yaml]::load((Join-Path $PSScriptRoot 'YamlSnippet.txt'))

        # Get Custom jobs from yaml
        $customJobs = $customizedYaml.GetCustomJobsFromYaml('CustomJob*')
        $customJobs | Should -Not -BeNullOrEmpty
        $customJobs.Count | Should -be 2

        $customJobs[0].Name | Should -Be 'CustomJob-MyFinalJob'
        $customJobs[0].Origin | Should -Be 'FinalRepository'

        $customJobs[1].Name | Should -Be 'CustomJob-MyCustomTemplateJob'
        $customJobs[1].Origin | Should -Be 'TemplateRepository'

        $emptyCustomJobs = $nonCustomizedYaml.GetCustomJobsFromYaml('CustomJob*')
        $emptyCustomJobs | Should -BeNullOrEmpty
    }

    It 'Test YamlClass AddCustomJobsToYaml' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $customTemplateYaml = [Yaml]::load((Join-Path $PSScriptRoot 'CustomizedYamlSnippet-TemplateRepository.txt'))
        $finalRepositoryYaml = [Yaml]::load((Join-Path $PSScriptRoot 'CustomizedYamlSnippet-FinalRepository.txt'))
        $nonCustomizedYaml = [Yaml]::load((Join-Path $PSScriptRoot 'YamlSnippet.txt'))

        $customTemplateJobs = $customTemplateYaml.GetCustomJobsFromYaml('CustomJob*')
        $customTemplateJobs | Should -Not -BeNullOrEmpty
        $customTemplateJobs.Count | Should -be 1
        $customTemplateJobs[0].Name | Should -Be 'CustomJob-MyCustomTemplateJob'
        $customTemplateJobs[0].Origin | Should -Be 'FinalRepository' # Custom template job has FinalRepository as origin when in the template itself

        # Add the custom job to the non-customized yaml
        $nonCustomizedYaml.AddCustomJobsToYaml($customTemplateJobs, [CustomizationOrigin]::TemplateRepository)

        $nonCustomizedYaml.content -join "`r`n" | Should -Be ($finalRepositoryYaml.content -join "`r`n")

        # Adding the jobs again doesn't have an effect
        $nonCustomizedYaml.AddCustomJobsToYaml($customTemplateJobs, [CustomizationOrigin]::TemplateRepository)

        $nonCustomizedYaml.content -join "`r`n" | Should -Be ($finalRepositoryYaml.content -join "`r`n")
    }

    It('Test YamlClass ApplyTemplateCustomizations') {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $srcContent = Get-Content (Join-Path $PSScriptRoot 'YamlSnippet.txt')
        $resultContent = Get-Content (Join-Path $PSScriptRoot 'CustomizedYamlSnippet-FinalRepository.txt')

        [Yaml]::ApplyTemplateCustomizations([ref] $srcContent, (Join-Path $PSScriptRoot 'CustomizedYamlSnippet-TemplateRepository.txt'))

        $srcContent | Should -Be ($resultContent -join "`n")
    }

    It('Test YamlClass ApplyFinalCustomizations') {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $srcContent = Get-Content (Join-Path $PSScriptRoot 'YamlSnippet.txt')
        $resultContent = Get-Content (Join-Path $PSScriptRoot 'CustomizedYamlSnippet-TemplateRepository.txt')

        [Yaml]::ApplyFinalCustomizations([ref] $srcContent, (Join-Path $PSScriptRoot 'CustomizedYamlSnippet-TemplateRepository.txt')) # Threat the template repo as a final repo

        $srcContent | Should -Be ($resultContent -join "`n")
    }
}

Describe "CheckForUpdates Action: CheckForUpdates.HelperFunctions.ps1" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "yamlclass.ps1")
        Import-Module (Join-Path $scriptRoot "..\Github-Helper.psm1") -DisableNameChecking -Force
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'tmpSrcFile', Justification = 'False positive.')]
        $tmpSrcFile = Join-Path $PSScriptRoot "tempSrcFile.json"
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'tmpDstFile', Justification = 'False positive.')]
        $tmpDstFile = Join-Path $PSScriptRoot "tempDestFile.json"
    }

    AfterEach {
        # Clean up temporary files
        if (Test-Path $tmpSrcFile) {
            Remove-Item -Path $tmpSrcFile -Force
        }
        if (Test-Path $tmpDstFile) {
            Remove-Item -Path $tmpDstFile -Force
        }
    }

    It 'ModifyRunsOnAndShell updates runs-on and shell in all workflow jobs' {
        $yaml = [Yaml]::new(@(
            "jobs:",
            "  CheckForUpdates:",
            "    runs-on: [ windows-latest ]",
            "    steps:",
            "      - name: Read settings",
            "        with:",
            "          shell: powershell",
            "  CreateRelease:",
            "    runs-on: [ windows-latest ]",
            "    steps:",
            "      - name: Create release",
            "        with:",
            "          shell: powershell"
        ))
        $repoSettings = @{
            "runs-on" = "self-hosted, custom-label"
            "shell" = "pwsh"
        }

        ModifyRunsOnAndShell -yaml $yaml -repoSettings $repoSettings

        ($yaml.Get('jobs:/CheckForUpdates:/runs-on').content -join '') | Should -Be 'runs-on: [ self-hosted, custom-label ]'
        ($yaml.Get('jobs:/CheckForUpdates:/steps:/- name: Read settings/with:/shell:').content -join '') | Should -Be 'shell: pwsh'
        ($yaml.Get('jobs:/CreateRelease:/runs-on').content -join '') | Should -Be 'runs-on: [ self-hosted, custom-label ]'
        ($yaml.Get('jobs:/CreateRelease:/steps:/- name: Create release/with:/shell:').content -join '') | Should -Be 'shell: pwsh'
    }

    It 'Applies draft skipping after generating dependency builds when enabled is <Enabled>' -TestCases @(
        @{ Enabled = $false }
        @{ Enabled = $true }
    ) {
        param($Enabled)
        . (Join-Path $scriptRoot '..\AL-Go-Helper.ps1' -Resolve)
        $source = Join-Path $PSScriptRoot '..\Templates\Per Tenant Extension\.github\workflows\PullRequestHandler.yaml'
        Mock ReadSettings {
            @{
                'runs-on' = 'windows-latest'
                shell = 'powershell'
                type = 'PTE'
                powerPlatformSolutionFolder = ''
                pullRequestTrigger = 'pull_request_target'
                CICDPullRequestBranches = @('main')
                skipDraftPullRequests = $Enabled
            }
        }

        $modified = GetWorkflowContentWithChangesFromSettings -srcFile $source -repoSettings @{} -depth 3
        $yaml = [Yaml]::new($modified.Split("`n"))
        $yaml.GetNextLevel('jobs:/') | Should -Contain 'Build1:'
        $yaml.GetNextLevel('jobs:/') | Should -Contain 'Build2:'
        foreach ($job in $yaml.GetNextLevel('jobs:/')) {
            if ($Enabled -and $job -ne 'PregateCheck:') {
                $yaml.GetProperty("jobs:/$job/if:") | Should -Match '^\(github.event_name == ''merge_group'' \|\| github.event.pull_request.draft == false\) && '
            }
            else {
                $yaml.GetProperty("jobs:/$job/if:") | Should -Not -Match 'pull_request\.draft'
            }
        }
        if ($Enabled) {
            $yaml.GetPropertyArray('on:/pull_request_target:/types:') | Should -Contain 'ready_for_review'
        }
        else {
            $yaml.Get('on:/pull_request_target:/types:') | Should -BeNullOrEmpty
        }

        Mock Trace-Information {}
        $customFile = Join-Path $TestDrive 'custom.yaml'
        @(
            'jobs:'
            '  CustomJobStandalone:'
            '    runs-on: ubuntu-latest'
            '    steps: []'
            '  CustomJobAlways:'
            '    if: ${{ always() }}'
            '    runs-on: ubuntu-latest'
            '    steps: []'
        ) | Set-Content $customFile -Encoding UTF8
        $customYaml = [Yaml]::Load($customFile)
        [Yaml]::ApplyTemplateCustomizations([ref] $modified, $customFile)
        (Get-Content $customFile -Raw -Encoding UTF8).Replace('CustomJob', 'CustomJobRepo') | Set-Content $customFile -Encoding UTF8
        [Yaml]::ApplyFinalCustomizations([ref] $modified, $customFile)
        $yaml = [Yaml]::new($modified.Split("`n"))
        foreach ($name in @('Standalone', 'Always')) {
            $expected = ($customYaml.Get("jobs:/CustomJob${name}:/").content -join "`n").TrimEnd()
            ($yaml.Get("jobs:/CustomJob${name}:/").content -join "`n").TrimEnd() | Should -Be $expected
            ($yaml.Get("jobs:/CustomJobRepo${name}:/").content -join "`n").TrimEnd() | Should -Be $expected
        }
    }

    It 'Keeps Copilot review jobs hosted with self-hosted build settings in <Template>' -TestCases @(
        @{ Template = 'Per Tenant Extension' }
        @{ Template = 'AppSource App' }
    ) {
        param($Template)
        . (Join-Path $scriptRoot '..\AL-Go-Helper.ps1' -Resolve)
        $source = Join-Path $PSScriptRoot "..\Templates\$Template\.github\workflows\CopilotPRReviewRunner.yaml"
        Mock ReadSettings { @{ 'runs-on' = 'self-hosted, custom-label'; shell = 'powershell' } }

        $modified = GetWorkflowContentWithChangesFromSettings -srcFile $source -repoSettings @{} -depth 1

        ([regex]::Matches($modified, 'runs-on:\s+\[\s+windows-latest\s+\]')).Count | Should -Be 3
        $modified | Should -Not -Match 'self-hosted|custom-label'
        $modified | Should -Match 'shell: pwsh'
    }

    It 'ModifyRunsOnAndShell rejects powershell with ubuntu-latest' {
        $yaml = [Yaml]::new(@(
            "jobs:",
            "  test:",
            "    runs-on: [ windows-latest ]"
        ))
        $repoSettings = @{
            "runs-on" = "ubuntu-latest"
            "shell" = "powershell"
        }

        { ModifyRunsOnAndShell -yaml $yaml -repoSettings $repoSettings } | Should -Throw '*The shell cannot be set to powershell when runs-on is ubuntu-latest*'
    }

    It 'Adds Copilot review triggers only when enabled in <Template>' -TestCases @(
        @{ Template = 'Per Tenant Extension' }
        @{ Template = 'AppSource App' }
    ) {
        param($Template)
        . (Join-Path $scriptRoot '..\AL-Go-Helper.ps1' -Resolve)
        $workflowFolder = Join-Path $PSScriptRoot "..\Templates\$Template\.github\workflows"
        $reviewSettings = @{ enabled = $true }
        Mock ReadSettings { @{ 'runs-on' = 'windows-latest'; shell = 'pwsh'; CodeReviewAgent = $reviewSettings } }

        foreach ($branches in @(
            @{ expected = @('main') }
            @{ configured = @(); expected = @('main') }
            @{ configured = @('main', 'release/**', '!release/**-alpha'); expected = @('main', 'release/**', '!release/**-alpha') }
            @{ configured = @("release/o'clock", 'release/"quoted"'); expected = @("release/o'clock", 'release/"quoted"') }
        )) {
            if ($branches.ContainsKey('configured')) {
                $reviewSettings.branches = $branches.configured
            }
            $intakeContent = GetWorkflowContentWithChangesFromSettings -srcFile (Join-Path $workflowFolder 'CopilotPRReview.yaml') -repoSettings @{} -depth 1
            $intake = [Yaml]::new($intakeContent.Split("`n"))
            $intake.GetNextLevel('on:/') | Should -Be @('workflow_dispatch:', 'pull_request:')
            $intake.GetProperty('on:/pull_request:/branches:') | Should -Be (ConvertTo-Json -InputObject $branches.expected -Compress)
            $intake.GetPropertyArray('on:/pull_request:/types:') | Should -Be @('opened', 'reopened', 'synchronize', 'ready_for_review')
        }

        $runnerContent = GetWorkflowContentWithChangesFromSettings -srcFile (Join-Path $workflowFolder 'CopilotPRReviewRunner.yaml') -repoSettings @{} -depth 1
        $runner = [Yaml]::new($runnerContent.Split("`n"))
        $runner.GetNextLevel('on:/') | Should -Be @('workflow_dispatch:', 'workflow_run:')
        $runner.GetPropertyArray('on:/workflow_run:/workflows:') | Should -Be @('Copilot PR Review')
        $runner.GetPropertyArray('on:/workflow_run:/types:') | Should -Be @('completed')

        foreach ($workflow in @(
            @{ yaml = $intake; file = 'CopilotPRReview.yaml' }
            @{ yaml = $runner; file = 'CopilotPRReviewRunner.yaml' }
        )) {
            $original = [Yaml]::Load((Join-Path $workflowFolder $workflow.file))
            $original.Replace('on:', @())
            $workflow.yaml.Replace('on:', @())
            $workflow.yaml.content | Should -Be $original.content -Because 'Opt-in must preserve job guards, permissions, concurrency and steps'
        }
    }

    It 'Keeps Copilot review triggers inert with <State> settings in <Template>' -TestCases @(
        @{ Template = 'Per Tenant Extension'; State = 'missing'; ReviewSettings = $null }
        @{ Template = 'Per Tenant Extension'; State = 'disabled'; ReviewSettings = @{ enabled = $false } }
        @{ Template = 'Per Tenant Extension'; State = 'missing enabled'; ReviewSettings = @{ branches = @('release/**') } }
        @{ Template = 'AppSource App'; State = 'missing'; ReviewSettings = $null }
        @{ Template = 'AppSource App'; State = 'disabled'; ReviewSettings = @{ enabled = $false } }
        @{ Template = 'AppSource App'; State = 'missing enabled'; ReviewSettings = @{ branches = @('release/**') } }
    ) {
        param($Template, $State, $ReviewSettings)
        . (Join-Path $scriptRoot '..\AL-Go-Helper.ps1' -Resolve)
        $settings = @{ 'runs-on' = 'windows-latest'; shell = 'pwsh' }
        if ($null -ne $ReviewSettings) {
            $settings.CodeReviewAgent = $ReviewSettings
        }
        Mock ReadSettings { $settings }

        foreach ($file in @('CopilotPRReview.yaml', 'CopilotPRReviewRunner.yaml')) {
            $source = Join-Path $PSScriptRoot "..\Templates\$Template\.github\workflows\$file"
            $modified = GetWorkflowContentWithChangesFromSettings -srcFile $source -repoSettings @{} -depth 1
            $yaml = [Yaml]::new($modified.Split("`n"))
            $yaml.GetNextLevel('on:/') | Should -Be @('workflow_dispatch:') -Because "$State settings must not add automatic review triggers"
            $yaml.content | Should -Be ([Yaml]::Load($source)).content
        }
    }

    It 'ModifyRunsOnAndShell rejects unsupported shells' {
        $yaml = [Yaml]::new(@(
            "jobs:",
            "  test:",
            "    runs-on: [ windows-latest ]"
        ))
        $repoSettings = @{
            "runs-on" = "windows-latest"
            "shell" = "bash"
        }

        { ModifyRunsOnAndShell -yaml $yaml -repoSettings $repoSettings } | Should -Throw '*The shell can only be set to powershell or pwsh*'
    }

    It 'GetModifiedSettingsContent returns correct content when destination file is not empty' {
        # Create settings files with the content
        @{ "`$schema" = "someSchema"; "srcSetting" = "value1" } | ConvertTo-Json -Depth 10 | Out-File -FilePath $tmpSrcFile -Force
        @{ "setting1" = "value2" } | ConvertTo-Json -Depth 10 | Out-File -FilePath $tmpDstFile -Force

        $modifiedContentJson = GetModifiedSettingsContent -srcSettingsFile $tmpSrcFile -dstSettingsFile $tmpDstFile

        $modifiedContent = $modifiedContentJson | ConvertFrom-Json
        $modifiedContent | Should -Not -BeNullOrEmpty
        $modifiedContent.PSObject.Properties.Name.Count | Should -Be 2 # setting1 and $schema
        $modifiedContent."setting1" | Should -Be "value2"
        $modifiedContent."`$schema" | Should -Be "someSchema"
    }

    It 'GetModifiedSettingsContent reads a literal bracketed destination' {
        $source = Join-Path $TestDrive 'SettingsSource.json'
        $destination = Join-Path $TestDrive 'Settings[1].json'
        Set-Content -LiteralPath $source -Value '{"setting":"source"}'
        Set-Content -LiteralPath $destination -Value '{"setting":"destination"}'
        Set-Content -LiteralPath (Join-Path $TestDrive 'Settings1.json') -Value '{"setting":"wrong"}'

        $modifiedContent = GetModifiedSettingsContent -srcSettingsFile $source -dstSettingsFile $destination | ConvertFrom-Json

        $modifiedContent.setting | Should -Be 'destination'
    }

    It 'GetModifiedSettingsContent returns correct content when destination file is empty' {
        # Create only the source file
        @{ "`$schema" = "someSchema"; "srcSetting" = "value1" } | ConvertTo-Json -Depth 10 | Out-File -FilePath $tmpSrcFile -Force
        '' | Out-File -FilePath $tmpDstFile -Force
        $modifiedContentJson = GetModifiedSettingsContent -srcSettingsFile $tmpSrcFile -dstSettingsFile $tmpDstFile

        $modifiedContent = $modifiedContentJson | ConvertFrom-Json
        $modifiedContent | Should -Not -BeNullOrEmpty
        @($modifiedContent.PSObject.Properties.Name).Count | Should -Be 2 # srcSetting and $schema
        $modifiedContent."`$schema" | Should -Be "someSchema"
        $modifiedContent."srcSetting" | Should -Be "value1"
    }

    It 'GetModifiedSettingsContent returns correct content when destination file does not exist' {
        # Create only the source file
        @{ "`$schema" = "someSchema"; "srcSetting" = "value1" } | ConvertTo-Json -Depth 10 | Out-File -FilePath $tmpSrcFile -Force

        Test-Path $tmpDstFile | Should -Be $false
        $modifiedContentJson = GetModifiedSettingsContent -srcSettingsFile $tmpSrcFile -dstSettingsFile $tmpDstFile

        $modifiedContent = $modifiedContentJson | ConvertFrom-Json
        $modifiedContent | Should -Not -BeNullOrEmpty
        $modifiedContent.PSObject.Properties.Name.Count | Should -Be 2 # srcSetting and $schema
        $modifiedContent."srcSetting" | Should -Be "value1"
        $modifiedContent."`$schema" | Should -Be "someSchema"
    }

    It 'GetModifiedSettingsContent does not create a literal * property when destination only contains $schema' {
        # Repro for PS5 behavior where Select-Object with wildcard can emit "*": null
        @{ "`$schema" = "sourceSchema"; "srcSetting" = "value1" } | ConvertTo-Json -Depth 10 | Out-File -FilePath $tmpSrcFile -Force
        @{ "`$schema" = "destinationSchema" } | ConvertTo-Json -Depth 10 | Out-File -FilePath $tmpDstFile -Force

        $modifiedContentJson = GetModifiedSettingsContent -srcSettingsFile $tmpSrcFile -dstSettingsFile $tmpDstFile
        $modifiedContent = $modifiedContentJson | ConvertFrom-Json

        $modifiedContent | Should -Not -BeNullOrEmpty
        @($modifiedContent.PSObject.Properties.Name) | Should -Not -Contain '*'
        $modifiedContentJson | Should -Not -Match '"\*"\s*:'
        @($modifiedContent.PSObject.Properties.Name).Count | Should -Be 1
        $modifiedContent."`$schema" | Should -Be "sourceSchema"
    }
}

Describe "CheckForUpdates Action: ApplyWorkflowDefaultInputs Tests" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")
    }

    It 'ApplyWorkflowDefaultInputs applies default values to workflow inputs' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML with both workflow_dispatch and workflow_call inputs
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      directCommit:",
            "        description: Direct Commit?",
            "        type: boolean",
            "        default: false",
            "      useGhTokenWorkflow:",
            "        description: Use GhTokenWorkflow?",
            "        type: boolean",
            "        default: false",
            "      updateVersionNumber:",
            "        description: Version number",
            "        required: false",
            "        default: ''",
            "  workflow_call:",
            "    inputs:",
            "      directCommit:",
            "        description: Direct Commit?",
            "        type: boolean",
            "        default: false",
            "      useGhTokenWorkflow:",
            "        description: Use GhTokenWorkflow?",
            "        type: boolean",
            "        default: false",
            "      updateVersionNumber:",
            "        description: Version number",
            "        required: false",
            "        default: ''",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest",
            "    steps:",
            "      - run: echo test"
        )

        $yaml = [Yaml]::new($yamlContent)

        # Create settings with workflow input defaults
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "directCommit"; "value" = $true },
                @{ "name" = "useGhTokenWorkflow"; "value" = $true },
                @{ "name" = "updateVersionNumber"; "value" = "+0.1" }
            )
        }

        # Apply the defaults
        ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow"

        # Verify the defaults were applied to workflow_dispatch
        $yaml.Get('on:/workflow_dispatch:/inputs:/directCommit:/default:').content -join '' | Should -Be 'default: true'
        $yaml.Get('on:/workflow_dispatch:/inputs:/useGhTokenWorkflow:/default:').content -join '' | Should -Be 'default: true'
        $yaml.Get('on:/workflow_dispatch:/inputs:/updateVersionNumber:/default:').content -join '' | Should -Be "default: '+0.1'"

        # Verify the defaults were also applied to workflow_call
        $yaml.Get('on:/workflow_call:/inputs:/directCommit:/default:').content -join '' | Should -Be 'default: true'
        $yaml.Get('on:/workflow_call:/inputs:/useGhTokenWorkflow:/default:').content -join '' | Should -Be 'default: true'
        $yaml.Get('on:/workflow_call:/inputs:/updateVersionNumber:/default:').content -join '' | Should -Be "default: '+0.1'"
    }

    It 'ApplyWorkflowDefaultInputs handles empty workflowDefaultInputs array' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      myInput:",
            "        type: boolean",
            "        default: false",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)
        $originalContent = $yaml.content -join "`n"

        # Create settings with empty workflowDefaultInputs array
        $repoSettings = @{
            "workflowDefaultInputs" = @()
        }

        # Apply the defaults - should not throw and should not modify workflow
        { ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow" } | Should -Not -Throw
        $yaml.content -join "`n" | Should -Be $originalContent
        $yaml.Get('on:/workflow_dispatch:/inputs:/myInput:/default:').content -join '' | Should -Be 'default: false'
    }

    It 'ApplyWorkflowDefaultInputs handles workflows without workflow_dispatch' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML without workflow_dispatch
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  push:",
            "    branches: [ main ]",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest",
            "    steps:",
            "      - run: echo test"
        )

        $yaml = [Yaml]::new($yamlContent)
        $originalContent = $yaml.content -join "`n"

        # Create settings with workflow input defaults
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "directCommit"; "value" = $true }
            )
        }

        # Apply the defaults - should not throw or modify YAML
        { ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow" } | Should -Not -Throw
        $yaml.content -join "`n" | Should -Be $originalContent
    }

    It 'ApplyWorkflowDefaultInputs handles workflow_dispatch without inputs section' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML with workflow_dispatch but no inputs
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)
        $originalContent = $yaml.content -join "`n"

        # Create settings with workflow input defaults
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "someInput"; "value" = $true }
            )
        }

        # Apply the defaults - should not throw or modify YAML
        { ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow" } | Should -Not -Throw
        $yaml.content -join "`n" | Should -Be $originalContent
    }

    It 'ApplyWorkflowDefaultInputs applies multiple defaults to same workflow' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML with multiple inputs in both workflow_dispatch and workflow_call
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      input1:",
            "        type: boolean",
            "        default: false",
            "      input2:",
            "        type: number",
            "        default: 0",
            "      input3:",
            "        type: string",
            "        default: ''",
            "      input4:",
            "        type: choice",
            "        options:",
            "          - optionA",
            "          - optionB",
            "        default: optionA",
            "  workflow_call:",
            "    inputs:",
            "      input1:",
            "        type: boolean",
            "        default: false",
            "      input2:",
            "        type: number",
            "        default: 0",
            "      input3:",
            "        type: string",
            "        default: ''",
            "      input4:",
            "        type: choice",
            "        options:",
            "          - optionA",
            "          - optionB",
            "        default: optionA",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)

        # Create settings with multiple defaults
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "input1"; "value" = $true },
                @{ "name" = "input2"; "value" = 5 },
                @{ "name" = "input3"; "value" = "test-value" },
                @{ "name" = "input4"; "value" = "optionB" }
            )
        }

        # Apply the defaults
        ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow"

        # Verify all defaults were applied to workflow_dispatch
        $yaml.Get('on:/workflow_dispatch:/inputs:/input1:/default:').content -join '' | Should -Be 'default: true'
        $yaml.Get('on:/workflow_dispatch:/inputs:/input2:/default:').content -join '' | Should -Be 'default: 5'
        $yaml.Get('on:/workflow_dispatch:/inputs:/input3:/default:').content -join '' | Should -Be "default: 'test-value'"
        $yaml.Get('on:/workflow_dispatch:/inputs:/input4:/default:').content -join '' | Should -Be "default: 'optionB'"

        # Verify all defaults were also applied to workflow_call
        $yaml.Get('on:/workflow_call:/inputs:/input1:/default:').content -join '' | Should -Be 'default: true'
        $yaml.Get('on:/workflow_call:/inputs:/input2:/default:').content -join '' | Should -Be 'default: 5'
        $yaml.Get('on:/workflow_call:/inputs:/input3:/default:').content -join '' | Should -Be "default: 'test-value'"
        $yaml.Get('on:/workflow_call:/inputs:/input4:/default:').content -join '' | Should -Be "default: 'optionB'"
    }

    It 'ApplyWorkflowDefaultInputs ignores defaults for non-existent inputs' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML with both workflow_dispatch and workflow_call
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      existingInput:",
            "        type: boolean",
            "        default: false",
            "  workflow_call:",
            "    inputs:",
            "      existingInput:",
            "        type: boolean",
            "        default: false",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)
        $originalContent = $yaml.content -join "`n"

        # Create settings with only non-existent input names
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "nonExistentInput"; "value" = "ignored" },
                @{ "name" = "anotherMissingInput"; "value" = 42 }
            )
        }

        # Apply defaults for non-existent inputs - should not throw or modify YAML
        { ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow" } | Should -Not -Throw
        $yaml.content -join "`n" | Should -Be $originalContent
    }

    It 'ApplyWorkflowDefaultInputs applies only existing inputs when mixed with non-existent inputs' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML with both workflow_dispatch and workflow_call
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      existingInput:",
            "        type: boolean",
            "        default: false",
            "  workflow_call:",
            "    inputs:",
            "      existingInput:",
            "        type: boolean",
            "        default: false",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)

        # Create settings with both existing and non-existent input names
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "existingInput"; "value" = $true },
                @{ "name" = "nonExistentInput"; "value" = "ignored" },
                @{ "name" = "anotherMissingInput"; "value" = 42 }
            )
        }

        # Apply the defaults - should not throw
        { ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow" } | Should -Not -Throw

        # Verify only the existing input was modified in workflow_dispatch
        $yaml.Get('on:/workflow_dispatch:/inputs:/existingInput:/default:').content -join '' | Should -Be 'default: true'

        # Verify only the existing input was also modified in workflow_call
        $yaml.Get('on:/workflow_call:/inputs:/existingInput:/default:').content -join '' | Should -Be 'default: true'
    }

    It 'ApplyWorkflowDefaultInputs applies last value when multiple entries have same input name' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a test workflow YAML with both workflow_dispatch and workflow_call
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      input1:",
            "        type: string",
            "        default: ''",
            "      input2:",
            "        type: boolean",
            "        default: false",
            "  workflow_call:",
            "    inputs:",
            "      input1:",
            "        type: string",
            "        default: ''",
            "      input2:",
            "        type: boolean",
            "        default: false",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)

        # Create settings with duplicate entries for input1 - simulating merged conditional settings
        # This can happen when multiple conditionalSettings blocks both match and both define the same input
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "input1"; "value" = "first-value" },
                @{ "name" = "input2"; "value" = $false },
                @{ "name" = "input1"; "value" = "second-value" },  # Duplicate input1
                @{ "name" = "input1"; "value" = "final-value" }    # Another duplicate input1
            )
        }

        # Apply the defaults
        ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow"

        # Verify "last wins" - the final value for input1 should be applied to workflow_dispatch
        $yaml.Get('on:/workflow_dispatch:/inputs:/input1:/default:').content -join '' | Should -Be "default: 'final-value'"
        $yaml.Get('on:/workflow_dispatch:/inputs:/input2:/default:').content -join '' | Should -Be 'default: false'

        # Verify "last wins" also applies to workflow_call
        $yaml.Get('on:/workflow_call:/inputs:/input1:/default:').content -join '' | Should -Be "default: 'final-value'"
        $yaml.Get('on:/workflow_call:/inputs:/input2:/default:').content -join '' | Should -Be 'default: false'
    }

    It 'ApplyWorkflowDefaultInputs updates workflow_call inputs only when matching workflow_dispatch input exists' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a workflow where workflow_call has an input that also exists in workflow_dispatch
        # and another input that does NOT exist in workflow_dispatch
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      sharedInput:",
            "        type: string",
            "        default: 'dispatch-default'",
            "  workflow_call:",
            "    inputs:",
            "      sharedInput:",
            "        type: string",
            "        default: 'call-default'",
            "      callOnlyInput:",
            "        type: boolean",
            "        default: false",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)

        # Provide defaults for both inputs
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "sharedInput"; "value" = "new-value" },
                @{ "name" = "callOnlyInput"; "value" = $true }
            )
        }

        # Apply the defaults
        ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow"

        # Verify workflow_dispatch: sharedInput should be updated
        $yaml.Get('on:/workflow_dispatch:/inputs:/sharedInput:/default:').content -join '' | Should -Be "default: 'new-value'"

        # Verify workflow_call: Only sharedInput should be updated (exists in workflow_dispatch)
        $yaml.Get('on:/workflow_call:/inputs:/sharedInput:/default:').content -join '' | Should -Be "default: 'new-value'"

        # Verify workflow_call: callOnlyInput should NOT be updated (doesn't exist in workflow_dispatch)
        $yaml.Get('on:/workflow_call:/inputs:/callOnlyInput:/default:').content -join '' | Should -Be 'default: false'
    }

    It 'ApplyWorkflowDefaultInputs handles workflow with only workflow_call inputs' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a workflow that only has workflow_call (no workflow_dispatch)
        # Per the rule: workflow_call inputs are only updated when matching workflow_dispatch input exists
        # Since there's no workflow_dispatch, no updates should be applied
        $yamlContent = @(
            "name: 'Reusable Workflow'",
            "on:",
            "  workflow_call:",
            "    inputs:",
            "      input1:",
            "        type: string",
            "        default: ''",
            "      input2:",
            "        type: boolean",
            "        default: false",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)
        $originalContent = $yaml.content -join "`n"

        # Provide defaults
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "input1"; "value" = "reusable-value" },
                @{ "name" = "input2"; "value" = $true }
            )
        }

        # Apply the defaults
        ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow"

        # Verify YAML was not modified
        $yaml.content -join "`n" | Should -Be $originalContent
    }

    It 'ApplyWorkflowDefaultInputs handles workflow_call without inputs section' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create a workflow with workflow_call that has an inputs section but no actual inputs
        $yamlContent = @(
            "name: 'Test Workflow'",
            "on:",
            "  workflow_dispatch:",
            "    inputs:",
            "      dispatchInput:",
            "        type: string",
            "        default: ''",
            "  workflow_call:",
            "jobs:",
            "  test:",
            "    runs-on: ubuntu-latest"
        )

        $yaml = [Yaml]::new($yamlContent)

        # Provide defaults
        $repoSettings = @{
            "workflowDefaultInputs" = @(
                @{ "name" = "dispatchInput"; "value" = "test-value" },
                @{ "name" = "nonExistentInput"; "value" = "ignored" }
            )
        }

        # Apply the defaults
        ApplyWorkflowDefaultInputs -yaml $yaml -repoSettings $repoSettings -workflowName "Test Workflow"

        # Verify workflow_dispatch input was updated
        $yaml.Get('on:/workflow_dispatch:/inputs:/dispatchInput:/default:').content -join '' | Should -Be "default: 'test-value'"

        # Verify workflow_call remains unchanged (no inputs to update)
        $yaml.Get('on:/workflow_call:').content -join '' | Should -Be 'workflow_call:'
    }
}

Describe "CheckForUpdates Action: ApplyWorkflowDefaultInput Tests" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")
    }

    It 'ApplyWorkflowDefaultInput ignores default when input with same name does not exist' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create workflow with input
        $yamlContent = @(
            "inputs:",
            "  myInput:",
            "    description: 'My input'",
            "    type: boolean",
            "    default: false"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        $originalContent = $yaml.content -join "`n"

        # Apply default value
        $defaultInput = @{ 'name' = 'otherInput'; 'value' = $true }
        $result = ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput

        # Verify no changes were made and function returned false
        $result | Should -Be $false
        $yaml.content -join "`n" | Should -Be $originalContent
    }

    It 'ApplyWorkflowDefaultInput updates only input with matching name' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create workflow with input
        $yamlContent = @(
            "inputs:",
            "  input1:",
            "    description: 'Input 1'",
            "    type: boolean",
            "    default: false",
            "  input2:",
            "    description: 'Input 2'",
            "    type: boolean",
            "    default: false"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply default value
        $defaultInput = @{ 'name' = 'input1'; 'value' = $true }
        $result = ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput

        # Verify changes were made and function returned true
        $result | Should -Be $true
        $inputs.Get('input1:/default:').content -join '' | Should -Be "default: true"
        $inputs.Get('input2:/default:').content -join '' | Should -Be "default: false"
    }

    It 'ApplyWorkflowDefaultInput is case-insensitive for input names' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create workflow with specific casing
        $yamlContent = @(
            "inputs:",
            "  MyInput:",
            "    description: 'My input'",
            "    type: boolean",
            "    default: false"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply default value with different casing
        $defaultInput = @{ 'name' = 'myInput'; 'value' = $true }
        $result = ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput

        # Verify default was applied despite case difference (case-insensitive matching)
        $result | Should -Be $true
        $inputs.Get('MyInput:/default:').content -join '' | Should -Be 'default: true'
    }

    It 'ApplyWorkflowDefaultInput inserts default line when missing' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Create workflow with input without default line
        $yamlContent = @(
            "inputs:",
            "  myInput:",
            "    description: 'My input without default'",
            "    type: string"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply default value
        $defaultInput = @{ 'name' = 'myInput'; 'value' = 'new-default' }
        $result = ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput

        # Verify default line was inserted and function returned true
        $result | Should -Be $true
        $inputSection = $inputs.Get('myInput:/')
        $inputSection.content -join '' | Should -BeLike "*default: 'new-default'*"
    }

    It 'ApplyWorkflowDefaultInput handles special YAML characters in string values' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Test colon
        $yamlContent = @(
            "inputs:",
            "  input1:",
            "    type: string",
            "    default: ''"
        )
        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')
        $defaultInput = @{ 'name' = 'input1'; 'value' = 'value: with colon' }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput
        $inputSection = $inputs.Get('input1:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'value: with colon'"

        # Test hash/comment
        $yamlContent = @(
            "inputs:",
            "  input2:",
            "    type: string",
            "    default: ''"
        )
        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')
        $defaultInput = @{ 'name' = 'input2'; 'value' = 'value # with comment' }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput
        $inputSection = $inputs.Get('input2:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'value # with comment'"

        # Test quotes
        $yamlContent = @(
            "inputs:",
            "  input3:",
            "    type: string",
            "    default: ''"
        )
        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')
        $defaultInput = @{ 'name' = 'input3'; 'value' = "value with 'quotes' inside" }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput
        $inputSection = $inputs.Get('input3:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'value with ''quotes'' inside'"
    }

    It 'ApplyWorkflowDefaultInput handles environment input type' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  environmentName:",
            "    description: Environment to deploy to",
            "    type: environment",
            "    default: ''"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply environment value (should be treated as string)
        $defaultInput = @{ 'name' = 'environmentName'; 'value' = 'production' }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput

        # Verify environment value is set as string
        $inputSection = $inputs.Get('environmentName:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'production'"
    }

    It 'ApplyWorkflowDefaultInput validates invalid choice value not in options' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  deploymentType:",
            "    type: choice",
            "    options:",
            "      - Development",
            "      - Staging",
            "      - Production",
            "    default: Development"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply invalid choice value - should throw
        $defaultInput = @{ 'name' = 'deploymentType'; 'value' = 'Testing' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Throw "*not a valid choice*"
    }

    It 'ApplyWorkflowDefaultInput handles different value types' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        # Test boolean
        $yamlContent = @(
            "inputs:",
            "  boolInput:",
            "    type: boolean",
            "    default: false"
        )
        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')
        $defaultInput = @{ 'name' = 'boolInput'; 'value' = $true }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput
        $inputSection = $inputs.Get('boolInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be 'default: true'

        # Test string
        $yamlContent = @(
            "inputs:",
            "  stringInput:",
            "    type: string",
            "    default: ''"
        )
        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')
        $defaultInput = @{ 'name' = 'stringInput'; 'value' = 'test' }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput
        $inputSection = $inputs.Get('stringInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'test'"

        # Test number
        $yamlContent = @(
            "inputs:",
            "  numberInput:",
            "    type: number",
            "    default: 0"
        )
        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')
        $defaultInput = @{ 'name' = 'numberInput'; 'value' = 42 }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput
        $inputSection = $inputs.Get('numberInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be 'default: 42'
    }

    It 'ApplyWorkflowDefaultInput validates boolean type mismatch' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  boolInput:",
            "    type: boolean",
            "    default: false"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply wrong type - should throw
        $defaultInput = @{ 'name' = 'boolInput'; 'value' = 'not a boolean' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Throw "*Expected boolean value*"
    }

    It 'ApplyWorkflowDefaultInput validates number type mismatch' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  numberInput:",
            "    type: number",
            "    default: 0"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply wrong type - should throw
        $defaultInput = @{ 'name' = 'numberInput'; 'value' = 'not a number' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Throw "*Expected number value*"
    }

    It 'ApplyWorkflowDefaultInput validates string type mismatch' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  stringInput:",
            "    type: string",
            "    default: ''"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply wrong type - should throw
        $defaultInput = @{ 'name' = 'stringInput'; 'value' = $true }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Throw "*Expected string value*"
    }

    It 'ApplyWorkflowDefaultInput validates choice type accepts valid option' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  choiceInput:",
            "    type: choice",
            "    options:",
            "      - option1",
            "      - option2",
            "    default: option1"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply valid choice - should succeed
        $defaultInput = @{ 'name' = 'choiceInput'; 'value' = 'option2' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Not -Throw
        $inputSection = $inputs.Get('choiceInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'option2'"
    }

    It 'ApplyWorkflowDefaultInput validates choice value is in available options' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  choiceInput:",
            "    type: choice",
            "    options:",
            "      - option1",
            "      - option2",
            "      - option3",
            "    default: option1"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply invalid choice - should throw
        $defaultInput = @{ 'name' = 'choiceInput'; 'value' = 'invalidOption' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Throw "*not a valid choice*"
    }

    It 'ApplyWorkflowDefaultInput validates choice value with case-sensitive matching' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  releaseTypeInput:",
            "    type: choice",
            "    options:",
            "      - Release",
            "      - Prerelease",
            "      - Draft",
            "    default: Release"
        )

        # Test 1: Exact case match should succeed
        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')
        $defaultInput = @{ 'name' = 'releaseTypeInput'; 'value' = 'Prerelease' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Not -Throw
        $inputSection = $inputs.Get('releaseTypeInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'Prerelease'"

        # Test 2: Wrong case should fail
        $yaml2 = [Yaml]::new($yamlContent)
        $inputs2 = $yaml2.Get('inputs:/')
        $defaultInput2 = @{ 'name' = 'releaseTypeInput'; 'value' = 'prerelease' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs2 -defaultInput $defaultInput2 } | Should -Throw "*case-sensitive match required*"

        # Test 3: Uppercase should also fail
        $yaml3 = [Yaml]::new($yamlContent)
        $inputs3 = $yaml3.Get('inputs:/')
        $defaultInput3 = @{ 'name' = 'releaseTypeInput'; 'value' = 'PRERELEASE' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs3 -defaultInput $defaultInput3 } | Should -Throw "*case-sensitive match required*"
    }

    It 'ApplyWorkflowDefaultInput handles inputs without type specification' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  noTypeInput:",
            "    description: Input without type",
            "    default: ''"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply string value (should work as type defaults to string)
        $defaultInput = @{ 'name' = 'noTypeInput'; 'value' = 'string value' }
        { ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput } | Should -Not -Throw
        $inputSection = $inputs.Get('noTypeInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'string value'"
    }

    It 'ApplyWorkflowDefaultInput escapes single quotes in string values' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  nameInput:",
            "    type: string",
            "    default: ''"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply value with single quote
        $defaultInput = @{ 'name' = 'nameInput'; 'value' = "O'Brien" }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput

        # Verify single quote is escaped per YAML spec (doubled)
        $inputSection = $inputs.Get('nameInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'O''Brien'"
    }

    It 'ApplyWorkflowDefaultInput replaces existing default value' {
        . (Join-Path $scriptRoot "yamlclass.ps1")

        $yamlContent = @(
            "inputs:",
            "  myInput:",
            "    type: string",
            "    default: 'old-value'"
        )

        $yaml = [Yaml]::new($yamlContent)
        $inputs = $yaml.Get('inputs:/')

        # Apply new value
        $defaultInput = @{ 'name' = 'myInput'; 'value' = 'new-value' }
        ApplyWorkflowDefaultInput -workflowName 'TestWorkflow' -inputs $inputs -defaultInput $defaultInput

        # Verify default was replaced
        $inputSection = $inputs.Get('myInput:/')
        $inputSection.Get('default:').content -join '' | Should -Be "default: 'new-value'"
    }
}

Describe "ResolveFilePaths" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        $rootFolder = $PSScriptRoot

        $sourceFolder = Join-Path $rootFolder "sourceFolder"
        if (-not (Test-Path $sourceFolder)) {
            New-Item -Path $sourceFolder -ItemType Directory | Out-Null
        }
        # Create a source folder structure
        New-Item -Path (Join-Path $sourceFolder "folder/File1.txt") -ItemType File -Force | Out-Null
        New-Item -Path (Join-Path $sourceFolder "folder/File2.log") -ItemType File -Force | Out-Null
        New-Item -Path (Join-Path $sourceFolder "folder/File3.txt") -ItemType File -Force | Out-Null
        New-Item -Path (Join-Path $sourceFolder "folder/File4.md") -ItemType File -Force | Out-Null

        $originalSourceFolder = Join-Path $rootFolder "originalSourceFolder"
        if (-not (Test-Path $originalSourceFolder)) {
            New-Item -Path $originalSourceFolder -ItemType Directory | Out-Null
        }
        New-Item -Path (Join-Path $originalSourceFolder "folder/File1.txt") -ItemType File -Force | Out-Null
        New-Item -Path (Join-Path $originalSourceFolder "folder/File2.log") -ItemType File -Force | Out-Null

        # File tree:
        # sourceFolder
        # └── folder
        #     ├── File1.txt
        #     ├── File2.log
        #     ├── File3.txt
        #     └── File4.md
    }

    AfterAll {
        # Clean up
        if (Test-Path $sourceFolder) {
            Remove-Item -Path $sourceFolder -Recurse -Force
        }

        if (Test-Path $originalSourceFolder) {
            Remove-Item -Path $originalSourceFolder -Recurse -Force
        }
    }

    It 'ResolveFilePaths with specific files extensions' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $rootFolder $destinationFolder
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt"; "destinationFolder" = 'newFolder'; "destinationName" = '' }
            @{ "sourceFolder" = "folder"; "filter" = "*.md"; "destinationFolder" = 'newFolder'; "destinationName" = '' }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 3
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File1.txt")
        $fullFilePaths[0].type | Should -Be ''
        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt")
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File3.txt")
        $fullFilePaths[1].type | Should -Be ''
        $fullFilePaths[2].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File4.md")
        $fullFilePaths[2].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File4.md")
        $fullFilePaths[2].type | Should -Be ''
    }

    It 'ResolveFilePaths with specific destination names' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $rootFolder $destinationFolder
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; "destinationFolder" = 'newFolder'; "destinationName" = "CustomFile1.txt" }
            @{ "sourceFolder" = "folder"; "filter" = "File2.log"; "destinationFolder" = 'newFolder'; "destinationName" = "CustomFile2.log" }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 2
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/CustomFile1.txt")
        $fullFilePaths[0].type | Should -Be ''
        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File2.log")
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/CustomFile2.log")
        $fullFilePaths[1].type | Should -Be ''
    }

    It 'ResolveFilePaths warns and skips destinations outside the destination folder' {
        $destinationFolder = Join-Path $rootFolder "destinationFolder"
        $destinationSubfolder = Join-Path $destinationFolder "subfolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; "destinationName" = "../outside.txt" }
            @{ "sourceFolder" = "folder"; "filter" = "File2.log"; "destinationFolder" = "../outside" }
            @{ "sourceFolder" = "folder"; "filter" = "File3.txt"; "destinationFolder" = "subfolder"; "destinationName" = "../outside.txt" }
            @{ "sourceFolder" = "folder"; "filter" = "File4.md" }
        )
        Mock OutputWarning {}

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

        $fullFilePaths.Count | Should -Be 1
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File4.md")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File4.md")
        Should -Invoke OutputWarning -Times 2 -ParameterFilter { $message -like "*outside the file destination folder '$destinationFolder*" }
        Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*outside the file destination folder '$destinationSubfolder*" }
        Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*outside the base destination folder '$destinationFolder*" }
    }

    It 'ResolveFilePaths warns and skips per-project destinations outside the destination folder' {
        $destinationFolder = Join-Path $rootFolder "destinationFolder"
        $destinationProjectFolder = Join-Path $destinationFolder "project"
        $destinationProjectSubfolder = Join-Path $destinationProjectFolder "subfolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; "destinationName" = "../outside.txt"; "perProject" = $true }
            @{ "sourceFolder" = "folder"; "filter" = "File2.log"; "destinationFolder" = "../outside"; "perProject" = $true }
            @{ "sourceFolder" = "folder"; "filter" = "File3.txt"; "destinationFolder" = "subfolder"; "destinationName" = "../outside.txt"; "perProject" = $true }
            @{ "sourceFolder" = "folder"; "filter" = "File4.md"; "perProject" = $true }
        )
        Mock OutputWarning {}

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @("project"))

        $fullFilePaths.Count | Should -Be 1
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File4.md")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "project/folder/File4.md")
        Should -Invoke OutputWarning -Times 2 -ParameterFilter { $message -like "*outside the file destination folder '$destinationProjectFolder*" }
        Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*outside the file destination folder '$destinationProjectSubfolder*" }
        Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*outside the project destination folder '$destinationProjectFolder*" }
    }

    It 'ResolveFilePaths warns and skips per-project path <project> containing parent-directory traversal' -TestCases @(
        @{ project = ".." }
        @{ project = "project/.." }
        @{ project = "project/../other" }
    ) {
        param($project)

        $destinationFolder = Join-Path $rootFolder "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; "perProject" = $true }
        )
        Mock OutputWarning {}

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @($project))

        $fullFilePaths | Should -BeNullOrEmpty
        Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*for project '$project': project path contains parent-directory traversal.*" }
    }

    It 'ResolveFilePaths with type' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $PSScriptRoot $destinationFolder
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt"; "destinationFolder" = "folder"; "destinationName" = ''; type = "text" }
            @{ "sourceFolder" = "folder"; "filter" = "*.md"; "destinationFolder" = "folder"; "destinationName" = ''; type = "markdown" }
        )
        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

        # Verify destinationFullPath is not filled
        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 3
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File1.txt")
        $fullFilePaths[0].type | Should -Be "text"
        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt")
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File3.txt")
        $fullFilePaths[1].type | Should -Be "text"
        $fullFilePaths[2].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File4.md")
        $fullFilePaths[2].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File4.md")
        $fullFilePaths[2].type | Should -Be "markdown"
    }

    It 'ResolveFilePaths with original source folder' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $PSScriptRoot $destinationFolder
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt"; "destinationFolder" = "newFolder"; "destinationName" = ''; type = "text" }
            @{ "sourceFolder" = "folder"; "filter" = "*.md"; "destinationFolder" = "newFolder"; "destinationName" = ''; type = "markdown" }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -originalSourceFolder $originalSourceFolder

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 3
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[0].originalSourceFullPath | Should -Be (Join-Path $originalSourceFolder "folder/File1.txt")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File1.txt")
        $fullFilePaths[0].type | Should -Be "text"

        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt") # File3.txt doesn't exist in original source folder, so it should still point to the source folder
        $fullFilePaths[1].originalSourceFullPath | Should -Be $null
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File3.txt")
        $fullFilePaths[1].type | Should -Be "text"

        $fullFilePaths[2].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File4.md") # File4.md doesn't exist in original source folder, so it should still point to the source folder
        $fullFilePaths[2].originalSourceFullPath | Should -Be $null
        $fullFilePaths[2].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File4.md")
        $fullFilePaths[2].type | Should -Be "markdown"
    }

    It 'ResolveFilePaths populates the originalSourceFullPath property only if the origin is not a custom template' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $PSScriptRoot $destinationFolder
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt"; "destinationFolder" = "newFolder"; "destinationName" = ''; "origin" = "custom template"; }
            @{ "sourceFolder" = "folder"; "filter" = "*.log"; "destinationFolder" = "newFolder"; "destinationName" = ''; }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -originalSourceFolder $originalSourceFolder

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 3

        # First file has type containing "template", so originalSourceFullPath should be $null
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[0].originalSourceFullPath | Should -Be $null
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File1.txt")

        # Second file has is not present in original source folder, so originalSourceFullPath should be $null
        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt")
        $fullFilePaths[1].originalSourceFullPath | Should -Be $null
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File3.txt")

        # Third file has type not containing "template", so originalSourceFullPath should be populated
        $fullFilePaths[2].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File2.log")
        $fullFilePaths[2].originalSourceFullPath | Should -Be (Join-Path $originalSourceFolder "folder/File2.log")
        $fullFilePaths[2].destinationFullPath | Should -Be (Join-Path $destinationFolder "newFolder/File2.log")
    }

    It 'ResolveFilePaths with a single project' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $PSScriptRoot $destinationFolder
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt"; type = "text"; perProject = $true }
            @{ "sourceFolder" = "folder"; "filter" = "*.md"; type = "markdown"; }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @("SomeProject")

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 3

        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "SomeProject/folder/File1.txt")
        $fullFilePaths[0].type | Should -Be "text"

        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt")
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "SomeProject/folder/File3.txt")
        $fullFilePaths[1].type | Should -Be "text"

        $fullFilePaths[2].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File4.md")
        $fullFilePaths[2].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File4.md")
        $fullFilePaths[2].type | Should -Be "markdown"
    }

    It 'ResolveFilePaths with multiple projects' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $PSScriptRoot $destinationFolder
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt"; type = "text"; perProject = $true }
            @{ "sourceFolder" = "folder"; "filter" = "*.md"; type = "markdown"; }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @("ProjectA", "ProjectB")

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 5

        # ProjectA files: File1.txt
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectA/folder/File1.txt")
        $fullFilePaths[0].type | Should -Be "text"

        # ProjectB files: File1.txt
        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectB/folder/File1.txt")
        $fullFilePaths[1].type | Should -Be "text"

        # ProjectA files: File3.txt
        $fullFilePaths[2].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt")
        $fullFilePaths[2].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectA/folder/File3.txt")
        $fullFilePaths[2].type | Should -Be "text"

        # ProjectB files: File3.txt
        $fullFilePaths[3].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt")
        $fullFilePaths[3].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectB/folder/File3.txt")
        $fullFilePaths[3].type | Should -Be "text"

        # Non-per-project file
        $fullFilePaths[4].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File4.md")
        $fullFilePaths[4].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File4.md")
        $fullFilePaths[4].type | Should -Be "markdown"
    }

    It 'ResolveFilePaths treats brackets in file sourceFolder literally' {
        $bracketFolder = Join-Path $sourceFolder 'folder[1]'
        $bracketFile = Join-Path $bracketFolder 'File.txt'
        $destinationFolder = Join-Path $rootFolder 'destinationFolder'
        try {
            New-Item -Path $bracketFolder -ItemType Directory -Force | Out-Null
            Set-Content -LiteralPath $bracketFile -Value 'literal folder'

            $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -destinationFolder $destinationFolder -files @(@{ sourceFolder = 'folder[1]'; filter = '*.txt' }))

            $fullFilePaths.Count | Should -Be 1
            $fullFilePaths[0].sourceFullPath | Should -Be $bracketFile
            $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder 'folder[1]/File.txt')
        }
        finally {
            Remove-Item -LiteralPath $bracketFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'ResolveFilePaths skips source files lexically escaping outside the source folder' {
        $externalFolder = Join-Path $PSScriptRoot "external"
        $externalFile = Join-Path $externalFolder "outside.txt"
        $destinationFolder = Join-Path $rootFolder 'destinationFolder'
        try {
            New-Item -Path $externalFolder -ItemType Directory -Force | Out-Null
            Set-Content -Path $externalFile -Value "outside"

            $files = @(
                @{ "sourceFolder" = "../external"; "filter" = "*.txt" }
            )

            # Intentionally call ResolveFilePaths with the real sourceFolder (so external file should not be included)
            $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

            # Ensure none of the returned sourceFullPath entries point to the external file
            $fullFilePaths | ForEach-Object { $_.sourceFullPath | Should -Not -Be $externalFile }
        }
        finally {
            Remove-Item -Path $externalFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'ResolveFilePaths skips source files lexically escaping into a folder whose name starts with source folder name' {
        $externalFolder = "${sourceFolder}-external"
        $externalFile = Join-Path $externalFolder "outside.txt"
        $destinationFolder = Join-Path $rootFolder 'destinationFolder'

        try {
            New-Item -Path $externalFolder -ItemType Directory -Force | Out-Null
            Set-Content -Path $externalFile -Value "outside"

            $files = @(
                @{ "sourceFolder" = "../sourceFolder-external"; "filter" = "*.txt" }
            )

            $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

            # The file in the prefix-colliding folder must NOT be included
            $fullFilePaths | ForEach-Object { $_.sourceFullPath | Should -Not -BeLike "${externalFolder}*" }
        }
        finally {
            Remove-Item -Path $externalFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'ResolveFilePaths skips source files when its original source file lexically escapes the original source folder' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $escapedOriginalSourceFile = Resolve-PathLexically -Path (Join-Path $originalSourceFolder "folder/File1.txt")

        # Test-PathLexicallyContained already guarantees this can't happen through legitimate inputs (both sides are
        # always resolved consistently), so force just this one call to fail to exercise the defensive "else" branch.
        $realTestPathLexicallyContained = (Get-Item function:Test-PathLexicallyContained).ScriptBlock
        Mock Test-PathLexicallyContained {
            if ($Path -eq $escapedOriginalSourceFile -and $RootFolder -eq $originalSourceFolder) {
                return $false
            }
            & $realTestPathLexicallyContained -Path $Path -RootFolder $RootFolder
        }
        Mock OutputWarning {}

        $files = @(@{ "sourceFolder" = "folder"; "filter" = "File1.txt" })
        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -originalSourceFolder $originalSourceFolder)

        # The file must be skipped entirely, not merely left with originalSourceFullPath = $null
        $fullFilePaths | Where-Object { $_.sourceFullPath -eq (Join-Path $sourceFolder "folder/File1.txt") } | Should -BeNullOrEmpty
        Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*is not under the original source folder*" }
    }

    It 'ResolveFilePaths skips source files lexically escaping to folder that differs only by case on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $externalFolder = Join-Path $rootFolder 'SOURCEFOLDER'
        $externalFile = Join-Path $externalFolder 'outside.txt'
        $destinationFolder = Join-Path $rootFolder 'destinationFolder'

        try {
            New-Item -Path $externalFolder -ItemType Directory -Force | Out-Null
            Set-Content -Path $externalFile -Value 'outside'

            $files = @(
                @{ 'sourceFolder' = '../SOURCEFOLDER'; 'filter' = '*.txt' }
            )

            $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

            $fullFilePaths | Should -BeNullOrEmpty
        }
        finally {
            Remove-Item -Path $externalFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'ResolveFilePaths skips destinations lexically escaping to folder that differs only by case on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $destinationFolder = Join-Path $rootFolder 'destinationFolder'
        $files = @(
            @{ 'sourceFolder' = 'folder'; 'filter' = 'File1.txt'; 'destinationFolder' = 'folder'; 'destinationName' = '../FOLDER/outside.txt' }
        )
        Mock OutputWarning {}

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

        $fullFilePaths | Should -BeNullOrEmpty
        Should -Invoke OutputWarning -Times 1
    }

    It 'ResolveFilePaths skips per-project destinations lexically escaping to folder that differs only by case on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $destinationFolder = Join-Path $rootFolder 'destinationFolder'
        $files = @(
            @{ 'sourceFolder' = 'folder'; 'filter' = 'File1.txt'; 'destinationFolder' = ''; 'destinationName' = '../PROJECT/outside.txt'; 'perProject' = $true }
        )
        Mock OutputWarning {}

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @('project'))

        $fullFilePaths | Should -BeNullOrEmpty
        Should -Invoke OutputWarning -Times 1
    }

    It 'ResolveFilePaths returns empty when no files match filter' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $rootFolder $destinationFolder

        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.doesnotexist"; "destinationFolder" = "newFolder" }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

        # No matching files should be returned
        $fullFilePaths | Should -BeNullOrEmpty
    }

    It 'ResolveFilePaths with perProject true and empty projects returns no per-project entries' {
        $destinationFolder = "destinationFolder"
        $destinationFolder = Join-Path $PSScriptRoot $destinationFolder

        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt"; type = "text"; perProject = $true }
        )

        # Intentionally pass an empty projects array
        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @()

        # Behavior: when projects is empty, no per-project entries should be created
        $fullFilePaths | Should -BeNullOrEmpty
    }

    It 'ResolveFilePaths returns empty array when files parameter is null or empty' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"

        # Explicitly pass $null and @() to verify both code paths behave the same
        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $null -destinationFolder $destinationFolder
        $fullFilePaths | Should -BeNullOrEmpty

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files @() -destinationFolder $destinationFolder
        $fullFilePaths | Should -BeNullOrEmpty
    }

    It 'ResolveFilePaths defaults destination folder when none is provided' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt" }
        )

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 1
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File1.txt")
    }

    It 'ResolveFilePaths retains duplicate destination candidates' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt" }
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; "destinationFolder" = "folder" }
        )

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 2
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File1.txt")
        $fullFilePaths[1].destinationFullPath | Should -Be $fullFilePaths[0].destinationFullPath
    }

    It 'ResolveFilePaths normalizes dot segments in project path for per-project files' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; perProject = $true; "destinationFolder" = "custom" }
        )

        $projects = @('.', 'ProjectAlpha', './ProjectAlpha', 'ProjectAlpha/./')
        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects $projects

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 4
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "custom/File1.txt")
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectAlpha/custom/File1.txt")
        $fullFilePaths[2].destinationFullPath | Should -Be $fullFilePaths[1].destinationFullPath
        $fullFilePaths[3].destinationFullPath | Should -Be $fullFilePaths[1].destinationFullPath
    }

    It 'ResolveFilePaths handles sourceFolder with trailing slashes' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder/"; "filter" = "File1.txt" }
            @{ "sourceFolder" = "folder\"; "filter" = "File2.log" }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 2
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File2.log")
    }

    It 'ResolveFilePaths handles deeply nested folder structures' {
        # Create a deeply nested folder structure
        $deepFolder = Join-Path $sourceFolder "level1/level2/level3"
        New-Item -Path $deepFolder -ItemType Directory -Force | Out-Null
        $deepFile = Join-Path $deepFolder "deep.txt"
        Set-Content -Path $deepFile -Value "deep file"

        try {
            $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
            $files = @(
                @{ "sourceFolder" = "level1/level2/level3"; "filter" = "deep.txt"; "destinationFolder" = "output" }
            )

            $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

            $fullFilePaths | Should -Not -BeNullOrEmpty
            $fullFilePaths.Count | Should -Be 1
            $fullFilePaths[0].sourceFullPath | Should -Be $deepFile
            $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "output/deep.txt")
        }
        finally {
            if (Test-Path $deepFile) { Remove-Item -Path $deepFile -Force }
            if (Test-Path (Join-Path $sourceFolder "level1")) { Remove-Item -Path (Join-Path $sourceFolder "level1") -Recurse -Force }
        }
    }

    It 'ResolveFilePaths handles mixed perProject true and false in same call' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; perProject = $true }
            @{ "sourceFolder" = "folder"; "filter" = "File2.log"; perProject = $false }
            @{ "sourceFolder" = "folder"; "filter" = "File3.txt"; perProject = $true }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @("ProjectA")

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 3

        # File1.txt is per-project
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectA/folder/File1.txt")

        # File2.log is not per-project
        $fullFilePaths[1].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File2.log")

        # File3.txt is per-project
        $fullFilePaths[2].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectA/folder/File3.txt")
    }

    It 'ResolveFilePaths handles files with no extension' {
        $noExtFile = Join-Path $sourceFolder "folder/README"
        Set-Content -Path $noExtFile -Value "readme content"

        try {
            $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
            $files = @(
                @{ "sourceFolder" = "folder"; "filter" = "README" }
            )

            $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

            $fullFilePaths | Should -Not -BeNullOrEmpty
            $fullFilePaths.Count | Should -Be 1
            $fullFilePaths[0].sourceFullPath | Should -Be $noExtFile
            $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/README")
        }
        finally {
            if (Test-Path $noExtFile) { Remove-Item -Path $noExtFile -Force }
        }
    }

    It 'ResolveFilePaths handles special characters in filenames' {
        $specialFile = Join-Path $sourceFolder "folder/File-With-Dashes_And_Underscores.txt"
        Set-Content -Path $specialFile -Value "special chars"

        try {
            $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
            $files = @(
                @{ "sourceFolder" = "folder"; "filter" = "File-With-Dashes_And_Underscores.txt" }
            )

            $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

            $fullFilePaths | Should -Not -BeNullOrEmpty
            $fullFilePaths.Count | Should -Be 1
            $fullFilePaths[0].sourceFullPath | Should -Be $specialFile
            $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "folder/File-With-Dashes_And_Underscores.txt")
        }
        finally {
            if (Test-Path $specialFile) { Remove-Item -Path $specialFile -Force }
        }
    }

    It 'ResolveFilePaths handles wildcard filters correctly' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File*.txt" }
        )

        $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 2
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File1.txt")
        $fullFilePaths[1].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File3.txt")
    }

    It 'ResolveFilePaths with perProject retains duplicate destination candidates' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; perProject = $true }
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; perProject = $true; "destinationFolder" = "folder" }
        )

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -projects @("ProjectA"))

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $fullFilePaths.Count | Should -Be 2
        $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "ProjectA/folder/File1.txt")
        $fullFilePaths[1].destinationFullPath | Should -Be $fullFilePaths[0].destinationFullPath
    }

    It 'ResolveFilePaths handles empty sourceFolder value' {
        # Create a file in the root of the sourceFolder
        $rootFile = Join-Path $sourceFolder "RootFile.txt"
        Set-Content -Path $rootFile -Value "root file content"

        try {
            $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
            $files = @(
                @{ "sourceFolder" = ""; "filter" = "RootFile.txt" }
            )

            $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

            $fullFilePaths | Should -Not -BeNullOrEmpty
            $fullFilePaths.Count | Should -Be 1
            $fullFilePaths[0].sourceFullPath | Should -Be $rootFile
            $fullFilePaths[0].destinationFullPath | Should -Be (Join-Path $destinationFolder "RootFile.txt")
        }
        finally {
            if (Test-Path $rootFile) { Remove-Item -Path $rootFile -Force }
        }
    }

    It 'ResolveFilePaths handles multiple filters matching same file' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "*.txt" }
            @{ "sourceFolder" = "folder"; "filter" = "File1.*" }
        )

        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

        $fullFilePaths | Should -Not -BeNullOrEmpty
        $file1Matches = @($fullFilePaths | Where-Object { $_.sourceFullPath -eq (Join-Path $sourceFolder "folder/File1.txt") })
        $file1Matches.Count | Should -Be 2
    }

    It 'ResolveFilePaths correctly resolves originalSourceFullPath only when file exists in original folder' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"

        # Create an additional file only in the source folder (not in original)
        $onlyInSourceFile = Join-Path $sourceFolder "folder/OnlyInSource.txt"
        Set-Content -Path $onlyInSourceFile -Value "only in source"

        try {
            $files = @(
                @{ "sourceFolder" = "folder"; "filter" = "*.txt" }
                @{ "sourceFolder" = "folder"; "filter" = "*.log" }
            )

            $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder -originalSourceFolder $originalSourceFolder

            # Files that exist in original source should have originalSourceFullPath set
            $file1 = $fullFilePaths | Where-Object { $_.sourceFullPath -eq (Join-Path $sourceFolder "folder/File1.txt") }
            $file1.originalSourceFullPath | Should -Be (Join-Path $originalSourceFolder "folder/File1.txt")

            $file2 = $fullFilePaths | Where-Object { $_.sourceFullPath -eq (Join-Path $sourceFolder "folder/File2.log") }
            $file2.originalSourceFullPath | Should -Be (Join-Path $originalSourceFolder "folder/File2.log")

            # Files that don't exist in original source should have originalSourceFullPath as $null
            $fileOnlyInSource = $fullFilePaths | Where-Object { $_.sourceFullPath -eq $onlyInSourceFile }
            $fileOnlyInSource | Should -Not -BeNullOrEmpty
            $fileOnlyInSource.originalSourceFullPath | Should -Be $null
        }
        finally {
            if (Test-Path $onlyInSourceFile) { Remove-Item -Path $onlyInSourceFile -Force }
        }
    }

    It 'ResolveFilePaths resolves original paths containing wildcard characters literally' {
        $destinationFolder = Join-Path $PSScriptRoot 'destinationFolder'
        $sourceFile = Join-Path $sourceFolder 'folder/File[1].ps1'
        $originalSourceFile = Join-Path $originalSourceFolder 'folder/File[1].ps1'
        Set-Content -LiteralPath $sourceFile -Value '# source file'
        Set-Content -LiteralPath $originalSourceFile -Value '# original source file'
        $currentLocation = Get-Location

        try {
            $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files @(@{ sourceFolder = 'folder'; filter = '*.ps1' }) -destinationFolder $destinationFolder -originalSourceFolder $originalSourceFolder)
            $resolvedFile = @($fullFilePaths | Where-Object { $_.sourceFullPath -eq $sourceFile })

            $resolvedFile.Count | Should -Be 1
            $resolvedFile[0].originalSourceFullPath | Should -Be $originalSourceFile
            (Get-Location).Path | Should -Be $currentLocation.Path
        }
        finally {
            Remove-Item -LiteralPath $sourceFile -Force
            Remove-Item -LiteralPath $originalSourceFile -Force
        }
    }

    It 'ResolveFilePaths with origin custom template and no originalSourceFolder skips files' {
        $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
        $files = @(
            @{ "sourceFolder" = "folder"; "filter" = "File1.txt"; "origin" = "custom template" }
            @{ "sourceFolder" = "folder"; "filter" = "File2.log" }
        )

        # Don't pass originalSourceFolder - custom template files should be skipped
        $fullFilePaths = @(ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder)

        $fullFilePaths | Should -Not -BeNullOrEmpty
        # Only File2.log should be included
        $fullFilePaths.Count | Should -Be 1
        $fullFilePaths[0].sourceFullPath | Should -Be (Join-Path $sourceFolder "folder/File2.log")
    }

    It 'ResolveFilePaths handles case-insensitive filter matching' {
        # Create files with different case
        $upperFile = Join-Path $sourceFolder "folder/UPPER.TXT"
        $lowerFile = Join-Path $sourceFolder "folder/lower.txt"
        Set-Content -Path $upperFile -Value "upper"
        Set-Content -Path $lowerFile -Value "lower"

        try {
            $destinationFolder = Join-Path $PSScriptRoot "destinationFolder"
            $files = @(
                @{ "sourceFolder" = "folder"; "filter" = "*.txt" }
            )

            $fullFilePaths = ResolveFilePaths -sourceFolder $sourceFolder -files $files -destinationFolder $destinationFolder

            $fullFilePaths | Should -Not -BeNullOrEmpty
            $upperMatch = $fullFilePaths | Where-Object { $_.sourceFullPath -ceq $upperFile }
            $lowerMatch = $fullFilePaths | Where-Object { $_.sourceFullPath -ceq $lowerFile }
            $upperMatch | Should -Not -BeNullOrEmpty
            $lowerMatch | Should -Not -BeNullOrEmpty
        }
        finally {
            if (Test-Path $upperFile) { Remove-Item -Path $upperFile -Force }
            if (Test-Path $lowerFile) { Remove-Item -Path $lowerFile -Force }
        }
    }
}

Describe "Resolve-PathLexically" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        $rootFolder = Join-Path $PSScriptRoot "resolvePathLexicallyTests"
        New-Item -Path $rootFolder -ItemType Directory -Force | Out-Null
    }

    AfterAll {
        Remove-Item -Path $rootFolder -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Resolve-PathLexically returns an already-rooted path unchanged' {
        $path = Join-Path $rootFolder "folder/file.txt"
        Resolve-PathLexically -Path $path | Should -Be ([System.IO.Path]::GetFullPath($path))
    }

    It 'Resolve-PathLexically resolves ".." and "." segments in a rooted path' {
        $path = Join-Path $rootFolder "folder/../folder2/./file.txt"
        Resolve-PathLexically -Path $path | Should -Be (Join-Path $rootFolder "folder2/file.txt")
    }

    It 'Resolve-PathLexically resolves a relative path against the current location' {
        Push-Location -Path $rootFolder
        try {
            Resolve-PathLexically -Path "sub/file.txt" | Should -Be (Join-Path $rootFolder "sub/file.txt")
        }
        finally {
            Pop-Location
        }
    }

    It 'Resolve-PathLexically with -AsDirectory ensures a trailing directory separator' {
        $path = Join-Path $rootFolder "folder"
        Resolve-PathLexically -Path $path -AsDirectory | Should -Be (Join-Path ([System.IO.Path]::GetFullPath($path)) '')
    }

    It 'Resolve-PathLexically with -AsDirectory does not duplicate an existing trailing directory separator' {
        $path = Join-Path (Join-Path $rootFolder "folder") ''
        Resolve-PathLexically -Path $path -AsDirectory | Should -Be $path
    }

    It 'Resolve-PathLexically without -AsDirectory does not add a trailing directory separator' {
        $path = Join-Path $rootFolder "folder"
        Resolve-PathLexically -Path $path | Should -Be ([System.IO.Path]::GetFullPath($path))
    }
}

Describe "Test-PathLexicallyContained" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        $rootFolder = Join-Path $PSScriptRoot "lexicallyContainedTests"
        $externalFolder = Join-Path $PSScriptRoot "lexicallyContainedTestsExternal"
        New-Item -Path $rootFolder -ItemType Directory -Force | Out-Null
        New-Item -Path $externalFolder -ItemType Directory -Force | Out-Null
    }

    AfterAll {
        Remove-Item -Path $rootFolder, $externalFolder -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Test-PathLexicallyContained returns true for a path lexically inside the root folder' {
        $path = Join-Path $rootFolder "folder/file.txt"
        Test-PathLexicallyContained -Path $path -RootFolder $rootFolder | Should -Be $true
    }

    It 'Test-PathLexicallyContained returns false for a path lexically outside the root folder' {
        $path = Join-Path $externalFolder "file.txt"
        Test-PathLexicallyContained -Path $path -RootFolder $rootFolder | Should -Be $false
    }

    It 'Test-PathLexicallyContained returns true for a path that stays inside the root folder after resolving ".." segments' {
        $path = Join-Path $rootFolder "folder/../folder2/file.txt"
        Test-PathLexicallyContained -Path $path -RootFolder $rootFolder | Should -Be $true
    }

    It 'Test-PathLexicallyContained returns false for a path that escapes the root folder via ".." segments' {
        $path = Join-Path $rootFolder "folder/../../outside.txt"
        Test-PathLexicallyContained -Path $path -RootFolder $rootFolder | Should -Be $false
    }

    It 'Test-PathLexicallyContained returns true for a path with "." segments that stays inside the root folder' {
        $path = Join-Path $rootFolder "./folder/./file.txt"
        Test-PathLexicallyContained -Path $path -RootFolder $rootFolder | Should -Be $true
    }

    It 'Test-PathLexicallyContained returns true when Path equals RootFolder exactly' {
        Test-PathLexicallyContained -Path $rootFolder -RootFolder $rootFolder | Should -Be $true
    }

    It 'Test-PathLexicallyContained returns true when Path equals RootFolder with a trailing separator on either side' {
        $rootFolderWithSlash = Join-Path $rootFolder ''
        Test-PathLexicallyContained -Path $rootFolder -RootFolder $rootFolderWithSlash | Should -Be $true
        Test-PathLexicallyContained -Path $rootFolderWithSlash -RootFolder $rootFolder | Should -Be $true
    }

    It 'Test-PathLexicallyContained is case-insensitive on Windows' -Skip:(-not $script:isWindowsPlatform) {
        $path = Join-Path $rootFolder "FOLDER/file.txt"
        Test-PathLexicallyContained -Path $path -RootFolder (Join-Path $rootFolder "folder") | Should -Be $true
    }

    It 'Test-PathLexicallyContained is case-sensitive on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $path = Join-Path $rootFolder "FOLDER/file.txt"
        Test-PathLexicallyContained -Path $path -RootFolder (Join-Path $rootFolder "folder") | Should -Be $false
    }
}

Describe "Resolve-PathPhysically" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        $rootFolder = Join-Path $PSScriptRoot "resolvePhysicalPathTests"
        $externalFolder = Join-Path $PSScriptRoot "resolvePhysicalPathTestsExternal"
        New-Item -Path $rootFolder -ItemType Directory -Force | Out-Null
        New-Item -Path $externalFolder -ItemType Directory -Force | Out-Null
    }

    AfterAll {
        Remove-Item -Path $rootFolder, $externalFolder -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Resolve-PathPhysically returns the canonicalized path when there are no reparse points' {
        $path = Join-Path $rootFolder "folder/file.txt"
        Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be ([System.IO.Path]::GetFullPath($path))
    }

    It 'Resolve-PathPhysically fails closed when a path segment cannot be inspected' {
        $blockedPath = Join-Path $rootFolder 'blocked'
        $path = Join-Path $blockedPath 'file.txt'
        Mock Get-Item { throw [System.UnauthorizedAccessException]::new('Access denied') } -ParameterFilter { $LiteralPath -eq $blockedPath }
        Mock OutputWarning {}

        Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be $null
        Test-PathPhysicallyEqual -Path $path -AnchorPaths @($rootFolder) | Should -Be $false
        Should -Invoke OutputWarning -Times 2 -ParameterFilter { $message -like '*unable to inspect*' }
    }

    It 'Resolve-PathPhysically returns a folder anchor unchanged when Path equals the anchor exactly' {
        $folder = Join-Path $rootFolder "exactFolderAnchor"
        New-Item -Path $folder -ItemType Directory -Force | Out-Null
        Resolve-PathPhysically -Path $folder -AnchorPaths @($folder) | Should -Be ([System.IO.Path]::GetFullPath($folder))
    }

    It 'Resolve-PathPhysically returns a file anchor unchanged when Path equals the anchor exactly' {
        $file = Join-Path $rootFolder "exactFileAnchor.txt"
        Resolve-PathPhysically -Path $file -AnchorPaths @($file) | Should -Be ([System.IO.Path]::GetFullPath($file))
    }

    It 'Resolve-PathPhysically resolves a relative Path against the current location' {
        $subFolder = Join-Path $rootFolder "relativePathInput"
        New-Item -Path $subFolder -ItemType Directory -Force | Out-Null
        Push-Location -Path $subFolder
        try {
            Resolve-PathPhysically -Path "file.txt" | Should -Be (Join-Path $subFolder "file.txt")
        }
        finally {
            Pop-Location
            Remove-Item -Path $subFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a single symlink to its real target' -Skip:(-not $script:hasSymlinkCapability) {
        $realTargetFolder = Join-Path $rootFolder "singleSymRealTarget"
        $linkedFolder = Join-Path $rootFolder "singleSymLink"
        $path = Join-Path $linkedFolder "file.txt"
        try {
            New-Item -Path $realTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $linkedFolder -Target $realTargetFolder -Force | Out-Null

            $resolved = Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder)

            $resolved | Should -Be (Join-Path $realTargetFolder "file.txt")
            $resolved | Should -Not -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Remove-Item -Path $linkedFolder -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a single junction to its real target' -Skip:(-not $script:isWindowsPlatform) {
        $realTargetFolder = Join-Path $rootFolder "singleJctRealTarget"
        $linkedFolder = Join-Path $rootFolder "singleJctLink"
        $path = Join-Path $linkedFolder "file.txt"
        try {
            New-Item -Path $realTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $linkedFolder -Target $realTargetFolder -Force | Out-Null

            $resolved = Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder)

            $resolved | Should -Be (Join-Path $realTargetFolder "file.txt")
            $resolved | Should -Not -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Remove-Item -Path $linkedFolder -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a single relative file symlink to its real target' -Skip:(-not $script:hasSymlinkCapability) {
        $targetFile = Join-Path $rootFolder 'relativeFileTarget.txt'
        $linkedFile = Join-Path $rootFolder 'relativeFileLink.txt'
        try {
            Set-Content -LiteralPath $targetFile -Value 'target content'
            Push-Location $rootFolder
            try {
                New-Item -ItemType SymbolicLink -Path $linkedFile -Target 'relativeFileTarget.txt' -Force | Out-Null
            }
            finally {
                Pop-Location
            }

            Resolve-PathPhysically -Path $linkedFile -AnchorPaths @($rootFolder) | Should -Be $targetFile
            Test-PathPhysicallyEqual -Path $linkedFile -AnchorPaths @($rootFolder) | Should -Be $false
        }
        finally {
            Remove-Item -LiteralPath $linkedFile -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $targetFile -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a single relative folder symlink to its real target' -Skip:(-not $script:hasSymlinkCapability) {
        $realTargetFolder = Join-Path $rootFolder 'relativeFolderTarget'
        $linkedFolder = Join-Path $rootFolder 'relativeFolderLink'
        $path = Join-Path $linkedFolder 'file.txt'
        try {
            New-Item -Path $realTargetFolder -ItemType Directory -Force | Out-Null
            Push-Location $rootFolder
            try {
                New-Item -ItemType SymbolicLink -Path $linkedFolder -Target 'relativeFolderTarget' -Force | Out-Null
            }
            finally {
                Pop-Location
            }

            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be (Join-Path $realTargetFolder 'file.txt')
        }
        finally {
            Remove-Item -LiteralPath $linkedFolder -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $realTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a chain of two symlinks (link1 -> link2 -> real folder) to its real target' -Skip:(-not $script:hasSymlinkCapability) {
        $realFolder = Join-Path $rootFolder "chainSymRealTarget"
        $link2 = Join-Path $rootFolder "chainSymLink2"
        $link1 = Join-Path $rootFolder "chainSymLink1"
        $path = Join-Path $link1 "file.txt"
        try {
            New-Item -Path $realFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $link2 -Target $realFolder -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $link1 -Target $link2 -Force | Out-Null

            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be (Join-Path $realFolder "file.txt")
        }
        finally {
            Remove-Item -Path $link1 -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $link2 -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a chain of two junctions (link1 -> link2 -> real folder) to its real target' -Skip:(-not $script:isWindowsPlatform) {
        $realFolder = Join-Path $rootFolder "chainJctRealTarget"
        $link2 = Join-Path $rootFolder "chainJctLink2"
        $link1 = Join-Path $rootFolder "chainJctLink1"
        $path = Join-Path $link1 "file.txt"
        try {
            New-Item -Path $realFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $link2 -Target $realFolder -Force | Out-Null
            New-Item -ItemType Junction -Path $link1 -Target $link2 -Force | Out-Null

            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be (Join-Path $realFolder "file.txt")
        }
        finally {
            Remove-Item -Path $link1 -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $link2 -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a dangling symlink to its real target without warning' -Skip:(-not $script:hasSymlinkCapability) {
        $danglingTarget = Join-Path $rootFolder "danglingSymTarget"
        $linkPath = Join-Path $rootFolder "danglingSymLink"
        try {
            New-Item -Path $danglingTarget -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $linkPath -Target $danglingTarget -Force | Out-Null
            Remove-Item -Path $danglingTarget -Force
            Mock OutputWarning {}

            Resolve-PathPhysically -Path $linkPath -AnchorPaths @($rootFolder) | Should -Be ([System.IO.Path]::GetFullPath($danglingTarget))
            Should -Invoke OutputWarning -Times 0
        }
        finally {
            Remove-Item -Path $linkPath -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $danglingTarget -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a dangling junction to its real target without warning' -Skip:(-not $script:isWindowsPlatform) {
        $danglingTarget = Join-Path $rootFolder "danglingJctTarget"
        $linkPath = Join-Path $rootFolder "danglingJctLink"
        try {
            New-Item -Path $danglingTarget -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $linkPath -Target $danglingTarget -Force | Out-Null
            Remove-Item -Path $danglingTarget -Force
            Mock OutputWarning {}

            Resolve-PathPhysically -Path $linkPath -AnchorPaths @($rootFolder) | Should -Be ([System.IO.Path]::GetFullPath($danglingTarget))
            Should -Invoke OutputWarning -Times 0
        }
        finally {
            Remove-Item -Path $linkPath -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $danglingTarget -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically returns $null and warns when a symlink chain cycles back on itself' -Skip:(-not $script:hasSymlinkCapability) {
        $linkA = Join-Path $rootFolder "cyclicLinkA"
        $linkB = Join-Path $rootFolder "cyclicLinkB"
        try {
            New-Item -Path $linkA -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $linkB -Target $linkA -Force | Out-Null
            Remove-Item -Path $linkA -Force
            New-Item -ItemType SymbolicLink -Path $linkA -Target $linkB -Force | Out-Null
            Mock OutputWarning {}

            Resolve-PathPhysically -Path $linkA -AnchorPaths @($rootFolder) | Should -Be $null
            Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*exceeded*hops*" }
        }
        finally {
            Remove-Item -Path $linkA -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $linkB -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically returns $null and warns when a junction chain cycles back on itself' -Skip:(-not $script:isWindowsPlatform) {
        $nodeA = Join-Path $rootFolder "cyclicJctNodeA"
        $nodeB = Join-Path $rootFolder "cyclicJctNodeB"
        try {
            New-Item -Path $nodeA -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $nodeB -Target $nodeA -Force | Out-Null
            Remove-Item -Path $nodeA -Force
            New-Item -ItemType Junction -Path $nodeA -Target $nodeB -Force | Out-Null
            Mock OutputWarning {}

            Resolve-PathPhysically -Path $nodeA -AnchorPaths @($rootFolder) | Should -Be $null
            Should -Invoke OutputWarning -Times 1 -ParameterFilter { $message -like "*exceeded*hops*" }
        }
        finally {
            Remove-Item -Path $nodeA -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $nodeB -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a symlink whose target path has a parent symlink (link1 -> link2/subdir/file.txt)' -Skip:(-not $script:hasSymlinkCapability) {
        $realFolder = Join-Path $rootFolder "nestedSymRealTarget"
        $parentLink = Join-Path $rootFolder "nestedSymParentLink"
        $outerLink = Join-Path $rootFolder "nestedSymOuterLink"
        $path = Join-Path $outerLink "file.txt"
        try {
            New-Item -Path (Join-Path $realFolder "subdir") -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $parentLink -Target $realFolder -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $outerLink -Target (Join-Path $parentLink "subdir") -Force | Out-Null

            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be (Join-Path $realFolder "subdir/file.txt")
        }
        finally {
            Remove-Item -Path $outerLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $parentLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically resolves a junction whose target path has a parent junction (link1 -> link2/subdir/file.txt)' -Skip:(-not $script:isWindowsPlatform) {
        $realFolder = Join-Path $rootFolder "nestedJctRealTarget"
        $parentLink = Join-Path $rootFolder "nestedJctParentLink"
        $outerLink = Join-Path $rootFolder "nestedJctOuterLink"
        $path = Join-Path $outerLink "file.txt"
        try {
            New-Item -Path (Join-Path $realFolder "subdir") -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $parentLink -Target $realFolder -Force | Out-Null
            New-Item -ItemType Junction -Path $outerLink -Target (Join-Path $parentLink "subdir") -Force | Out-Null

            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be (Join-Path $realFolder "subdir/file.txt")
        }
        finally {
            Remove-Item -Path $outerLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $parentLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically trusts a symlink when its own path is passed as an anchor folder, skipping resolution' -Skip:(-not $script:hasSymlinkCapability) {
        $externalTargetFolder = Join-Path $externalFolder "anchorTrustSymTarget"
        $trustedLink = Join-Path $rootFolder "anchorTrustSymLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            # Without the link in AnchorPaths, it is followed to its real (external) target
            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be (Join-Path $externalTargetFolder "file.txt")

            # When the link's own path is passed as an anchor, it is trusted and not followed
            Resolve-PathPhysically -Path $path -AnchorPaths @($trustedLink) | Should -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically trusts a junction when its own path is passed as an anchor folder, skipping resolution' -Skip:(-not $script:isWindowsPlatform) {
        $externalTargetFolder = Join-Path $externalFolder "anchorTrustJctTarget"
        $trustedLink = Join-Path $rootFolder "anchorTrustJctLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            # Without the link in AnchorPaths, it is followed to its real (external) target
            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder) | Should -Be (Join-Path $externalTargetFolder "file.txt")

            # When the link's own path is passed as an anchor, it is trusted and not followed
            Resolve-PathPhysically -Path $path -AnchorPaths @($trustedLink) | Should -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically trusts a symlink when its own path is passed as a relative anchor folder, skipping resolution' -Skip:(-not $script:hasSymlinkCapability) {
        $externalTargetFolder = Join-Path $externalFolder "anchorTrustSymTarget"
        $trustedLink = Join-Path $rootFolder "anchorTrustSymLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            Push-Location $rootFolder
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            # Without the link in AnchorPaths, it is followed to its real (external) target
            Resolve-PathPhysically -Path $path -AnchorPaths @(".") | Should -Be (Join-Path $externalTargetFolder "file.txt")

            # When the link's own path is passed as an anchor, it is trusted and not followed
            Resolve-PathPhysically -Path $path -AnchorPaths @(Split-Path $trustedLink -Leaf) | Should -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Pop-Location
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically trusts a junction when its own path is passed as a relative anchor folder, skipping resolution' -Skip:(-not $script:isWindowsPlatform) {
        $externalTargetFolder = Join-Path $externalFolder "anchorTrustJctTarget"
        $trustedLink = Join-Path $rootFolder "anchorTrustJctLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            Push-Location $rootFolder
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            # Without the link in AnchorPaths, it is followed to its real (external) target
            Resolve-PathPhysically -Path $path -AnchorPaths @(".") | Should -Be (Join-Path $externalTargetFolder "file.txt")

            # When the link's own path is passed as an anchor, it is trusted and not followed
            Resolve-PathPhysically -Path $path -AnchorPaths @(Split-Path $trustedLink -Leaf) | Should -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Pop-Location
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically picks the most specific of multiple anchors, trusting a symlink sitting at the deeper anchor' -Skip:(-not $script:hasSymlinkCapability) {
        $externalTargetFolder = Join-Path $externalFolder "multiAnchorSymTarget"
        $trustedLink = Join-Path $rootFolder "multiAnchorSymLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            # A broader anchor (rootFolder) alone would not bypass resolution, but the more specific
            # anchor (the link itself) is selected and trusted, even when both are supplied together
            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder, $trustedLink) | Should -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-PathPhysically picks the most specific of multiple anchors, trusting a junction sitting at the deeper anchor' -Skip:(-not $script:isWindowsPlatform) {
        $externalTargetFolder = Join-Path $externalFolder "multiAnchorJctTarget"
        $trustedLink = Join-Path $rootFolder "multiAnchorJctLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            # A broader anchor (rootFolder) alone would not bypass resolution, but the more specific
            # anchor (the link itself) is selected and trusted, even when both are supplied together
            Resolve-PathPhysically -Path $path -AnchorPaths @($rootFolder, $trustedLink) | Should -Be ([System.IO.Path]::GetFullPath($path))
        }
        finally {
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe "Assert-PathPhysicallyEqual" {
    BeforeAll {
        . (Join-Path $PSScriptRoot "../Actions/CheckForUpdates/CheckForUpdates.HelperFunctions.ps1")
    }

    It 'Accepts a verified path without producing output and forwards the path and anchors' {
        $expectedPath = Join-Path $TestDrive 'file.txt'
        $anchors = @($TestDrive, (Join-Path $TestDrive 'trusted'))
        Mock Test-PathPhysicallyEqual { return $true }

        @(Assert-PathPhysicallyEqual -Path $expectedPath -AnchorPaths $anchors -Context 'source file').Count | Should -Be 0

        Should -Invoke Test-PathPhysicallyEqual -Exactly -Times 1 -ParameterFilter {
            $Path -eq $expectedPath -and (Compare-Object $AnchorPaths $anchors | Measure-Object).Count -eq 0
        }
    }

    It 'Rejects an unsafe or unverifiable path with its context and path' {
        $expectedPath = Join-Path $TestDrive 'file.txt'
        Mock Test-PathPhysicallyEqual { return $false }

        { Assert-PathPhysicallyEqual -Path $expectedPath -Context 'original source file' } |
            Should -Throw -ExpectedMessage "Unsafe path blocked: original source file '$expectedPath' does not physically resolve to itself, or its physical location could not be verified. This may indicate a symlink/junction redirect."

        Should -Invoke Test-PathPhysicallyEqual -Exactly -Times 1 -ParameterFilter {
            $Path -eq $expectedPath -and $AnchorPaths.Count -eq 0
        }
    }
}

Describe "Test-PathPhysicallyEqual" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        $rootFolder = Join-Path $PSScriptRoot "physicallyEqualTests"
        $externalFolder = Join-Path $PSScriptRoot "physicallyEqualTestsExternal"
        New-Item -Path $rootFolder -ItemType Directory -Force | Out-Null
        New-Item -Path $externalFolder -ItemType Directory -Force | Out-Null
    }

    AfterAll {
        Remove-Item -Path $rootFolder, $externalFolder -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Test-PathPhysicallyEqual delegates to Resolve-PathPhysically and compares its result against the canonicalized path' {
        $path = Join-Path $rootFolder "delegationCheck/file.txt"

        Mock Resolve-PathPhysically { return $Path }
        Test-PathPhysicallyEqual -Path $path -AnchorPaths @($rootFolder) | Should -Be $true
        Should -Invoke Resolve-PathPhysically -Times 1 -ParameterFilter {
            $Path -eq ([System.IO.Path]::GetFullPath($path)) -and (Compare-Object $AnchorPaths @($rootFolder) | Measure-Object).Count -eq 0
        }

        Mock Resolve-PathPhysically { return (Join-Path $rootFolder "somewhereElse/file.txt") }
        Test-PathPhysicallyEqual -Path $path -AnchorPaths @($rootFolder) | Should -Be $false
    }

    It 'Test-PathPhysicallyEqual returns true when there are no reparse points' {
        $path = Join-Path $rootFolder "folder/file.txt"
        Test-PathPhysicallyEqual -Path $path -AnchorPaths @($rootFolder) | Should -Be $true
    }

    It 'Test-PathPhysicallyEqual returns true when the path does not exist yet' {
        $path = Join-Path $rootFolder "doesNotExist/file.txt"
        Test-PathPhysicallyEqual -Path $path -AnchorPaths @($rootFolder) | Should -Be $true
    }

    It 'Test-PathPhysicallyEqual returns false when a symlink redirects to a different real location' -Skip:(-not $script:hasSymlinkCapability) {
        $realTargetFolder = Join-Path $rootFolder "redirectSymTarget"
        $linkedFolder = Join-Path $rootFolder "redirectSymLink"
        $path = Join-Path $linkedFolder "file.txt"
        try {
            New-Item -Path $realTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $linkedFolder -Target $realTargetFolder -Force | Out-Null

            Test-PathPhysicallyEqual -Path $path -AnchorPaths @($rootFolder) | Should -Be $false
        }
        finally {
            Remove-Item -Path $linkedFolder -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Test-PathPhysicallyEqual returns false when a junction redirects to a different real location' -Skip:(-not $script:isWindowsPlatform) {
        $realTargetFolder = Join-Path $rootFolder "redirectJctTarget"
        $linkedFolder = Join-Path $rootFolder "redirectJctLink"
        $path = Join-Path $linkedFolder "file.txt"
        try {
            New-Item -Path $realTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $linkedFolder -Target $realTargetFolder -Force | Out-Null

            Test-PathPhysicallyEqual -Path $path -AnchorPaths @($rootFolder) | Should -Be $false
        }
        finally {
            Remove-Item -Path $linkedFolder -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $realTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Test-PathPhysicallyEqual returns true when the anchor folder is itself a symlink, bypassing resolution' -Skip:(-not $script:hasSymlinkCapability) {
        $externalTargetFolder = Join-Path $externalFolder "anchorTrustSymTarget"
        $trustedLink = Join-Path $rootFolder "anchorTrustSymLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            Test-PathPhysicallyEqual -Path $path -AnchorPaths @($trustedLink) | Should -Be $true
        }
        finally {
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Test-PathPhysicallyEqual returns true when the anchor folder is itself a junction, bypassing resolution' -Skip:(-not $script:isWindowsPlatform) {
        $externalTargetFolder = Join-Path $externalFolder "anchorTrustJctTarget"
        $trustedLink = Join-Path $rootFolder "anchorTrustJctLink"
        $path = Join-Path $trustedLink "file.txt"
        try {
            New-Item -Path $externalTargetFolder -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $trustedLink -Target $externalTargetFolder -Force | Out-Null

            Test-PathPhysicallyEqual -Path $path -AnchorPaths @($trustedLink) | Should -Be $true
        }
        finally {
            Remove-Item -Path $trustedLink -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $externalTargetFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe "ReplaceOwnerRepoAndBranch" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")
    }

    It "Replaces owner, repo, and branch in workflow content" {
        $srcContent = [ref]@"
jobs:
  build:
    uses: microsoft/AL-Go-Actions@main
"@
        $templateOwner = "contoso"
        $templateBranch = "dev"
        ReplaceOwnerRepoAndBranch -srcContent $srcContent -templateOwner $templateOwner -templateBranch $templateBranch
        $srcContent.Value | Should -Be @"
jobs:
  build:
    uses: contoso/AL-Go/Actions@dev
"@
    }

    It "Replaces the Copilot review action reference" {
        $srcContent = [ref]@"
steps:
  - uses: microsoft/AL-Go-Actions/ReviewAgent@main
"@

        ReplaceOwnerRepoAndBranch -srcContent $srcContent -templateOwner 'contoso' -templateBranch 'prototype/review'

        $srcContent.Value | Should -Be @"
steps:
  - uses: contoso/AL-Go/Actions/ReviewAgent@prototype/review
"@
    }
}

Describe "GetSrcFolder" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../Actions/CheckForUpdates/CheckForUpdates.HelperFunctions.ps1')
    }

    BeforeEach {
        $templateFolder = Join-Path $TestDrive 'download'
        $sourceFolder = Join-Path $templateFolder 'repo/Templates/Per Tenant Extension'
        New-Item -ItemType Directory -Path (Join-Path $sourceFolder '.github/workflows') -Force | Out-Null
    }

    AfterEach {
        Remove-Item -LiteralPath $templateFolder -Recurse -Force
    }

    It 'Returns the expected template source folder' {
        GetSrcFolder -repoType 'PTE' -templateUrl 'https://github.com/contoso/AL-Go@main' -templateFolder $templateFolder |
            Should -Be (Join-Path $sourceFolder '')
    }

}

Describe "IsDirectALGo" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")
    }
    It "Returns true for direct AL-Go repo URL" {
        IsDirectALGo -templateUrl "https://github.com/contoso/AL-Go@main" | Should -Be True
    }
    It "Returns false for non-direct AL-Go repo URL" {
        IsDirectALGo -templateUrl "https://github.com/contoso/OtherRepo@main" | Should -Be False
    }
}

Describe "GetFilesToUpdate (general files to update logic)" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        # Create template folder with test files
        $templateFolder = Join-Path $PSScriptRoot "template"
        New-Item -ItemType Directory -Path $templateFolder -Force | Out-Null

        New-Item -ItemType Directory -Path (Join-Path $templateFolder "subfolder") -Force | Out-Null

        $testPSFile = Join-Path $templateFolder "test.ps1"
        Set-Content -Path $testPSFile -Value "# test ps file"

        $testTxtFile = Join-Path $templateFolder "test.txt"
        Set-Content -Path $testTxtFile -Value "test txt file"

        $testTxtFile2 = Join-Path $templateFolder "test2.txt"
        Set-Content -Path $testTxtFile2 -Value "test txt file 2"

        $testSubfolderFile = Join-Path $templateFolder "subfolder/testsub.txt"
        Set-Content -Path $testSubfolderFile -Value "test subfolder txt file"

        $testSubfolderFile2 = Join-Path $templateFolder "subfolder/testsub2.txt"
        Set-Content -Path $testSubfolderFile2 -Value "test subfolder txt file 2"

        # Display the created files structure for template folder
        # .
        # ├── test.ps1
        # ├── test.txt
        # ├── test2.txt
        # └── subfolder
        #     ├── testsub.txt
        #     └── testsub2.txt

        $originalTemplateFolder = Join-Path $PSScriptRoot "originalTemplate"
        Copy-Item -Path $templateFolder -Destination $originalTemplateFolder -Recurse -Force | Out-Null

        $testOriginalTemplateTxtFile = Join-Path $originalTemplateFolder "test.original.txt"
        Set-Content -Path $testOriginalTemplateTxtFile -Value "test original template txt file"

        $testOriginalTemplatePSFile = Join-Path $originalTemplateFolder "test.original.ps1"
        Set-Content -Path $testOriginalTemplatePSFile -Value "# test original template ps file"

        # Display the created files structure for original template folder
        # .
        # ├── test.ps1
        # ├── test.txt
        # ├── test2.txt
        # ├── test.original.ps1
        # ├── test.original.txt
        # └── subfolder
        #     ├── testsub.txt
        #     └── testsub2.txt

        $baseFolder = Join-Path $PSScriptRoot "base"
        Copy-Item -Path $templateFolder -Destination $baseFolder -Recurse -Force | Out-Null

        $testBaseTxtFile = Join-Path $baseFolder "test.base.txt"
        Set-Content -Path $testBaseTxtFile -Value "test base txt file"

        $testBasePSFile = Join-Path $baseFolder "test.base.ps1"
        Set-Content -Path $testBasePSFile -Value "# test base ps file"

        $baseProject1Folder = Join-Path $baseFolder "project1"
        Copy-Item -Path $templateFolder -Destination $baseProject1Folder -Recurse -Force | Out-Null

        $baseProject2Folder = Join-Path $baseFolder "project2"
        Copy-Item -Path $templateFolder -Destination $baseProject2Folder -Recurse -Force | Out-Null

        Remove-Item -Path (Join-Path $baseFolder 'test2.txt') -Recurse -Force | Out-Null

        # Display the created files structure for base folder
        # .
        # ├── test.ps1
        # ├── test.txt
        # ├── test.base.ps1
        # ├── test.base.txt
        # ├── subfolder
        # │   ├── testsub.txt
        # │   └── testsub2.txt
        # ├── project1
        # │   ├── test.ps1
        # │   ├── test.txt
        # │   ├── test2.txt
        # │   └── subfolder
        # │       ├── testsub.txt
        # │       └── testsub2.txt
        # └── project2
        #     ├── test.ps1
        #     ├── test.txt
        #     ├── test2.txt
        #     └── subfolder
        #         ├── testsub.txt
        #         └── testsub2.txt
    }

    AfterAll {
        if (Test-Path $templateFolder) {
            Remove-Item -Path $templateFolder -Recurse -Force
        }
        if (Test-Path $originalTemplateFolder) {
            Remove-Item -Path $originalTemplateFolder -Recurse -Force
        }
        if (Test-Path $baseFolder) {
            Remove-Item -Path $baseFolder -Recurse -Force
        }
    }

    It "Returns the correct files to update with filters" {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.ps1" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].sourceFullPath | Should -Be $testPSFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.ps1')

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty

        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder
        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 2
        $filesToInclude[0].sourceFullPath | Should -Be $testTxtFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.txt')
        $filesToInclude[1].sourceFullPath | Should -Be $testTxtFile2
        $filesToInclude[1].destinationFullPath | Should -Be (Join-Path $baseFolder 'test2.txt')

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'Returns the correct files with destinationFolder' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt"; destinationFolder = "customFolder" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 2
        $filesToInclude[0].sourceFullPath | Should -Be $testTxtFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'customFolder/test.txt')
        $filesToInclude[1].sourceFullPath | Should -Be $testTxtFile2
        $filesToInclude[1].destinationFullPath | Should -Be (Join-Path $baseFolder 'customFolder/test2.txt')

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty

        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt"; destinationFolder = "customFolder" })
                filesToExclude = @(@{ filter = "test2.txt" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].sourceFullPath | Should -Be $testTxtFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'customFolder/test.txt')

        # One file to remove
        $filesToExclude | Should -Not -BeNullOrEmpty
        $filesToExclude.Count | Should -Be 1
        $filesToExclude[0].sourceFullPath | Should -Be $testTxtFile2
        $filesToExclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'customFolder/test2.txt')
    }

    It 'Returns the correct files with destinationName' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "test.ps1"; destinationName = "renamed.txt" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].sourceFullPath | Should -Be $testPSFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'renamed.txt')

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty

        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "test.ps1"; destinationFolder = 'dstPath'; destinationName = "renamed.txt" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].sourceFullPath | Should -Be $testPSFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'dstPath/renamed.txt')
    }

    It 'Return the correct files with types' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.ps1"; type = "script" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].sourceFullPath | Should -Be $testPSFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.ps1')
        $filesToInclude[0].type | Should -Be "script"

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty

        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt"; type = "text" })
                filesToExclude = @(@{ filter = "test.txt" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].sourceFullPath | Should -Be $testTxtFile2
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test2.txt')
        $filesToInclude[0].type | Should -Be "text"

        # One file to remove
        $filesToExclude | Should -Not -BeNullOrEmpty
        $filesToExclude.Count | Should -Be 1
        $filesToExclude[0].sourceFullPath | Should -Be $testTxtFile
        $filesToExclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.txt')
    }

    It 'Return the correct files when unusedALGoSystemFiles specifies <unusedFileName>' -TestCases @(
        @{ unusedFileName = 'test.ps1' }
        @{ unusedFileName = 'TEST.PS1' }
    ) {
        Param($unusedFileName)

        $settings = @{
            type                  = "nonPTE"
            unusedALGoSystemFiles = @($unusedFileName)
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 2
        $filesToInclude[0].sourceFullPath | Should -Be $testTxtFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.txt')
        $filesToInclude[1].sourceFullPath | Should -Be $testTxtFile2
        $filesToInclude[1].destinationFullPath | Should -Be (Join-Path $baseFolder 'test2.txt')

        # One file to remove
        $filesToExclude | Should -Not -BeNullOrEmpty
        $filesToExclude.Count | Should -Be 1
        $filesToExclude[0].sourceFullPath | Should -Be $testPSFile
        $filesToExclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.ps1')
    }

    It 'GetFilesToUpdate with perProject true and empty projects returns no per-project entries' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt"; type = "text"; perProject = $true })
                filesToExclude = @()
            }
        }

        # Pass empty projects array
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder -projects @()

        # Behavior: when projects is empty, no per-project entries should be created
        $filesToInclude | Should -BeNullOrEmpty
        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'GetFilesToUpdate ignores filesToExclude patterns that do not match any file' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt" })
                filesToExclude = @(@{ filter = "no-match-*.none" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        # All txt files should be included, no files to exclude
        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 2
        $filesToInclude[0].sourceFullPath | Should -Be $testTxtFile
        $filesToInclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.txt')
        $filesToInclude[1].sourceFullPath | Should -Be $testTxtFile2
        $filesToInclude[1].destinationFullPath | Should -Be (Join-Path $baseFolder 'test2.txt')

        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'GetFilesToUpdate duplicates per-project includes for each project including the repository root' {
        $perProjectFile = Join-Path $templateFolder "perProjectFile.algo"
        Set-Content -Path $perProjectFile -Value "per project"

        try {
            $settings = @{
                type                  = "NotPTE"
                unusedALGoSystemFiles = @()
                customALGoFiles       = @{
                    filesToInclude = @(@{ filter = "perProjectFile.algo"; perProject = $true; destinationFolder = 'custom' })
                    filesToExclude = @()
                }
            }

            $projects = @('.', 'ProjectOne')
            $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder -projects $projects

            $filesToInclude | Should -Not -BeNullOrEmpty
            $filesToInclude.Count | Should -Be 2

            $rootDestination = Join-Path $baseFolder 'custom/perProjectFile.algo'
            $projectDestination = Join-Path $baseFolder 'ProjectOne/custom/perProjectFile.algo'

            $filesToInclude.destinationFullPath | Should -Contain $rootDestination
            $filesToInclude.destinationFullPath | Should -Contain $projectDestination

            $filesToExclude | Should -BeNullOrEmpty
        }
        finally {
            if (Test-Path $perProjectFile) {
                Remove-Item -Path $perProjectFile -Force
            }
        }
    }

    It 'GetFilesToUpdate adds custom template settings only when original template folder is provided' {
        $customTemplateFolder = Join-Path $PSScriptRoot "customTemplateFolder"
        $originalTemplateFolder = Join-Path $PSScriptRoot "originalTemplateFolder"

        New-Item -ItemType Directory -Path $customTemplateFolder -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $customTemplateFolder '.github') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $customTemplateFolder '.AL-Go') -Force | Out-Null
        Set-Content -Path (Join-Path $customTemplateFolder (Join-Path '.github' $RepoSettingsFileName)) -Value '{}' -Encoding UTF8
        Set-Content -Path (Join-Path $customTemplateFolder (Join-Path '.AL-Go' $ALGoSettingsFileName)) -Value '{}' -Encoding UTF8

        New-Item -ItemType Directory -Path $originalTemplateFolder -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $originalTemplateFolder '.github') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $originalTemplateFolder '.AL-Go') -Force | Out-Null
        Set-Content -Path (Join-Path $originalTemplateFolder (Join-Path '.github' $RepoSettingsFileName)) -Value '{"original":true}' -Encoding UTF8
        Set-Content -Path (Join-Path $originalTemplateFolder (Join-Path '.AL-Go' $ALGoSettingsFileName)) -Value '{"original":true}' -Encoding UTF8

        try {
            $settings = @{
                type                        = "PTE"
                powerPlatformSolutionFolder = ''
                unusedALGoSystemFiles       = @()
                customALGoFiles             = @{
                    filesToInclude = @()
                    filesToExclude = @()
                }
            }

            $projects = @('ProjectA')

            $filesWithoutOriginal, $excludesWithoutOriginal = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $customTemplateFolder -projects $projects

            $filesWithoutOriginal | Should -Not -BeNullOrEmpty

            $repoSettingsDestination = Join-Path $baseFolder (Join-Path '.github' $RepoSettingsFileName)
            $projectSettingsRelative = Join-Path 'ProjectA' '.AL-Go'
            $projectSettingsRelative = Join-Path $projectSettingsRelative $ALGoSettingsFileName
            $projectSettingsDestination = Join-Path $baseFolder $projectSettingsRelative

            $filesWithoutOriginal.destinationFullPath | Should -Contain $repoSettingsDestination
            $filesWithoutOriginal.destinationFullPath | Should -Contain $projectSettingsDestination
            $filesWithoutOriginal.destinationFullPath | Should -Not -Contain (Join-Path $baseFolder (Join-Path '.github' $CustomTemplateRepoSettingsFileName))
            $filesWithoutOriginal.destinationFullPath | Should -Not -Contain (Join-Path $baseFolder (Join-Path '.github' $CustomTemplateProjectSettingsFileName))

            $filesWithOriginal, $excludesWithOriginal = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $customTemplateFolder -originalTemplateFolder $originalTemplateFolder -projects $projects

            $filesWithOriginal | Should -Not -BeNullOrEmpty

            $filesWithOriginal.destinationFullPath | Should -Contain $repoSettingsDestination
            $filesWithOriginal.destinationFullPath | Should -Contain $projectSettingsDestination
            $filesWithOriginal.destinationFullPath | Should -Contain (Join-Path $baseFolder (Join-Path '.github' $CustomTemplateRepoSettingsFileName))
            $filesWithOriginal.destinationFullPath | Should -Contain (Join-Path $baseFolder (Join-Path '.github' $CustomTemplateProjectSettingsFileName))

            $excludesWithoutOriginal | Should -BeNullOrEmpty

            $excludesWithOriginal | Should -BeNullOrEmpty
        }
        finally {
            if (Test-Path $customTemplateFolder) {
                Remove-Item -Path $customTemplateFolder -Recurse -Force
            }
            if (Test-Path $originalTemplateFolder) {
                Remove-Item -Path $originalTemplateFolder -Recurse -Force
            }
        }
    }

    It 'GetFilesToUpdate excludes files that match both include and exclude patterns' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt" })
                filesToExclude = @(@{ filter = "test.txt" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        # test.txt should not be in filesToInclude
        $includedTestTxt = $filesToInclude | Where-Object { $_.sourceFullPath -eq (Join-Path $templateFolder "test.txt") }
        $includedTestTxt | Should -BeNullOrEmpty

        # test.txt should be in filesToExclude
        $excludedTestTxt = $filesToExclude | Where-Object { $_.sourceFullPath -eq (Join-Path $templateFolder "test.txt") }
        $excludedTestTxt | Should -Not -BeNullOrEmpty
    }

    It 'GetFilesToUpdate ignores exclude patterns that do not match any included file' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "*.txt" })
                filesToExclude = @(@{ filter = "nonexistent.xyz" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        # All txt files should be included
        $filesToInclude | Should -Not -BeNullOrEmpty
        $txtFiles = $filesToInclude | Where-Object { $_.sourceFullPath -like "*.txt" }
        $txtFiles.Count | Should -BeGreaterThan 0

        # Exclude list should not contain the non-matching pattern
        $excludedNonExistent = $filesToExclude | Where-Object { $_.sourceFullPath -like "*.xyz" }
        $excludedNonExistent | Should -BeNullOrEmpty
    }

    It 'GetFilesToUpdate excludes files with different destinations that match both include and exclude patterns' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "test.txt" }, @{ filter = "test.txt"; destinationName = "test.renamed.txt" })
                filesToExclude = @(@{ filter = "test.txt" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        # test.txt should not be in filesToInclude
        $filesToInclude | Should -BeNullOrEmpty

        # test.txt should be in filesToExclude two times with different destinations
        $testTxtFiles = $filesToExclude | Where-Object { $_.sourceFullPath -eq (Join-Path $templateFolder "test.txt") }
        $testTxtFiles.Count | Should -Be 2
        $testTxtFiles[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.txt')
        $testTxtFiles[1].destinationFullPath | Should -Be (Join-Path $baseFolder 'test.renamed.txt')
    }

    It 'GetFilesToUpdate handles overlapping include patterns with different destinations' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(
                    @{ filter = "test.txt"; destinationFolder = "folder1" }
                    @{ filter = "test.txt"; destinationFolder = "folder2" }
                )
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        # Should have two entries for test.txt with different destinations
        $testTxtFiles = $filesToInclude | Where-Object { $_.sourceFullPath -eq (Join-Path $templateFolder "test.txt") }
        $testTxtFiles.Count | Should -Be 2
        $testTxtFiles[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'folder1/test.txt')
        $testTxtFiles[1].destinationFullPath | Should -Be (Join-Path $baseFolder 'folder2/test.txt')
    }

    It 'GetFilesToUpdate filesToInclude keeps the first entry when two entries collide on the same destination' {
        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = "test.ps1"; destinationName = "conflict.txt" }, @{ filter = "test.txt"; destinationName = "conflict.txt" })
                filesToExclude = @()
            }
        }

        Mock OutputDebug { }
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        # Only one entry should be resolved for the colliding destination
        $conflict = @($filesToInclude | Where-Object { $_.destinationFullPath -eq (Join-Path $baseFolder "conflict.txt") })
        $conflict.Count | Should -Be 1

        # The first-listed entry should win over the later entry for the same destination
        $conflict[0].sourceFullPath | Should -Be $testPSFile
    }

    It 'GetFilesToUpdate filesToExclude keeps the first entry when two entries collide on the same destination' {
        $settings = @{
            type                  = 'NotPTE'
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = 'test.ps1'; destinationName = 'conflict.txt' }, @{ filter = 'test.txt'; destinationName = 'conflict.txt' })
                filesToExclude = @(@{ filter = 'test.ps1' }, @{ filter = 'test.txt' })
            }
        }

        Mock OutputDebug { }
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude | Should -BeNullOrEmpty
        $filesToExclude.Count | Should -Be 1
        $filesToExclude[0].sourceFullPath | Should -Be $testPSFile
        $filesToExclude[0].destinationFullPath | Should -Be (Join-Path $baseFolder 'conflict.txt')
    }

    It 'GetFilesToUpdate retains a replacement when the first source for a destination is excluded' {
        $settings = @{
            type                  = 'NotPTE'
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(@{ filter = 'test.ps1'; destinationName = 'conflict.txt' }, @{ filter = 'test.txt'; destinationName = 'conflict.txt' })
                filesToExclude = @(@{ filter = 'test.ps1' })
            }
        }

        Mock OutputDebug { }
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $conflict = @($filesToInclude | Where-Object { $_.destinationFullPath -eq (Join-Path $baseFolder 'conflict.txt') })
        $conflict.Count | Should -Be 1
        $conflict[0].sourceFullPath | Should -Be (Join-Path $templateFolder 'test.txt')
        @($filesToExclude | Where-Object { $_.destinationFullPath -eq (Join-Path $baseFolder 'conflict.txt') }).Count | Should -Be 0
    }

    It 'GetFilesToUpdate keeps case-distinct destination entries on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $settings = @{
            type                  = 'NotPTE'
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(
                    @{ filter = 'test.ps1'; destinationFolder = 'CaseFolder'; destinationName = 'conflict.txt' }
                    @{ filter = 'test.txt'; destinationFolder = 'casefolder'; destinationName = 'conflict.txt' }
                )
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        ($filesToInclude.destinationFullPath -ccontains (Join-Path $baseFolder 'CaseFolder/conflict.txt')) | Should -BeTrue
        ($filesToInclude.destinationFullPath -ccontains (Join-Path $baseFolder 'casefolder/conflict.txt')) | Should -BeTrue
    }

    It 'GetFilesToUpdate excludes only the exact-case source path on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $upperCaseFolder = Join-Path $templateFolder 'CaseFolder'
        $lowerCaseFolder = Join-Path $templateFolder 'casefolder'
        $upperCaseFile = Join-Path $upperCaseFolder 'script.ps1'
        $lowerCaseFile = Join-Path $lowerCaseFolder 'script.ps1'
        New-Item -ItemType Directory -Path $upperCaseFolder -Force | Out-Null
        New-Item -ItemType Directory -Path $lowerCaseFolder -Force | Out-Null
        Set-Content -Path $upperCaseFile -Value '# upper case folder'
        Set-Content -Path $lowerCaseFile -Value '# lower case folder'

        try {
            $settings = @{
                type                  = 'NotPTE'
                unusedALGoSystemFiles = @()
                customALGoFiles       = @{
                    filesToInclude = @(
                        @{ sourceFolder = 'CaseFolder'; filter = 'script.ps1' }
                        @{ sourceFolder = 'casefolder'; filter = 'script.ps1' }
                    )
                    filesToExclude = @(@{ sourceFolder = 'casefolder'; filter = 'script.ps1' })
                }
            }

            $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

            $filesToInclude.Count | Should -Be 1
            $filesToInclude[0].sourceFullPath | Should -BeExactly $upperCaseFile
            $filesToExclude.Count | Should -Be 1
            $filesToExclude[0].sourceFullPath | Should -BeExactly $lowerCaseFile
        }
        finally {
            Remove-Item -Path $upperCaseFolder -Recurse -Force
            Remove-Item -Path $lowerCaseFolder -Recurse -Force
        }
    }

    It 'GetFilesToUpdate excludes any case unused file on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $upperCaseFile = Join-Path $templateFolder 'UnusedFile.ps1'
        $lowerCaseFile = Join-Path $templateFolder 'unusedfile.ps1'
        Set-Content -Path $upperCaseFile -Value '# upper case file'
        Set-Content -Path $lowerCaseFile -Value '# lower case file'

        try {
            $settings = @{
                type                  = 'NotPTE'
                unusedALGoSystemFiles = @('unusedfile.ps1')
                customALGoFiles       = @{
                    filesToInclude = @(@{ filter = '*.ps1' })
                    filesToExclude = @()
                }
            }

            $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

            $filesToInclude.sourceFullPath -ccontains $upperCaseFile | Should -BeFalse
            $filesToInclude.sourceFullPath -ccontains $lowerCaseFile | Should -BeFalse
            $filesToExclude.sourceFullPath -ccontains $upperCaseFile | Should -BeTrue
            $filesToExclude.sourceFullPath -ccontains $lowerCaseFile | Should -BeTrue
        }
        finally {
            Remove-Item -Path $upperCaseFile -Force
            Remove-Item -Path $lowerCaseFile -Force
        }
    }

    It 'GetFilesToUpdate removes case-distinct destination entries on Windows' -Skip:(-not $script:isWindowsPlatform) {
        $settings = @{
            type                  = 'NotPTE'
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(
                    @{ filter = 'test.ps1'; destinationFolder = 'CaseFolder'; destinationName = 'conflict.txt' }
                    @{ filter = 'test.txt'; destinationFolder = 'casefolder'; destinationName = 'conflict.txt' }
                )
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        ($filesToInclude.destinationFullPath -ccontains (Join-Path $baseFolder 'CaseFolder/conflict.txt')) | Should -BeTrue
        ($filesToInclude.destinationFullPath -ccontains (Join-Path $baseFolder 'casefolder/conflict.txt')) | Should -BeFalse
    }

    It 'GetFilesToUpdate retains a case-distinct removal when another destination is included on Linux' -Skip:(-not $script:isLinuxPlatform) {
        $settings = @{
            type                  = 'NotPTE'
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(
                    @{ filter = 'test.ps1'; destinationFolder = 'CaseFolder'; destinationName = 'conflict.txt' }
                    @{ filter = 'test.txt'; destinationFolder = 'casefolder'; destinationName = 'conflict.txt' }
                )
                filesToExclude = @(@{ filter = 'test.ps1' })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].destinationFullPath | Should -BeExactly (Join-Path $baseFolder 'casefolder/conflict.txt')
        $filesToExclude.Count | Should -Be 1
        $filesToExclude[0].destinationFullPath | Should -BeExactly (Join-Path $baseFolder 'CaseFolder/conflict.txt')
    }

    It 'GetFilesToUpdate suppresses a case-distinct removal when the destination is included on Windows' -Skip:(-not $script:isWindowsPlatform) {
        $settings = @{
            type                  = 'NotPTE'
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @(
                    @{ filter = 'test.ps1'; destinationFolder = 'CaseFolder'; destinationName = 'conflict.txt' }
                    @{ filter = 'test.txt'; destinationFolder = 'casefolder'; destinationName = 'conflict.txt' }
                )
                filesToExclude = @(@{ filter = 'test.ps1' })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

        $filesToInclude.Count | Should -Be 1
        $filesToInclude[0].destinationFullPath | Should -BeExactly (Join-Path $baseFolder 'casefolder/conflict.txt')
        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'GetFilesToUpdate excludes any case source path on Windows' -Skip:(-not $script:isWindowsPlatform) {
        $upperCaseFolder = Join-Path $templateFolder 'CaseFolder'
        $upperCaseFile = Join-Path $upperCaseFolder 'script.ps1'
        New-Item -ItemType Directory -Path $upperCaseFolder -Force | Out-Null
        Set-Content -Path $upperCaseFile -Value '# upper case folder'

        try {
            $settings = @{
                type                  = 'NotPTE'
                unusedALGoSystemFiles = @()
                customALGoFiles       = @{
                    filesToInclude = @(
                        @{ sourceFolder = 'CaseFolder'; filter = 'script.ps1' }
                        @{ sourceFolder = 'casefolder'; filter = 'script.ps1' }
                    )
                    filesToExclude = @(@{ sourceFolder = 'casefolder'; filter = 'script.ps1' })
                }
            }

            $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

            $filesToInclude.Count | Should -Be 0
            $filesToExclude.Count | Should -Be 1
            $filesToExclude[0].sourceFullPath | Should -BeExactly $upperCaseFile
        }
        finally {
            Remove-Item -Path $upperCaseFolder -Recurse -Force
        }
    }

    It 'GetFilesToUpdate excludes any case unused file on Windows' -Skip:(-not $script:isWindowsPlatform) {
        $upperCaseFile = Join-Path $templateFolder 'UnusedFile.ps1'
        $lowerCaseFile = Join-Path $templateFolder 'unusedfile.ps1'
        Set-Content -Path $upperCaseFile -Value '# upper case file'

        try {
            $settings = @{
                type                  = 'NotPTE'
                unusedALGoSystemFiles = @('unusedfile.ps1')
                customALGoFiles       = @{
                    filesToInclude = @(@{ filter = '*.ps1' })
                    filesToExclude = @()
                }
            }

            $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder

            $filesToInclude.sourceFullPath -ccontains $upperCaseFile | Should -BeFalse
            $filesToInclude.sourceFullPath -ccontains $lowerCaseFile | Should -BeFalse
            $filesToExclude.sourceFullPath -ccontains $upperCaseFile | Should -BeTrue
            $filesToExclude.sourceFullPath -ccontains $lowerCaseFile | Should -BeFalse
        }
        finally {
            Remove-Item -Path $upperCaseFile -Force
        }
    }

    It 'GetFilesToUpdate filesToInclude includes original template files missing in template' {
        $settings = @{
            type                        = "NotPTE"
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @(@{ filter = "test.original.txt" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder -originalTemplateFolder $originalTemplateFolder

        # test.original.txt of original template should be in filesToInclude
        $testOriginalTemplateTxtFiles = @($filesToInclude | Where-Object { $_.sourceFullPath -eq $testOriginalTemplateTxtFile })
        $testOriginalTemplateTxtFiles | Should -Not -BeNullOrEmpty
        $testOriginalTemplateTxtFiles.Count | Should -Be 1
        $testOriginalTemplateTxtFiles[0].sourceFullPath | Should -Be $testOriginalTemplateTxtFile
        $testOriginalTemplateTxtFiles[0].originalSourceFullPath | Should -Be $null
        $testOriginalTemplateTxtFiles[0].destinationFullPath | Should -Be ( Join-Path $baseFolder "test.original.txt" )
    }

    It 'GetFilesToUpdate filesToExclude excludes original template files missing in template' {
        $settings = @{
            type                        = "NotPTE"
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @(@{ filter = "test.original.txt" })
                filesToExclude = @(@{ filter = "test.original.txt" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder -originalTemplateFolder $originalTemplateFolder

        # test.original.txt of original template should be in filesToExclude
        $testOriginalTemplateTxtFiles = @($filesToExclude | Where-Object { $_.sourceFullPath -eq $testOriginalTemplateTxtFile })
        $testOriginalTemplateTxtFiles | Should -Not -BeNullOrEmpty
        $testOriginalTemplateTxtFiles.Count | Should -Be 1
        $testOriginalTemplateTxtFiles[0].sourceFullPath | Should -Be $testOriginalTemplateTxtFile
        $testOriginalTemplateTxtFiles[0].originalSourceFullPath | Should -Be $null
        $testOriginalTemplateTxtFiles[0].destinationFullPath | Should -Be ( Join-Path $baseFolder "test.original.txt" )
    }

    It 'GetFilesToUpdate filesToInclude not including original template files existing in template' {
        $settings = @{
            type                        = "NotPTE"
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @(@{ filter = "test.txt" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder -originalTemplateFolder $originalTemplateFolder

        # test.txt of template should be in filesToInclude
        $testTxtFiles = @($filesToInclude | Where-Object { $_.sourceFullPath -eq (Join-Path $templateFolder "test.txt") })
        $testTxtFiles | Should -Not -BeNullOrEmpty
        $testTxtFiles.Count | Should -Be 1
        $testTxtFiles[0].sourceFullPath | Should -Be (Join-Path $templateFolder "test.txt")
        $testTxtFiles[0].originalSourceFullPath | Should -Be ( Join-Path $originalTemplateFolder "test.txt" )
        $testTxtFiles[0].destinationFullPath | Should -Be (Join-Path $baseFolder "test.txt")

        # test.txt of original template should not be in filesToInclude
        $filesToInclude.SourceFullPath | Should -Not -Contain ( Join-Path $originalTemplateFolder "test.txt" )
    }

    It 'GetFilesToUpdate filesToExclude not excluding original template files existing in template' {
        $settings = @{
            type                        = "NotPTE"
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @(@{ filter = "test.txt" })
                filesToExclude = @(@{ filter = "test.txt" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $templateFolder -originalTemplateFolder $originalTemplateFolder

        # test.txt of template should be in filesToExclude
        $testTxtFiles = @($filesToExclude | Where-Object { $_.sourceFullPath -eq (Join-Path $templateFolder "test.txt") })
        $testTxtFiles | Should -Not -BeNullOrEmpty
        $testTxtFiles.Count | Should -Be 1
        $testTxtFiles[0].sourceFullPath | Should -Be (Join-Path $templateFolder "test.txt")
        $testTxtFiles[0].originalSourceFullPath | Should -Be ( Join-Path $originalTemplateFolder "test.txt" )
        $testTxtFiles[0].destinationFullPath | Should -Be (Join-Path $baseFolder "test.txt")

        # test.txt of original template should not be in filesToExclude
        $filesToExclude.SourceFullPath | Should -Not -Contain ( Join-Path $originalTemplateFolder "test.txt" )
    }
}

Describe "GetWorkflowContentWithChangesFromSettings" {
    BeforeAll {
        $scriptRoot = Join-Path $PSScriptRoot '..\Actions\CheckForUpdates' -Resolve
        . (Join-Path $scriptRoot 'yamlclass.ps1')
        . (Join-Path -Path $scriptRoot -ChildPath '..\AL-Go-Helper.ps1' -Resolve)
        . (Join-Path $scriptRoot 'CheckForUpdates.HelperFunctions.ps1')
    }

    It 'Reads target workflow settings without the update event trigger' {
        $srcFile = Join-Path $TestDrive 'Sample.yaml'
        Set-Content -LiteralPath $srcFile -Value 'name: Sample Workflow' -Encoding UTF8
        Mock ReadSettings { [pscustomobject]@{ 'runs-on' = 'windows-latest'; shell = 'powershell' } }

        GetWorkflowContentWithChangesFromSettings -srcFile $srcFile -repoSettings @{} -depth 1 | Out-Null

        Should -Invoke ReadSettings -Exactly 1 -ParameterFilter {
            $buildMode -ceq '' -and $project -ceq '' -and $workflowName -ceq 'Sample Workflow' -and
            $userName -ceq '' -and $branchName -ceq '' -and $trigger -ceq '' -and
            ($null -eq $repoName -or $repoName -ceq $env:GITHUB_REPOSITORY)
        }
    }

    It 'GetFilesToUpdate includes Markdown files from .github/workflows as agentic workflows for <templateKind> templates' -TestCases @(
        @{ templateKind = 'direct' }
        @{ templateKind = 'indirect' }
    ) {
        param($templateKind)

        $mdTemplateFolder = Join-Path $TestDrive "mdTemplate-$templateKind"
        $workflowsFolder = New-Item -ItemType Directory -Path (Join-Path $mdTemplateFolder '.github/workflows') -Force
        Set-Content -Path (Join-Path $workflowsFolder.FullName 'agent.md') -Value '# agentic workflow' -Encoding UTF8
        $mdSourceFullPath = (Get-Item -Path (Join-Path $workflowsFolder.FullName 'agent.md')).FullName

        $params = @{}
        $expectedOriginalSourceFullPath = $null
        if ($templateKind -eq 'indirect') {
            $originalFolder = Join-Path $TestDrive "mdOriginalTemplate-$templateKind"
            $originalWorkflowsFolder = New-Item -ItemType Directory -Path (Join-Path $originalFolder '.github/workflows') -Force
            Set-Content -Path (Join-Path $originalWorkflowsFolder.FullName 'agent.md') -Value '# original agentic workflow' -Encoding UTF8
            $expectedOriginalSourceFullPath = (Get-Item -Path (Join-Path $originalWorkflowsFolder.FullName 'agent.md')).FullName
            $params.originalTemplateFolder = $originalFolder
        }

        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder 'baseFolder' -templateFolder $mdTemplateFolder -projects @('.') @params

        $mdFile = @($filesToInclude | Where-Object { $_.sourceFullPath -eq $mdSourceFullPath })
        $mdFile.Count | Should -Be 1
        $mdFile[0].destinationFullPath | Should -Be (Join-Path (Join-Path 'baseFolder' '.github/workflows') 'agent.md')
        $mdFile[0].type | Should -Be 'agentic workflow'
        $mdFile[0].originalSourceFullPath | Should -Be $expectedOriginalSourceFullPath
        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'GetFilesToUpdate excludes Markdown files from .github/workflows when matched by customALGoFiles.filesToExclude' {
        $mdTemplateFolder = Join-Path $TestDrive 'mdTemplate-exclude'
        $workflowsFolder = New-Item -ItemType Directory -Path (Join-Path $mdTemplateFolder '.github/workflows') -Force
        Set-Content -Path (Join-Path $workflowsFolder.FullName 'agent.md') -Value '# agentic workflow' -Encoding UTF8
        $mdSourceFullPath = (Get-Item -Path (Join-Path $workflowsFolder.FullName 'agent.md')).FullName

        $settings = @{
            type                  = "NotPTE"
            unusedALGoSystemFiles = @()
            customALGoFiles       = @{
                filesToInclude = @()
                filesToExclude = @(@{ sourceFolder = '.github/workflows'; filter = '*.md' })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder 'baseFolder' -templateFolder $mdTemplateFolder -projects @('.')

        @($filesToInclude | Where-Object { $_.sourceFullPath -eq $mdSourceFullPath }).Count | Should -Be 0
        $excludedMdFile = @($filesToExclude | Where-Object { $_.sourceFullPath -eq $mdSourceFullPath })
        $excludedMdFile.Count | Should -Be 1
        $excludedMdFile[0].destinationFullPath | Should -Be (Join-Path (Join-Path 'baseFolder' '.github/workflows') 'agent.md')
    }
}

Describe "GetFilesToUpdate (real template)" {
    BeforeAll {
        $actionName = "CheckForUpdates"
        $scriptRoot = Join-Path $PSScriptRoot "..\Actions\$actionName" -Resolve
        . (Join-Path $scriptRoot "yamlclass.ps1")
        . (Join-Path -Path $scriptRoot -ChildPath "CheckForUpdates.HelperFunctions.ps1")

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'realPTETemplateFolder', Justification = 'False positive.')]
        $realPTETemplateFolder = Join-Path $PSScriptRoot "../Templates/Per Tenant Extension" -Resolve

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'realAppSourceAppTemplateFolder', Justification = 'False positive.')]
        $realAppSourceAppTemplateFolder = Join-Path $PSScriptRoot "../Templates/AppSource App" -Resolve

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'baseFolder', Justification = 'False positive.')]
        $baseFolder = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'baseFolder'))

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'powerPlatformFiles', Justification = 'False positive.')]
        $powerPlatformFiles = @(
            ".github/workflows/_BuildPowerPlatformSolution.yaml",
            ".github/workflows/PullPowerPlatformChanges.yaml",
            ".github/workflows/PushPowerPlatformChanges.yaml"
        )

        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'copilotPRReviewFiles', Justification = 'False positive.')]
        $copilotPRReviewFiles = @(
            ".github/workflows/CopilotPRReview.yaml",
            ".github/workflows/CopilotPRReviewRunner.yaml"
        )
    }

    It 'Includes or excludes both review workflows for <State> in <Template>' -TestCases @(
        @{ Template = 'Per Tenant Extension'; State = 'missing'; Enabled = $null }
        @{ Template = 'Per Tenant Extension'; State = 'disabled'; Enabled = $false }
        @{ Template = 'Per Tenant Extension'; State = 'enabled'; Enabled = $true }
        @{ Template = 'AppSource App'; State = 'missing'; Enabled = $null }
        @{ Template = 'AppSource App'; State = 'disabled'; Enabled = $false }
        @{ Template = 'AppSource App'; State = 'enabled'; Enabled = $true }
    ) {
        param($Template, $State, $Enabled)
        $settings = @{
            type = $(if ($Template -eq 'Per Tenant Extension') { 'PTE' } else { 'AppSource App' })
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles = @()
            customALGoFiles = @{ filesToInclude = @(); filesToExclude = @() }
        }
        if ($null -ne $Enabled) {
            $settings.CodeReviewAgent = @{ enabled = $Enabled }
        }
        $templateFolder = Join-Path $PSScriptRoot "..\Templates\$Template" -Resolve
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder 'baseFolder' -templateFolder $templateFolder

        foreach ($file in $copilotPRReviewFiles) {
            $source = Join-Path $templateFolder $file
            if ($Enabled) {
                $filesToInclude.sourceFullPath | Should -Contain $source -Because "$State review workflows must be included"
                @($filesToExclude | ForEach-Object { $_.sourceFullPath }) | Should -Not -Contain $source
            }
            else {
                $filesToInclude.sourceFullPath | Should -Not -Contain $source -Because "$State review settings must exclude the workflows"
                $filesToExclude.sourceFullPath | Should -Contain $source
            }
        }
    }

    It 'Return the correct files to exclude when type is PTE and powerPlatformSolutionFolder is not empty' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = "PowerPlatformSolution"
            CodeReviewAgent            = @{
                enabled = $true
            }
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        $expectedFilesToInclude = $powerPlatformFiles + $copilotPRReviewFiles
        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be ($expectedFilesToInclude.Count + 22)
        $expectedFilesToInclude | ForEach-Object {
            $filesToInclude.sourceFullPath | Should -Contain (Join-Path $realPTETemplateFolder $_)
        }

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'GetFilesToUpdate defaults filesToInclude takes precedence over repository settings for the same destination' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = "PowerPlatformSolution"
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                # Redirect a different template file onto the destination of the default AL-Go-Settings.json entry
                filesToInclude = @(@{ filter = "Test Next Major.settings.json"; sourceFolder = ".github"; destinationFolder = ".github"; destinationName = "$RepoSettingsFileName" })
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        $repoSettingsDestination = Join-Path $baseFolder (Join-Path '.github' $RepoSettingsFileName)
        $conflict = @($filesToInclude | Where-Object { $_.destinationFullPath -eq $repoSettingsDestination })
        $conflict.Count | Should -Be 1

        # The default entry should win over the repository settings entry for the same destination
        $conflict[0].sourceFullPath | Should -Be (Join-Path $realPTETemplateFolder (Join-Path '.github' $RepoSettingsFileName))
    }

    It 'GetFilesToUpdate defaults filesToExclude combined with repository settings filesToExclude for non-colliding files' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @(@{ filter = "_BuildALGoProject.yaml"; sourceFolder = ".github/workflows" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        # The default exclude entries (PowerPlatform files) and the repository settings' own exclude entry are both applied
        $expectedFilesToExclude = $powerPlatformFiles + $copilotPRReviewFiles
        $expectedFilesToExclude | ForEach-Object {
            $filesToExclude.sourceFullPath | Should -Contain (Join-Path $realPTETemplateFolder $_)
        }
        $filesToExclude.sourceFullPath | Should -Contain (Join-Path $realPTETemplateFolder ".github/workflows/_BuildALGoProject.yaml")
        $filesToInclude.sourceFullPath | Should -Not -Contain (Join-Path $realPTETemplateFolder ".github/workflows/_BuildALGoProject.yaml")
    }

    It 'GetFilesToUpdate defaults filesToExclude and repository settings filesToExclude for the same source file are both applied without duplicates' {
        # The repository settings entry excludes the exact same file that the default PowerPlatform exclude entries
        # already exclude (since powerPlatformSolutionFolder is empty). This should not error out or produce a
        # duplicate entry: the file should end up excluded exactly once.
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @(@{ filter = [System.IO.Path]::GetFileName($powerPlatformFiles[0]); sourceFolder = [System.IO.Path]::GetDirectoryName($powerPlatformFiles[0]).Replace('\', '/') })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        $ppFileSourcePath = Join-Path $realPTETemplateFolder $powerPlatformFiles[0]
        @($filesToExclude | Where-Object { $_.sourceFullPath -eq $ppFileSourcePath }).Count | Should -Be 1
        $filesToInclude.sourceFullPath | Should -Not -Contain $ppFileSourcePath
    }

    It 'Applies CodeReviewAgent branches to the Copilot review intake workflow' {
        $yaml = [Yaml]::Load((Join-Path $realPTETemplateFolder $copilotPRReviewFiles[0]))

        ModifyCopilotPRReviewWorkflow -yaml $yaml -repoSettings @{
            CodeReviewAgent = @{
                branches = @('main', 'release/*')
            }
        }

        $yaml.Get('on:/pull_request:/branches:').content | Should -Be 'branches: ["main","release/*"]'
    }

    It 'Uses main when the merged CodeReviewAgent branch list is empty' {
        $yaml = [Yaml]::Load((Join-Path $realPTETemplateFolder $copilotPRReviewFiles[0]))

        ModifyCopilotPRReviewWorkflow -yaml $yaml -repoSettings @{
            CodeReviewAgent = @{ branches = @() }
        }

        $yaml.Get('on:/pull_request:/branches:').content | Should -Be 'branches: ["main"]'
    }

    It 'Escapes CodeReviewAgent branches in the Copilot review intake workflow' {
        $yaml = [Yaml]::Load((Join-Path $realPTETemplateFolder $copilotPRReviewFiles[0]))

        ModifyCopilotPRReviewWorkflow -yaml $yaml -repoSettings @{
            CodeReviewAgent = @{
                branches = @("release/o'clock")
            }
        }

        $expectedBranches = ConvertTo-Json -InputObject @("release/o'clock") -Compress
        $yaml.Get('on:/pull_request:/branches:').content | Should -Be "branches: $expectedBranches"
    }

    It 'Return PP files in filesToExclude when type is PTE but powerPlatformSolutionFolder is empty' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 22

        $filesToInclude | ForEach-Object {
            $fileToInclude = $_
            $powerPlatformFiles | ForEach-Object {
                 $fileToInclude.sourceFullPath | Should -Not -Be (Join-Path $realPTETemplateFolder $_)
            }
        }

        # All PP and Copilot review files to remove
        $expectedFilesToExclude = $powerPlatformFiles + $copilotPRReviewFiles

        $filesToExclude | Should -Not -BeNullOrEmpty
        $filesToExclude.Count | Should -Be $expectedFilesToExclude.Count

        $expectedFilesToExclude | ForEach-Object {
            $filesToExclude.sourceFullPath | Should -Contain (Join-Path $realPTETemplateFolder $_)
            $filesToExclude.destinationFullPath | Should -Contain (Join-Path $baseFolder $_)
        }
    }

    It 'Return the correct files when unusedALGoSystemFiles is specified' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = "PowerPlatformSolution"
            unusedALGoSystemFiles       = @("Test Next Major.settings.json")
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 24

        # The unused settings file and the disabled Copilot review workflows should be removed
        $expectedFilesToExclude = $copilotPRReviewFiles + @(".github/Test Next Major.settings.json")
        $filesToExclude | Should -Not -BeNullOrEmpty
        $filesToExclude.Count | Should -Be $expectedFilesToExclude.Count
        $expectedFilesToExclude | ForEach-Object {
            $filesToExclude.sourceFullPath | Should -Contain (Join-Path $realPTETemplateFolder $_)
            $filesToExclude.destinationFullPath | Should -Contain (Join-Path $baseFolder $_)
        }
    }

    It 'Return the correct files when unusedALGoSystemFiles is specified and no PP solution is present' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @("Test Next Major.settings.json", "_BuildPowerPlatformSolution.yaml")
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToInclude.Count | Should -Be 21

        # Power Platform, unused settings, and disabled Copilot review files should be removed
        $expectedFilesToExclude = $powerPlatformFiles + $copilotPRReviewFiles + @(".github/Test Next Major.settings.json")

        $filesToExclude | Should -Not -BeNullOrEmpty
        $filesToExclude.Count | Should -Be $expectedFilesToExclude.Count

        $expectedFilesToExclude | ForEach-Object {
            $filesToExclude.sourceFullPath | Should -Contain (Join-Path $realPTETemplateFolder $_)
        }
    }

    It 'Returns the custom template settings files when there is a custom template' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = "PowerPlatformSolution"
            CodeReviewAgent            = @{
                enabled = $true
            }
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $customTemplateFolder = $realPTETemplateFolder
        $originalTemplateFolder = $realAppSourceAppTemplateFolder
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -projects @('.') -templateFolder $customTemplateFolder -originalTemplateFolder $originalTemplateFolder # Indicate custom template

        $filesToInclude | Should -Not -BeNullOrEmpty

        # Check repo settings files
        $repoSettingsFiles = $filesToInclude | Where-Object { $_.sourceFullPath -eq (Join-Path $customTemplateFolder ".github/AL-Go-Settings.json") }

        $repoSettingsFiles | Should -Not -BeNullOrEmpty
        $repoSettingsFiles.Count | Should -Be 2

        $repoSettingsFiles[0].originalSourceFullPath | Should -Be (Join-Path $originalTemplateFolder ".github/AL-Go-Settings.json")
        $repoSettingsFiles[0].destinationFullPath | Should -Be (Join-Path $baseFolder '.github/AL-Go-Settings.json')
        $repoSettingsFiles[0].type | Should -Be 'settings'

        $repoSettingsFiles[1].originalSourceFullPath | Should -Be $null # Because origin is 'custom template', originalSourceFullPath should be $null
        $repoSettingsFiles[1].destinationFullPath | Should -Be (Join-Path $baseFolder '.github/AL-Go-TemplateRepoSettings.doNotEdit.json')
        $repoSettingsFiles[1].type | Should -Be ''

        # Check project settings files
        $projectSettingsFilesFromCustomTemplate = @($filesToInclude | Where-Object { $_.sourceFullPath -eq (Join-Path $customTemplateFolder ".AL-Go/settings.json") })

        $projectSettingsFilesFromCustomTemplate | Should -Not -BeNullOrEmpty
        $projectSettingsFilesFromCustomTemplate.Count | Should -Be 2

        $projectSettingsFilesFromCustomTemplate[0].originalSourceFullPath | Should -Be (Join-Path $originalTemplateFolder ".AL-Go/settings.json")
        $projectSettingsFilesFromCustomTemplate[0].destinationFullPath | Should -Be (Join-Path $baseFolder '.AL-Go/settings.json')
        $projectSettingsFilesFromCustomTemplate[0].type | Should -Be 'settings'

        $projectSettingsFilesFromCustomTemplate[1].originalSourceFullPath | Should -Be $null # Because origin is 'custom template', originalSourceFullPath should be $null
        $projectSettingsFilesFromCustomTemplate[1].destinationFullPath | Should -Be (Join-Path $baseFolder '.github/AL-Go-TemplateProjectSettings.doNotEdit.json')
        $projectSettingsFilesFromCustomTemplate[1].type | Should -Be ''

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'Returns the original template PP files in filesToInclude when there is a custom template without them and powerPlatformSolutionFolder is not empty' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = "PowerPlatformSolution"
            CodeReviewAgent            = @{
                enabled = $true
            }
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        # AppSource App is used as custom template because it has no PP workflows, simulating a custom PTE fork that stripped them out
        $customTemplateFolder = $realAppSourceAppTemplateFolder
        $originalTemplateFolder = $realPTETemplateFolder
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -projects @('.') -templateFolder $customTemplateFolder -originalTemplateFolder $originalTemplateFolder # Indicate custom template

        $filesToInclude | Should -Not -BeNullOrEmpty
        $powerPlatformFiles | ForEach-Object {
            $filesToInclude.sourceFullPath | Should -Not -Contain (Join-Path $customTemplateFolder $_)
            $filesToInclude.sourceFullPath | Should -Contain (Join-Path $originalTemplateFolder $_)
        }

        # No files to exclude or remove
        $filesToExclude | Should -BeNullOrEmpty
    }

    It 'Returns the original template PP files in filesToExclude when there is a custom template without them and powerPlatformSolutionFolder is empty' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ""
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        # AppSource App is used as custom template because it has no PP workflows, simulating a custom PTE fork that stripped them out
        $customTemplateFolder = $realAppSourceAppTemplateFolder
        $originalTemplateFolder = $realPTETemplateFolder
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -projects @('.') -templateFolder $customTemplateFolder -originalTemplateFolder $originalTemplateFolder # Indicate custom template

        $filesToInclude | Should -Not -BeNullOrEmpty
        $powerPlatformFiles | ForEach-Object {
            $filesToInclude.sourceFullPath | Should -Not -Contain (Join-Path $customTemplateFolder $_)
            $filesToInclude.sourceFullPath | Should -Not -Contain (Join-Path $originalTemplateFolder $_)
        }

        $filesToExclude | Should -Not -BeNullOrEmpty
        $powerPlatformFiles | ForEach-Object {
             $filesToExclude.sourceFullPath | Should -Not -Contain (Join-Path $customTemplateFolder $_)
             $filesToExclude.sourceFullPath | Should -Contain (Join-Path $originalTemplateFolder $_)
        }

        # No files to remove
    }

    It 'GetFilesToUpdate handles AppSource template type correctly' {
        $settings = @{
            type                        = "AppSource App"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realAppSourceAppTemplateFolder

        $filesToInclude | Should -Not -BeNullOrEmpty
        $filesToExclude | Should -Not -BeNullOrEmpty

        # PowerPlatform files should not be included/excluded as they are missing in AppSource Template
        $powerPlatformFiles | ForEach-Object {
            $filesToInclude.sourceFullPath | Should -Not -Contain (Join-Path $realAppSourceAppTemplateFolder $_)
            $filesToExclude.sourceFullPath | Should -Not -Contain (Join-Path $realAppSourceAppTemplateFolder $_)
        }

        # Copilot PR review files should be included/excluded correctly
        $copilotPRReviewFiles | ForEach-Object {
            $filesToInclude.sourceFullPath | Should -Not -Contain (Join-Path $realAppSourceAppTemplateFolder $_)
            $filesToExclude.sourceFullPath | Should -Contain (Join-Path $realAppSourceAppTemplateFolder $_)
        }
    }

    It 'GetFilesToUpdate with empty unusedALGoSystemFiles array does not exclude any files' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        # No additional files should be excluded due to unusedALGoSystemFiles
        $ppExcludes = $filesToExclude | Where-Object { $_.sourceFullPath -like "*_BuildPowerPlatformSolution.yaml" -or $_.sourceFullPath -like "*PullPowerPlatformChanges.yaml" -or $_.sourceFullPath -like "*PushPowerPlatformChanges.yaml" }
        $ppExcludes.Count | Should -Be 3 # Only PP files should be excluded by default
    }

    It 'GetFilesToUpdate marks settings files with correct type' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder -projects @('Project1')

        # Check that settings files have type = 'settings'
        $repoSettingsFiles = @($filesToInclude | Where-Object { $_.sourceFullPath -like "*$RepoSettingsFileName" -and $_.destinationFullPath -like "*.github*$RepoSettingsFileName" })
        $repoSettingsFiles | Should -Not -BeNullOrEmpty
        $repoSettingsFiles[0].type | Should -Be 'settings'

        $projectSettingsFiles = @($filesToInclude | Where-Object { $_.sourceFullPath -like "*$ALGoSettingsFileName" -and $_.destinationFullPath -like "*Project1*.AL-Go*" })
        $projectSettingsFiles | Should -Not -BeNullOrEmpty
        $projectSettingsFiles[0].type | Should -Be 'settings'
    }

    It 'GetFilesToUpdate handles multiple projects correctly' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @()
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @()
            }
        }

        $projects = @('ProjectA', 'ProjectB', 'ProjectC')
        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder -projects $projects

        # Each project should have its own settings file
        $projectASettings = $filesToInclude | Where-Object { $_.destinationFullPath -like "*ProjectA*.AL-Go*" }
        $projectBSettings = $filesToInclude | Where-Object { $_.destinationFullPath -like "*ProjectB*.AL-Go*" }
        $projectCSettings = $filesToInclude | Where-Object { $_.destinationFullPath -like "*ProjectC*.AL-Go*" }

        $projectASettings | Should -Not -BeNullOrEmpty
        $projectBSettings | Should -Not -BeNullOrEmpty
        $projectCSettings | Should -Not -BeNullOrEmpty
    }

    It 'GetFilesToUpdate excludes files correctly when in both unusedALGoSystemFiles and filesToExclude' {
        $settings = @{
            type                        = "PTE"
            powerPlatformSolutionFolder = ''
            unusedALGoSystemFiles       = @("Test Next Major.settings.json")
            customALGoFiles             = @{
                filesToInclude = @()
                filesToExclude = @(@{ filter = "Test Next Major.settings.json" })
            }
        }

        $filesToInclude, $filesToExclude = GetFilesToUpdate -settings $settings -baseFolder $baseFolder -templateFolder $realPTETemplateFolder

        # Test Next Major.settings.json should be excluded
        $testNextMajor = $filesToInclude | Where-Object { $_.sourceFullPath -like "*Test Next Major.settings.json" }
        $testNextMajor | Should -BeNullOrEmpty

        # Should be in exclude list
        $excludedTestNextMajor = @($filesToExclude | Where-Object { $_.sourceFullPath -like "*Test Next Major.settings.json" })
        $excludedTestNextMajor | Should -Not -BeNullOrEmpty
        $excludedTestNextMajor.Count | Should -Be 1
    }
}
