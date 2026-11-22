#requires -Version 7.0
<#
.SYNOPSIS
    Plan or reconcile DSH auto-upgrade duty tasks.

.DESCRIPTION
    Dry run is the default and performs no scheduler calls. Confirm requires an
    explicitly supplied scheduler port module; this entry never guesses at or
    creates a real scheduled task on its own.
#>
param(
    [string]$StatePath,
    [string]$DshHome,
    [string]$SchedulerModule,
    [switch]$Confirm
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'lib/AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $here 'lib/AutoUpgrade.Automation.psm1') -Force

$exitCode = 0
try {
    $homeDir = if (-not [string]::IsNullOrWhiteSpace($DshHome)) {
        (Resolve-Path -LiteralPath $DshHome -ErrorAction Stop).Path
    } elseif (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) {
        $env:DSH_HOME
    } else {
        Join-Path $HOME '.dsh'
    }
    if ([string]::IsNullOrWhiteSpace($StatePath)) {
        $StatePath = Join-Path $homeDir 'auto-upgrade/state.json'
    }
    $config = Get-AutoUpgradeConfig -DshHome $homeDir

    $scheduler = @{}
    if ($Confirm) {
        if ([string]::IsNullOrWhiteSpace($SchedulerModule)) {
            throw 'Confirm requires -SchedulerModule with Get-AutoUpgradeSchedulerPort; this entry does not create real tasks by itself'
        }
        Import-Module (Resolve-Path -LiteralPath $SchedulerModule -ErrorAction Stop).Path -Force
        $factory = Get-Command Get-AutoUpgradeSchedulerPort -ErrorAction Stop
        $scheduler = & $factory
        foreach ($method in @('List', 'Create', 'Update', 'Delete')) {
            if ($null -eq $scheduler.$method) { throw "scheduler port is missing '$method'" }
        }
    }

    $result = Invoke-AutoUpgradeAutomationBootstrap -Policy $config -StatePath $StatePath -Scheduler $scheduler -Confirm:$Confirm
    if (-not [bool]$result.ok) { $exitCode = 2 }
    $result | ConvertTo-Json -Depth 12 -Compress
} catch {
    $exitCode = 1
    [ordered]@{
        ok = $false; reasonCode = 'AUTOMATION_BOOTSTRAP_ERROR'; canSwitch = $false
        error = $_.Exception.Message
    } | ConvertTo-Json -Compress
}
exit $exitCode
