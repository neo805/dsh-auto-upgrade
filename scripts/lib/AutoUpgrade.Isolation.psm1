#requires -Version 7.0
<#
.SYNOPSIS  Pure bundle-isolation planning for a core candidate.

.DESCRIPTION  Minimal isolation needs two facts that must not be guessed: which loader
              entry ids belong to a declared profile bundle, and which entries are still
              enabled in each probe. This module parses a `dsh --dump-config` document,
              maps bundle package names to entry ids, and plans bounded batches. It never
              executes a host or writes a profile.
#>

Set-StrictMode -Version Latest

function ConvertFrom-AutoUpgradeConfigText {
    <# .SYNOPSIS Parse top-level loader entries from `dsh --dump-config` text. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $entries = [System.Collections.Generic.List[object]]::new()
    $currentId = $null
    $currentName = $null
    $flush = {
        if ($null -ne $currentId -and -not [string]::IsNullOrWhiteSpace($currentName)) {
            $entries.Add([pscustomobject]@{ id = [string]$currentId; name = [string]$currentName })
        }
    }
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^- id:\s*(?<value>.+?)\s*$') {
            & $flush
            $currentId = $Matches['value'].Trim().Trim("'").Trim('"')
            $currentName = $null
            continue
        }
        if ($null -ne $currentId -and $line -match '^\s+name:\s*(?<value>.+?)\s*$') {
            $currentName = $Matches['value'].Trim().Trim("'").Trim('"')
        }
    }
    & $flush
    if ($entries.Count -eq 0) { throw 'auto-upgrade config text contains no entries' }
    return @($entries)
}

function Get-AutoUpgradeBundleEntryGroups {
    <#
    .SYNOPSIS  Map declared profile bundles to loader entry ids.
    .DESCRIPTION  A bundle owns its exact package name and every entry whose name is a
                  subpath of that package. Unmapped entries are reported separately; a
                  declared bundle with no entry is returned in `missing` so the caller can
                  fail closed instead of silently enabling an untested bundle.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Entries,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles
    )

    $mapped = [System.Collections.Generic.List[object]]::new()
    $missing = [System.Collections.Generic.List[string]]::new()
    $matchedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($bundle in @($Bundles)) {
        $ids = [System.Collections.Generic.List[string]]::new()
        foreach ($entry in @($Entries)) {
            $name = [string]$entry.name
            if ($name -ceq $bundle -or $name.StartsWith($bundle + '/', [System.StringComparison]::Ordinal)) {
                $id = [string]$entry.id
                if (-not $ids.Contains($id)) { $ids.Add($id) }
                $null = $matchedIds.Add($id)
            }
        }
        if ($ids.Count -eq 0) {
            $missing.Add([string]$bundle)
        } else {
            $mapped.Add([pscustomobject]@{ bundle = [string]$bundle; ids = @($ids) })
        }
    }
    $unmapped = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Entries)) {
        $id = [string]$entry.id
        if (-not $matchedIds.Contains($id) -and -not $unmapped.Contains($id)) { $unmapped.Add($id) }
    }
    return [pscustomobject]@{
        mapped   = @($mapped)
        unmapped = @($unmapped)
        missing  = @($missing)
    }
}

function Get-AutoUpgradeIsolatableBundles {
    <#
    .SYNOPSIS  Split declared bundles into platform infrastructure and isolatable plugins.
    .DESCRIPTION  The base and web-app bundles are the profile runtime, not third-party
                  plugins. Disabling them would make the all-disabled baseline unbootable,
                  so they always stay enabled. Every other declared bundle is a candidate
                  for isolation and is returned in the caller's original order.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [string[]]$KeepBundles = @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app')
    )

    $keep = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($name in @($KeepBundles)) { $null = $keep.Add([string]$name) }
    $isolatable = [System.Collections.Generic.List[string]]::new()
    $kept = [System.Collections.Generic.List[string]]::new()
    foreach ($bundle in @($Bundles)) {
        if ($keep.Contains([string]$bundle)) {
            if (-not $kept.Contains([string]$bundle)) { $kept.Add([string]$bundle) }
        } elseif (-not $isolatable.Contains([string]$bundle)) {
            $isolatable.Add([string]$bundle)
        }
    }
    return [pscustomobject]@{
        bundles = @($isolatable)
        kept    = @($kept)
    }
}

function Split-AutoUpgradeIsolationBundles {
    <#
    .SYNOPSIS  Separate bundles that have a loader entry from declared-but-inactive bundles.
    .DESCRIPTION  A bundle can be declared in `dsh.profile.bundles` yet absent from the merged
                  config because a patch disabled it. It is not part of the running candidate,
                  so it must be reported as inactive instead of failing the whole isolation run
                  or being silently treated as tested.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$MissingBundles
    )

    $missing = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($name in @($MissingBundles)) { $null = $missing.Add([string]$name) }
    $active = [System.Collections.Generic.List[string]]::new()
    $inactive = [System.Collections.Generic.List[string]]::new()
    foreach ($bundle in @($Bundles)) {
        if ($missing.Contains([string]$bundle)) { $inactive.Add([string]$bundle) }
        else { $active.Add([string]$bundle) }
    }
    return [pscustomobject]@{ active = @($active); inactive = @($inactive) }
}

function New-AutoUpgradeIsolationBatches {
    <# .SYNOPSIS Split bundles into ordered batches of at most five. #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [ValidateRange(1, 5)][int]$BatchSize = 5
    )

    $batches = [System.Collections.Generic.List[object]]::new()
    $current = [System.Collections.Generic.List[string]]::new()
    foreach ($bundle in @($Bundles)) {
        $current.Add([string]$bundle)
        if ($current.Count -eq $BatchSize) {
            $batches.Add([string[]]$current.ToArray())
            $current.Clear()
        }
    }
    if ($current.Count -gt 0) { $batches.Add([string[]]$current.ToArray()) }
    return ,@($batches)
}

function Get-AutoUpgradeIsolationEntryIds {
    <# .SYNOPSIS Entry ids covered by the supplied enabled bundles. #>
    param(
        [Parameter(Mandatory = $true)]$Groups,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$EnabledBundles
    )

    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($bundle in @($EnabledBundles)) {
        $group = @($Groups.mapped | Where-Object { $_.bundle -ceq $bundle }) | Select-Object -First 1
        if ($null -eq $group) { throw "isolation: enabled bundle has no entry mapping: $bundle" }
        foreach ($id in @($group.ids)) {
            if (-not $ids.Contains([string]$id)) { $ids.Add([string]$id) }
        }
    }
    # Return an array even when no bundle is enabled. `@($emptyList)` would enumerate to
    # $null and the caller would pass a null value to a mandatory array parameter.
    return ,@($ids.ToArray())
}

function Get-AutoUpgradeDisabledEntryIds {
    <# .SYNOPSIS Entry ids outside the enabled set, in original order. #>
    param(
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][string[]]$AllEntryIds,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][string[]]$EnabledEntryIds
    )

    $enabled = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($id in @($EnabledEntryIds)) { $null = $enabled.Add([string]$id) }
    $disabled = [System.Collections.Generic.List[string]]::new()
    foreach ($id in @($AllEntryIds)) {
        if (-not $enabled.Contains([string]$id)) { $disabled.Add([string]$id) }
    }
    return ,@($disabled.ToArray())
}

function Invoke-AutoUpgradeBundleIsolation {
    <#
    .SYNOPSIS  Find the smallest set of bundles that cannot boot the candidate.
    .DESCRIPTION  Starts from an all-disabled baseline, enables bundles in bounded batches,
                  and splits a failing batch down to individual bundles. If individually
                  healthy bundles still fail together, the whole batch is marked failed:
                  the result is safe (the final probe must pass) even when the failure is
                  an interaction rather than one plugin. The probe scriptblock receives the
                  enabled bundle names and must return a truthy value for a successful boot.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [Parameter(Mandatory = $true)]$Groups,
        [ValidateRange(1, 5)][int]$BatchSize = 5,
        [Parameter(Mandatory = $true)][scriptblock]$Probe
    )

    foreach ($bundle in @($Bundles)) {
        if (@($Groups.missing) -contains $bundle) { throw "isolation: bundle has no entry mapping: $bundle" }
    }
    $probes = [System.Collections.Generic.List[object]]::new()
    $enabled = [System.Collections.Generic.List[string]]::new()
    $failed = [System.Collections.Generic.List[string]]::new()

    $run = {
        param([string[]]$Trial, [string]$Phase)
        $ok = [bool](& $Probe $Trial)
        $probes.Add([ordered]@{
                phase   = $Phase
                bundles = @($Trial)
                ok      = $ok
            })
        return $ok
    }

    if (-not (& $run @() 'baseline')) {
        throw 'isolation: baseline boot with all profile bundles disabled failed'
    }
    $batchList = New-AutoUpgradeIsolationBatches -Bundles $Bundles -BatchSize $BatchSize
    foreach ($batch in @($batchList)) {
        $trial = @($enabled) + @($batch)
        if (& $run $trial 'batch') {
            foreach ($name in @($batch)) { $enabled.Add([string]$name) }
            continue
        }

        $batchFailed = [System.Collections.Generic.List[string]]::new()
        foreach ($name in @($batch)) {
            $single = @($enabled) + @($name)
            if (& $run $single 'single') {
                $enabled.Add([string]$name)
            } else {
                $batchFailed.Add([string]$name)
            }
        }
        # A batch can fail only when two individually healthy bundles meet. Re-probe
        # the accumulating enabled set; if it still fails, disable the whole batch.
        if (-not (& $run @($enabled) 'batch-confirm')) {
            foreach ($name in @($batch)) {
                if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
                $null = $enabled.Remove([string]$name)
            }
            foreach ($name in @($batchFailed)) {
                if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
            }
        } else {
            foreach ($name in @($batchFailed)) {
                if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
            }
        }
    }
    if (-not (& $run @($enabled) 'final')) {
        throw 'isolation: final boot with the selected bundles failed'
    }
    return [pscustomobject]@{
        enabled = @($enabled)
        failed  = @($failed)
        probes  = @($probes)
    }
}

function Invoke-AutoUpgradeStagedActivation {
    <#
    .SYNOPSIS  Prove a live profile boots with every isolatable bundle staged in bounded batches.
    .DESCRIPTION  Pure orchestration around Invoke-AutoUpgradeBundleIsolation. The caller
                  supplies the overlay writer and the boot probe, so this function never
                  knows how a host is started or where live state lives. The baseline
                  disables every isolatable bundle; each batch re-enables at most five.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ConfigText,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [ValidateRange(1, 5)][int]$BatchSize = 5,
        [Parameter(Mandatory = $true)][scriptblock]$OverlayWriter,
        [Parameter(Mandatory = $true)][scriptblock]$BootProbe
    )

    $entries = @(ConvertFrom-AutoUpgradeConfigText -Text $ConfigText)
    $isolatable = Get-AutoUpgradeIsolatableBundles -Bundles $Bundles
    $groups = Get-AutoUpgradeBundleEntryGroups -Entries $entries -Bundles @($isolatable.bundles)
    $selection = Split-AutoUpgradeIsolationBundles -Bundles @($isolatable.bundles) -MissingBundles @($groups.missing)
    $active = @($selection.active)
    $allBundleIds = @($groups.mapped | ForEach-Object { @($_.ids) })
    $hasSchedule = @($entries | Where-Object { [string]$_.id -eq 'schedule' }).Count -gt 0

    $probe = {
        param([string[]]$enabledBundles)
        $enabledIds = Get-AutoUpgradeIsolationEntryIds -Groups $groups -EnabledBundles $enabledBundles
        $disabledIds = Get-AutoUpgradeDisabledEntryIds -AllEntryIds $allBundleIds -EnabledEntryIds $enabledIds
        $overlayIds = @($disabledIds)
        if ($hasSchedule) { $overlayIds = @('schedule') + $overlayIds }
        $patchPaths = @()
        if ($overlayIds.Count -gt 0) {
            $patchPaths = @(& $OverlayWriter $overlayIds)
        }
        return [bool](& $BootProbe $patchPaths)
    }

    $result = Invoke-AutoUpgradeBundleIsolation -Bundles $active -Groups $groups -BatchSize $BatchSize -Probe $probe
    return [pscustomobject]@{
        declared  = @($Bundles)
        active    = @($active)
        enabled   = @($result.enabled)
        failed    = @($result.failed)
        probes    = @($result.probes)
        kept      = @($isolatable.kept)
        inactive  = @($selection.inactive)
    }
}

Export-ModuleMember -Function @(
    'ConvertFrom-AutoUpgradeConfigText'
    'Get-AutoUpgradeBundleEntryGroups'
    'Get-AutoUpgradeIsolatableBundles'
    'Split-AutoUpgradeIsolationBundles'
    'New-AutoUpgradeIsolationBatches'
    'Get-AutoUpgradeIsolationEntryIds'
    'Get-AutoUpgradeDisabledEntryIds'
    'Invoke-AutoUpgradeBundleIsolation'
    'Invoke-AutoUpgradeStagedActivation'
)
