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

function Get-AutoUpgradeIsolationEvidenceField {
    param([AllowNull()]$Value, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        if ($Value.Contains($Name)) { return $Value[$Name] }
        return $null
    }
    $property = $Value.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Get-AutoUpgradeIsolationDecision {
    <#
    .SYNOPSIS  Decide whether a failed boot is worth isolating, and name the cause.
    .DESCRIPTION  Isolation costs one boot per batch, so it must be evidence-driven: only a
                  failure whose dead entries the host named is a candidate. A timeout, a
                  missing marker or a generic crash has no bundle to disable, and isolating
                  it would hide a real candidate defect behind a quietly disabled plugin.
    #>
    param(
        [AllowNull()]$BootGate,
        [switch]$AlreadyIsolated
    )
    $ok = Get-AutoUpgradeIsolationEvidenceField -Value $BootGate -Name 'ok'
    if ($null -eq $BootGate) { return [pscustomobject]@{ warranted = $false; reasonKind = $null; entries = @(); refusalClass = $null } }
    if ([bool]$ok) { return [pscustomobject]@{ warranted = $false; reasonKind = 'boot-passed'; entries = @(); refusalClass = $null } }
    if ($AlreadyIsolated) { return [pscustomobject]@{ warranted = $false; reasonKind = 'already-isolated'; entries = @(); refusalClass = $null } }
    $failures = @(Get-AutoUpgradeIsolationEvidenceField -Value $BootGate -Name 'failingEntries' | Where-Object { $null -ne $_ })
    if ($failures.Count -eq 0) {
        return [pscustomobject]@{ warranted = $false; reasonKind = 'unattributed'; entries = @(); refusalClass = $null }
    }
    $entries = @($failures | ForEach-Object { [string](Get-AutoUpgradeIsolationEvidenceField -Value $_ -Name 'entry') } | Where-Object { $_ -ne '' })
    $refusalClass = [string](Get-AutoUpgradeIsolationEvidenceField -Value $BootGate -Name 'refusalClass')
    if ([string]::IsNullOrWhiteSpace($refusalClass)) {
        $refusalClass = [string](Get-AutoUpgradeIsolationEvidenceField -Value $failures[0] -Name 'refusalClass')
    }
    return [pscustomobject]@{
        warranted    = $entries.Count -gt 0
        reasonKind   = if ($entries.Count -gt 0) { 'attributed-refusal' } else { 'unattributed' }
        entries      = $entries
        refusalClass = if ([string]::IsNullOrWhiteSpace($refusalClass)) { $null } else { $refusalClass }
    }
}

function Get-AutoUpgradeVerifyNextActions {
    <#
    .SYNOPSIS  Turn gate evidence into the operator's actual choices.
    .DESCRIPTION  A failed boot that names a refusing plugin has a decision, not a mystery:
                  isolate that plugin and finish the core upgrade, or stay on the current
                  core until the plugin ships a compatible build. Both are returned in
                  priority order with a runnable command, because an option that the operator
                  has to reconstruct from a report is an option that does not exist.
    #>
    param(
        [AllowNull()]$BootGate,
        [switch]$IsCore,
        [string]$Profile = 'web',
        [string]$Spec,
        [switch]$Isolated,
        [AllowEmptyCollection()][string[]]$DisabledEntryIds = @(),
        [string]$ScriptRoot = '$env:DSH_HOME/auto-upgrade/scripts',
        [string]$DshHome = '$env:DSH_HOME'
    )
    $actions = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $BootGate) { return @() }
    $ok = Get-AutoUpgradeIsolationEvidenceField -Value $BootGate -Name 'ok'
    if ($null -ne $BootGate -and [bool]$ok) { return @() }

    if ($Isolated -or $DisabledEntryIds.Count -gt 0) {
        $disabledText = if ($DisabledEntryIds.Count -gt 0) { $DisabledEntryIds -join ', ' } else { '(none recorded)' }
        $actions.Add([ordered]@{
                action      = 'review-disabled-bundles'
                priority    = 1
                command     = $null
                consequence = "候选 core 通过隔离验证；被写成 disabled: true 的条目：$disabledText。提升前请确认这些插件在目标版本下确实不可用（版本契约或声明面），并记录在变更说明里。"
            })
        return @($actions)
    }

    $decision = Get-AutoUpgradeIsolationDecision -BootGate $BootGate
    if (-not $decision.warranted) {
        $actions.Add([ordered]@{
                action      = 'rerun-and-inspect'
                priority    = 1
                command     = $null
                consequence = '闸门失败但没有可归因的条目；先看 stderr/startupLogs 证据，不要用禁用插件掩盖候选缺陷。'
            })
        return @($actions)
    }

    $entryText = $decision.entries -join ', '
    $specText = if ([string]::IsNullOrWhiteSpace($Spec)) { '<spec>' } else { $Spec }
    $isolateCommand = "pwsh -File $ScriptRoot/Invoke-AutoUpgradeVerify.ps1 -DshHome $DshHome -Profile $Profile -TargetType Core -Plugin '@deepseek-ai/dsh' -Spec '$specText' -IsolateBundles"
    $actions.Add([ordered]@{
            action      = 'isolate-and-continue'
            priority    = 1
            command     = $isolateCommand
            consequence = "把 $entryText 写成候选 cordis.patch.yml 的 disabled: true，其余 bundle 分批验证后继续完成 core 升级；这些插件在目标版本下不会加载。"
        })
    $actions.Add([ordered]@{
            action      = 'hold-core'
            priority    = 2
            command     = $null
            consequence = "保持当前 core 不变，等 $entryText 发布兼容版本后再升级；生产 profile 不动，候选事务保留证据。"
        })
    return @($actions)
}

function Get-AutoUpgradePromoteNextActions {
    <#
    .SYNOPSIS  Name the one command that finishes a verified plugin promotion.
    .DESCRIPTION  A verified transaction still has to stop the host, switch, commit and restart.
                  A model that has to invent that chain writes its own promote helper and kills
                  whatever owns the port. The command below is the supported path: it preflights
                  the port owner, runs the whole chain in a hidden-console worker, and writes a
                  result file.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$TxnId,
        [string]$Profile = 'web',
        [int]$Port = 3080,
        [string]$ScriptRoot,
        [string]$DshHome
    )
    $root = if ([string]::IsNullOrWhiteSpace($ScriptRoot)) { $PSScriptRoot } else { $ScriptRoot }
    $script = Join-Path (Split-Path -Parent $root) 'Start-AutoUpgradeSelfPromote.ps1'
    $home = if ([string]::IsNullOrWhiteSpace($DshHome)) { '$env:DSH_HOME' } else { $DshHome }
    return @([ordered]@{
            id         = 'promote-verified-transaction'
            priority   = 1
            command    = "pwsh -NoProfile -File '$script' -DshHome '$home' -TxnId $TxnId -Profile $Profile -Port $Port -Wait"
            profile    = $Profile
            port       = $Port
            txnId      = $TxnId
            consequence = 'stops this Web host, switches, commits and restarts it silently; the page and other sessions on this host drop for 1-3 minutes'
        })
}
function Get-AutoUpgradeToolProbeNextActions {
    <#
    .SYNOPSIS  Turn "rehearsed but no tool A/B matrix" into a runnable chain.
    .DESCRIPTION  The matrix is a hard gate, so a rehearsed plugin transaction is not a
                  dead end: generate the plan, run the two hosts, re-verify the existing
                  candidate bytes with the matrix. The promotion precondition is its own
                  action because a host that holds the profile cannot be replaced from
                  inside that host.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$TxnId,
        [string]$Profile = 'web',
        [string]$Plugin,
        [string]$Spec,
        [string]$CandidatePath,
        [string]$ScriptRoot = '$env:DSH_HOME/auto-upgrade/scripts',
        [string]$DshHome = '$env:DSH_HOME',
        [bool]$ProfileInUse = $false
    )
    $specText = if ([string]::IsNullOrWhiteSpace($Spec)) { '<spec>' } else { $Spec }
    $pluginText = if ([string]::IsNullOrWhiteSpace($Plugin)) { '<plugin>' } else { $Plugin }
    $planPath = "<plan-$TxnId.json>"
    $reportPath = "<tool-ab-$TxnId.json>"
    $actions = [System.Collections.Generic.List[object]]::new()
    $actions.Add([ordered]@{
            action      = 'generate-tool-probe-plan'
            priority    = 1
            command     = "pwsh -File $ScriptRoot/New-AutoUpgradeToolProbePlan.ps1 -DshHome $DshHome -TxnId $TxnId -ProbesPath <probes.json> -OutPath '$planPath'"
            consequence = '闸门已通过但缺工具 A/B 矩阵，事务停留在 rehearsed。先写一份只读 probe 清单（id/tool/request），由脚本把 live profile 与 shadow 候选绑定成两个场景；不要手填哈希。'
        })
    $actions.Add([ordered]@{
            action      = 'run-tool-probe'
            priority    = 2
            command     = "pwsh -File $ScriptRoot/Invoke-AutoUpgradeHostToolProbe.ps1 -DshHome $DshHome -PlanPath '$planPath' -OutPath '$reportPath'"
            consequence = '依次启动两个隔离宿主（live 与候选）跑同一组只读工具，生成 tool-ab-v2 证据；不修改 live profile，也不停止正在运行的宿主。'
        })
    $actions.Add([ordered]@{
            action      = 'reverify-with-matrix'
            priority    = 3
            command     = "pwsh -File $ScriptRoot/Invoke-AutoUpgradeVerify.ps1 -DshHome $DshHome -Profile $Profile -TargetType Plugin -Plugin '$pluginText' -Spec '$specText' -SkipInstall -CandidatePath '<candidatePath>' -ToolProbePath '$reportPath'"
            consequence = '用同一份候选字节（-SkipInstall）重新过闸并把矩阵绑定到事务，verificationLevel 才能变成 verified；候选字节若已变化会被拒绝。'
        })
    if ($ProfileInUse) {
        $actions.Add([ordered]@{
                action      = 'stop-host-before-promote'
                priority    = 4
                command     = $null
                consequence = "profile '$Profile' 正被一个运行中的宿主占用，提升需要先停掉它。承载本次会话的宿主内无法完成 promote：停宿主前先征得用户同意（会中断该宿主上的会话），用 taskkill /T /F 停掉后执行 Switch，完成后用 scripts/Start-AutoUpgradeWebHost.ps1 无窗口重启宿主。"
            })
    }
    return @($actions)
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
    'Get-AutoUpgradeIsolationDecision'
    'Get-AutoUpgradeVerifyNextActions'
    'Get-AutoUpgradeToolProbeNextActions'
    'Get-AutoUpgradePromoteNextActions'
)
