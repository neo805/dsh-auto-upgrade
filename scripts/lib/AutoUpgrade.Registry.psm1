#requires -Version 7.0
<#
.SYNOPSIS
    Bounded npm dist-tag lookup with a monotonic global deadline.

.DESCRIPTION
    The caller supplies the clock and the HTTP querier so tests can prove budget
    behaviour without a network. Results stay aligned with the input order even
    when the budget runs out; an unqueried package is never reported as success.
#>

Set-StrictMode -Version Latest

function ConvertTo-RegistryUri {
    param([string]$Registry, [string]$Package)
    $encoded = [uri]::EscapeDataString($Package).Replace('%40', '@')
    switch ($Registry) {
        'npmjs' { return "https://registry.npmjs.org/-/package/$encoded/dist-tags" }
        'npmmirror' { return "https://registry.npmmirror.com/-/package/$encoded/dist-tags" }
        default { throw "unknown registry '$Registry'" }
    }
}

function Invoke-AutoUpgradeRegistryScan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Packages,
        [Parameter(Mandatory = $true)][int]$BudgetMs,
        [Parameter(Mandatory = $true)][scriptblock]$NowUtc,
        [Parameter(Mandatory = $true)][scriptblock]$RegistryQuerier
    )

    if ($BudgetMs -lt 1) { throw 'registry budget must be positive' }
    $deadline = ([DateTimeOffset](& $NowUtc)).ToUniversalTime().AddMilliseconds($BudgetMs)
    $results = [System.Collections.Generic.List[object]]::new()
    $cache = @{}

    foreach ($package in $Packages) {
        $package = [string]$package
        if ($cache.ContainsKey($package)) {
            $cached = $cache[$package]
            $results.Add([pscustomobject]@{
                    package = $package; selectedRegistry = $cached.selectedRegistry
                    tags = $cached.tags; attempts = @(); cacheHit = $true
                    registryUnavailable = $cached.registryUnavailable; reasonCode = $cached.reasonCode
                })
            continue
        }

        $now = ([DateTimeOffset](& $NowUtc)).ToUniversalTime()
        $remainingMs = [int][Math]::Floor(($deadline - $now).TotalMilliseconds)
        if ($remainingMs -le 0) {
            $entry = [pscustomobject]@{
                package = $package; selectedRegistry = $null; tags = $null; attempts = @()
                cacheHit = $false; registryUnavailable = $true; reasonCode = 'REGISTRY_BUDGET_EXHAUSTED'
            }
            $cache[$package] = $entry
            $results.Add($entry)
            continue
        }

        $attempts = [System.Collections.Generic.List[object]]::new()
        $selected = $null
        $tags = $null
        foreach ($registry in @('npmjs', 'npmmirror')) {
            $now = ([DateTimeOffset](& $NowUtc)).ToUniversalTime()
            $remainingMs = [int][Math]::Floor(($deadline - $now).TotalMilliseconds)
            if ($remainingMs -le 0) { break }
            $timeoutMs = [int][Math]::Max(1, $remainingMs)
            $uri = ConvertTo-RegistryUri -Registry $registry -Package $package
            try {
                $value = & $RegistryQuerier $registry $uri $timeoutMs
                if ($null -ne $value) {
                    $tags = $value
                    $selected = $registry
                    $attempts.Add([pscustomobject]@{ registry = $registry; ok = $true })
                    break
                }
                $attempts.Add([pscustomobject]@{ registry = $registry; ok = $false })
            } catch {
                $attempts.Add([pscustomobject]@{ registry = $registry; ok = $false })
            }
        }

        $reason = if ($null -ne $selected) {
            $null
        } elseif (([DateTimeOffset](& $NowUtc)).ToUniversalTime() -ge $deadline) {
            'REGISTRY_BUDGET_EXHAUSTED'
        } else {
            'REGISTRY_UNAVAILABLE'
        }
        $entry = [pscustomobject]@{
            package = $package; selectedRegistry = $selected; tags = $tags
            attempts = @($attempts); cacheHit = $false
            registryUnavailable = $null -eq $selected; reasonCode = $reason
        }
        $cache[$package] = $entry
        $results.Add($entry)
    }

    return $results.ToArray()
}

Export-ModuleMember -Function @('Invoke-AutoUpgradeRegistryScan')
