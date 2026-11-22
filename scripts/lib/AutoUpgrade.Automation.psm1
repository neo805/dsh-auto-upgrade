#requires -Version 7.0
<#
.SYNOPSIS
    Plan and reconcile the two auto-upgrade duty tasks through an injected scheduler.

.DESCRIPTION
    This module never calls a real scheduler. The caller supplies a scheduler port
    with List/Create/Update/Delete. Dry run is the default. Confirm persists only
    after every scheduler mutation succeeds, and removes tasks this invocation
    created if a later step fails.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

function Get-AutomationState {
    param([string]$StatePath)
    if ([string]::IsNullOrWhiteSpace($StatePath) -or -not (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
        return [ordered]@{}
    }
    $raw = Get-Content -LiteralPath $StatePath -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) { return [ordered]@{} }
    $state = $raw | ConvertFrom-Json -AsHashtable
    if ($state -isnot [System.Collections.IDictionary]) {
        throw 'automation state must be a JSON object'
    }
    return $state
}

function Get-AutomationScheduleValue {
    param($Policy, [string]$Name, [string]$Default)
    if ($null -eq $Policy -or $null -eq $Policy.schedule) { return $Default }
    $schedule = $Policy.schedule
    $value = if ($schedule -is [System.Collections.IDictionary]) {
        if ($schedule.Contains($Name)) { $schedule[$Name] } else { $null }
    } else {
        $property = $schedule.PSObject.Properties[$Name]
        if ($null -ne $property) { $property.Value } else { $null }
    }
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) { return $Default }
    return [string]$value
}

function New-AutoUpgradeAutomationPlan {
    param([Parameter(Mandatory = $true)]$Policy)
    $lightCron = Get-AutomationScheduleValue -Policy $Policy -Name 'lightCron' -Default '5 18 * * *'
    $deepCron = Get-AutomationScheduleValue -Policy $Policy -Name 'deepCron' -Default '5 3 * * 1'
    $timezone = Get-AutomationScheduleValue -Policy $Policy -Name 'timezone' -Default 'Asia/Shanghai'
    $dutySession = Get-AutomationScheduleValue -Policy $Policy -Name 'dutySession' -Default 'dedicated'
    return [ordered]@{
        target = 'new_once'
        dutySession = $dutySession
        timezone = $timezone
        policySnapshot = [ordered]@{
            lightCron = $lightCron; deepCron = $deepCron
            timezone = $timezone; dutySession = $dutySession
        }
        tasks = @(
            [ordered]@{
                id = 'dsh-auto-upgrade-light'
                kind = 'light'
                cron = $lightCron
                timezone = $timezone
                target = 'new_once'
                title = 'DSH auto-upgrade light scan'
                prompt = 'Run the DSH auto-upgrade light scan. Read-only unless policy and evidence authorise a change.'
            },
            [ordered]@{
                id = 'dsh-auto-upgrade-deep'
                kind = 'deep'
                cron = $deepCron
                timezone = $timezone
                target = 'new_once'
                title = 'DSH auto-upgrade deep judgment'
                prompt = 'Run the DSH auto-upgrade deep judgment. Keep destructive or production changes behind explicit approval.'
            }
        )
    }
}

function Remove-AutomationCreatedTasks {
    param($Scheduler, [string[]]$Ids = @())
    $failures = [System.Collections.Generic.List[string]]::new()
    foreach ($id in @($Ids)) {
        try { & $Scheduler.Delete $id } catch {
            $failures.Add("${id}: $($_.Exception.Message)")
        }
    }
    return @($failures)
}

function Invoke-AutoUpgradeAutomationBootstrap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Policy,
        [Parameter(Mandatory = $true)][string]$StatePath,
        [Parameter(Mandatory = $true)]$Scheduler,
        [switch]$Confirm
    )

    $result = [ordered]@{
        ok = $false
        canSwitch = $false
        reasonCode = $null
        error = $null
        manualCommand = $null
        plan = $null
        changed = $false
        created = @()
        updated = @()
        statePath = $StatePath
        cleanupFailures = @()
        orphanRisk = $false
    }
    $created = [System.Collections.Generic.List[string]]::new()

    try {
        $plan = New-AutoUpgradeAutomationPlan -Policy $Policy
        $result.plan = $plan
        if (-not $Confirm) {
            $result.ok = $true
            return [pscustomobject]$result
        }

        $state = Get-AutomationState -StatePath $StatePath
        $existing = @(& $Scheduler.List)
        $owned = @()
        $updated = [System.Collections.Generic.List[string]]::new()
        try {
            foreach ($task in @($plan.tasks)) {
                $same = @($existing | Where-Object { [string]$_.id -eq [string]$task.id })
                if ($same.Count -eq 0) {
                    & $Scheduler.Create $task
                    $created.Add([string]$task.id)
                } else {
                    $current = $same[0]
                    if ([string]$current.cron -ne [string]$task.cron -or
                        [string]$current.timezone -ne [string]$task.timezone -or
                        [string]$current.target -ne [string]$task.target) {
                        & $Scheduler.Update $task
                        $updated.Add([string]$task.id)
                    }
                }
                $owned += $task
            }
        } catch {
            $cleanup = @(Remove-AutomationCreatedTasks -Scheduler $Scheduler -Ids @($created))
            $result.cleanupFailures = $cleanup
            $result.orphanRisk = ($cleanup.Count -gt 0)
            $result.reasonCode = 'AUTOMATION_REBUILD_FAILED'
            $result.canSwitch = $false
            $result.error = "automation bootstrap failed: $($_.Exception.Message)"
            $result.manualCommand = "pwsh -File scripts/Invoke-AutoUpgradeAutomation.ps1 -StatePath '$StatePath' -Confirm"
            return [pscustomobject]$result
        }

        $state['automation'] = [ordered]@{
            policySnapshot = $plan.policySnapshot
            ownedTasks = @($owned)
            target = $plan.target
            dutySession = $plan.dutySession
        }
        if (-not $state.Contains('windowAnchors')) { $state['windowAnchors'] = [ordered]@{} }
        $json = $state | ConvertTo-Json -Depth 12
        Write-TextAtomic -Path $StatePath -Text $json
        $result.ok = $true
        $result.canSwitch = $true
        $result.changed = ($created.Count + $updated.Count) -gt 0
        $result.created = @($created)
        $result.updated = @($updated)
        return [pscustomobject]$result
    } catch {
        $cleanup = @(Remove-AutomationCreatedTasks -Scheduler $Scheduler -Ids @($created))
        $result.cleanupFailures = $cleanup
        $result.orphanRisk = ($cleanup.Count -gt 0)
        $result.reasonCode = if ($result.reasonCode) { $result.reasonCode } else { 'AUTOMATION_REBUILD_FAILED' }
        $result.canSwitch = $false
        $result.error = "automation bootstrap failed: $($_.Exception.Message)"
        $result.manualCommand = "pwsh -File scripts/Invoke-AutoUpgradeAutomation.ps1 -StatePath '$StatePath' -Confirm"
        return [pscustomobject]$result
    }
}

function New-AutoUpgradeWindowClaim {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowNull()]$State,
        [Parameter(Mandatory = $true)][string]$WindowKey,
        [Parameter(Mandatory = $true)][string]$Kind
    )
    if ($null -eq $State) { $state = [ordered]@{} }
    elseif ($State -is [System.Collections.IDictionary]) { $state = $State }
    else { $state = [ordered]@{} }

    $anchors = [ordered]@{}
    $rawAnchors = if ($state.Contains('windowAnchors')) { $state['windowAnchors'] } else { $null }
    if ($rawAnchors -is [System.Collections.IDictionary]) {
        foreach ($key in $rawAnchors.Keys) { $anchors[[string]$key] = $rawAnchors[$key] }
    }
    $claimKey = "$Kind|$WindowKey"
    $shouldRun = -not $anchors.Contains($claimKey)
    if ($shouldRun) { $anchors[$claimKey] = [ordered]@{ windowKey = $WindowKey; kind = $Kind } }
    $state['windowAnchors'] = $anchors
    return [pscustomobject]@{ shouldRun = $shouldRun; state = $state; claimKey = $claimKey }
}

Export-ModuleMember -Function @('New-AutoUpgradeAutomationPlan', 'Invoke-AutoUpgradeAutomationBootstrap', 'New-AutoUpgradeWindowClaim')
