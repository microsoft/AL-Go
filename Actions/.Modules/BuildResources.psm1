$errorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Set-StrictMode -Version 2.0

function Get-BuildContainerName {
    <#
    .SYNOPSIS
        Gets the container name assigned to this build job without creating an identity.
    #>
    if ($env:_ALGoBuildId -cnotmatch '^[a-f0-9]{32}$') {
        throw "The AL-Go build resource identity is missing or invalid. Initialize build resources before creating a container."
    }
    # Encode 64 random GUID bits in base 36 to stay within the Windows hostname limit.
    $randomHex = $env:_ALGoBuildId.Substring(0, 8) + $env:_ALGoBuildId.Substring(24, 8)
    $number = [bigint]::Parse("0$randomHex", [Globalization.NumberStyles]::HexNumber)
    $suffix = ''
    do {
        $suffix = '0123456789abcdefghijklmnopqrstuvwxyz'[[int]($number % 36)] + $suffix
        $number = [bigint]::Divide($number, 36)
    } while ($number -gt 0)
    return "bc$($suffix.PadLeft(13, '0'))"
}

function Initialize-BuildResources {
    <#
    .SYNOPSIS
        Assigns and persists a resource identity for this build job.
    .DESCRIPTION
        Reuses an identity initialized by an earlier action in the job.
        Also updates the current process because GITHUB_ENV only affects later steps.
    #>

    if (-not $env:_ALGoBuildId) {
        $env:_ALGoBuildId = [guid]::NewGuid().ToString('N')
    }
    $env:containerName = Get-BuildContainerName
    Add-Content -Encoding UTF8 -LiteralPath $env:GITHUB_ENV -Value @(
        "_ALGoBuildId=$env:_ALGoBuildId"
        "containerName=$env:containerName"
    )
}

function Get-OwnedBuildContainer {
    <#
    .SYNOPSIS
        Gets the assigned container ID for diagnostics, requiring matching job ownership.
    .PARAMETER containerName
        The container name assigned to this build job.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $containerName
    )

    if ($containerName -cne (Get-BuildContainerName)) {
        throw "Container '$containerName' is not assigned to this AL-Go build job."
    }
    $result = @(docker container ls --all --no-trunc --filter "name=^/$containerName`$" --format '{{.ID}}' 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to find build container '$containerName': $($result -join [Environment]::NewLine)"
    }
    if ($result.Count -eq 0) {
        return $null
    }
    if ($result.Count -ne 1 -or "$($result[0])" -notmatch '^[a-f0-9]{64}$') {
        throw "Docker returned an unexpected container identity for '$containerName'."
    }
    $id = "$($result[0])"
    $result = @(docker container ls --all --no-trunc --filter "id=$id" --filter "label=bccontainerhelper.owner-id=$env:_ALGoBuildId" --format '{{.ID}}' 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to inspect build container '$containerName': $($result -join [Environment]::NewLine)"
    }
    if ($result.Count -ne 1 -or "$($result[0])" -cne $id) {
        throw "Container '$containerName' does not belong to this AL-Go build job. It will not be replaced or removed."
    }
    return $id
}

function Get-BuildContainerParameters {
    <#
    .SYNOPSIS
        Gets native BcContainerHelper parameters that enforce the current job's ownership.
    .PARAMETER forRemoval
        Checks ownership support on Remove-BcContainer without requiring the pipeline commands.
    #>
    param(
        [switch] $forRemoval
    )

    $null = Get-BuildContainerName
    $commands = @('Remove-BcContainer')
    if (-not $forRemoval) {
        $commands += @('New-BcContainer', 'Run-AlPipeline')
    }
    foreach ($name in $commands) {
        $command = Get-Command -Name $name -ErrorAction Stop
        if (-not $command.Parameters.ContainsKey('containerOwnerId')) {
            throw "Protected container cleanup requires BcContainerHelper with container ownership support. Update BcContainerHelper before running this build."
        }
    }
    return @{
        containerOwnerId = $env:_ALGoBuildId
    }
}

function Remove-BuildContainer {
    <#
    .SYNOPSIS
        Removes the assigned build container using BcContainerHelper's ownership policy.
    .PARAMETER parameters
        BcContainerHelper removal parameters, including the assigned containerName.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable] $parameters
    )

    if ($parameters.containerName -cne (Get-BuildContainerName)) {
        throw "Container '$($parameters.containerName)' is not assigned to this AL-Go build job."
    }
    $ownershipParameters = Get-BuildContainerParameters -forRemoval
    Remove-BcContainer @parameters @ownershipParameters
}

Export-ModuleMember -Function Initialize-BuildResources, Get-BuildContainerName, Get-OwnedBuildContainer, Get-BuildContainerParameters, Remove-BuildContainer
