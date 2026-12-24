Param(
    [Parameter(HelpMessage = "Project folder", Mandatory = $false)]
    [string] $project = "."
)

try {
    . (Join-Path -Path $PSScriptRoot -ChildPath "..\AL-Go-Helper.ps1" -Resolve)
    if (-not $env:_ALGoBuildId) {
        Write-Host "::Notice::No AL-Go build resource identity was assigned. Skipping container cleanup."
        return
    }
    DownloadAndImportBcContainerHelper

    Write-Host "Cleaning up build resources for project '$project'."
    $containerName = GetContainerName
    try {
        Remove-BcContainer -containerName $containerName
    }
    catch {
        OutputWarning -message "Container cleanup failed: $($_.Exception.Message)"
    }

    try {
        if ($env:_ALGoCleanCompilerFolder -eq 'true') {
            $expectedCompilerFolder = Join-Path $bcContainerHelperConfig.hostHelperFolder "compiler\$($containerName)compiler"
            if (Test-Path -LiteralPath $expectedCompilerFolder) {
                Remove-BcCompilerFolder -compilerFolder $expectedCompilerFolder
            }
        }
    }
    catch {
        OutputWarning -message "Compiler folder cleanup failed: $($_.Exception.Message)"
    }
}
catch {
    Write-Host "Pipeline Cleanup failed: $($_.Exception.Message)"
}
