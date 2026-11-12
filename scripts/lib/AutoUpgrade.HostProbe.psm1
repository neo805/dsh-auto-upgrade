#requires -Version 7.0
<#
.SYNOPSIS
    Authenticated host probes that run while a candidate Web host is still alive.

.DESCRIPTION
    The HTTP boot marker only proves that a server is listening. This module attaches to
    the same process through its token-bearing URL and asks the live host what it actually
    loaded. The result is deliberately small and free of credentials: it is evidence for a
    later A/B comparison, not a secret-bearing transcript.

    `pluginInventory/list` is the strongest zero-model host fact exposed by the current
    Web API. It reports entry ids, module names, enabled state and fiber phase. It does not
    enumerate individual tools, so callers must not label this evidence as tool-level A/B.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

function Get-AutoUpgradeSafeBaseUri {
    <# .SYNOPSIS  Strip query and fragment so tokens never enter a request target. #>
    param([Parameter(Mandatory = $true)][string]$Url)
    $uri = [uri]$Url
    if ($uri.Scheme -notin @('http', 'https')) { throw "host probe: unsupported URL scheme '$($uri.Scheme)'" }
    return "$($uri.Scheme)://$($uri.Authority)"
}

function ConvertTo-AutoUpgradeHostProbeEntry {
    <# .SYNOPSIS  Keep only stable inventory fields, sorted for later comparison. #>
    param([AllowNull()]$Entry)
    if ($null -eq $Entry) { return $null }
    $entryId = [string]$Entry.entryId
    if ([string]::IsNullOrWhiteSpace($entryId)) { return $null }
    return [ordered]@{
        entryId    = $entryId
        moduleName = [string]$Entry.moduleName
        enabled    = [bool]$Entry.enabled
        fiberPhase = [string]$Entry.fiberPhase
    }
}

function Invoke-AutoUpgradeHostRpcProbe {
    <#
    .SYNOPSIS  Attach to a live Web host and capture its plugin inventory.
    .DESCRIPTION  GETs the token URL first (which establishes the host's session cookie),
                  then POSTs one `pluginInventory/list` client-request. Any transport,
                  authentication or RPC error fails the probe closed. The returned object
                  contains no token, cookie or raw response body.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [ValidateRange(1, 120)][int]$TimeoutSeconds = 10
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = [ordered]@{
        schemaVersion = 1
        kind          = 'host-rpc'
        ok            = $false
        status        = 'failed'
        endpoint      = 'pluginInventory/list'
        durationMs    = 0
        entryCount    = 0
        activeCount   = 0
        entries       = @()
        error         = $null
    }
    try {
        $baseUri = Get-AutoUpgradeSafeBaseUri -Url $Url
        $session = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
        $boot = Invoke-WebRequest -Uri $Url -WebSession $session -SkipHttpErrorCheck -TimeoutSec $TimeoutSeconds
        if ([int]$boot.StatusCode -notin @(200, 401)) {
            throw "host probe: boot URL returned HTTP $([int]$boot.StatusCode)"
        }
        $rpcId = [guid]::NewGuid().ToString()
        $envelope = [ordered]@{
            type    = 'client-request'
            rpcId   = $rpcId
            method  = 'pluginInventory/list'
            payload = [ordered]@{ args = [ordered]@{} }
        }
        $body = ConvertTo-Json -InputObject $envelope -Depth 12 -Compress
        $response = Invoke-WebRequest -Uri "$baseUri/api/pluginInventory/list" -Method Post `
            -WebSession $session -ContentType 'application/json' -Body $body `
            -SkipHttpErrorCheck -TimeoutSec $TimeoutSeconds
        if ([int]$response.StatusCode -ne 200) {
            throw "host probe: pluginInventory/list returned HTTP $([int]$response.StatusCode)"
        }
        $document = $response.Content | ConvertFrom-Json -Depth 64
        if ([string]$document.rpcId -cne $rpcId) {
            throw 'host probe: RPC response id does not match the request'
        }
        $rpcResult = $document.result
        if ($null -eq $rpcResult -or -not [bool]$rpcResult.ok) {
            $rpcError = if ($null -ne $rpcResult) { [string]$rpcResult.error } else { 'missing result' }
            throw "host probe: pluginInventory/list was rejected: $rpcError"
        }
        $value = $rpcResult.value
        $rawEntries = @($value.entries)
        $entries = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in $rawEntries) {
            $normalized = ConvertTo-AutoUpgradeHostProbeEntry -Entry $entry
            if ($null -ne $normalized) { $entries.Add($normalized) }
        }
        $sorted = @($entries | Sort-Object -Property @{ Expression = { [string]$_.entryId } })
        $result.entries = @($sorted)
        $result.entryCount = $sorted.Count
        $result.activeCount = @($sorted | Where-Object { [bool]$_.enabled }).Count
        $result.ok = $true
        $result.status = 'passed'
        return [pscustomobject]$result
    } catch {
        $result.error = ConvertTo-AutoUpgradeSafeText -Text $_.Exception.Message -DshHome $env:DSH_HOME
        return [pscustomobject]$result
    } finally {
        $watch.Stop()
        $result.durationMs = [int]$watch.ElapsedMilliseconds
    }
}

Export-ModuleMember -Function @('Invoke-AutoUpgradeHostRpcProbe', 'Get-AutoUpgradeSafeBaseUri')