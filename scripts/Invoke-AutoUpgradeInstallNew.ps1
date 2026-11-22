#requires -Version 7.0
<#
.SYNOPSIS
    Turn an explicitly named package into a candidate verification request.

.DESCRIPTION
    This is an orchestration entry, not a second installer. Planning is the default.
    Confirm forwards the exact package and spec to Invoke-AutoUpgradeVerify.ps1 with
    AddBundle; it never edits live production and never invokes a package manager.
#>
param(
    [string]$PackageName,
    [string]$Spec,
    [string]$DshHome,
    [string]$Profile = 'web',
    [string]$PolicyPath,
    [string]$DshCommand,
    [switch]$Confirm
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'lib/AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $here 'lib/AutoUpgrade.InstallNew.psm1') -Force

$exitCode = 0
try {
    $homeDir = if (-not [string]::IsNullOrWhiteSpace($DshHome)) {
        (Resolve-Path -LiteralPath $DshHome -ErrorAction Stop).Path
    } elseif (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) {
        $env:DSH_HOME
    } else {
        Join-Path $HOME '.dsh'
    }
    if ([string]::IsNullOrWhiteSpace($PolicyPath)) {
        $PolicyPath = Join-Path $homeDir 'auto-upgrade/policy.yml'
    }
    $policy = if (Test-Path -LiteralPath $PolicyPath -PathType Leaf) {
        Get-AutoUpgradePolicyFromText -Text (Get-Content -LiteralPath $PolicyPath -Raw)
    } else {
        Get-AutoUpgradePolicyFromText -Text "schemaVersion: 1`n"
    }

    $plan = New-AutoUpgradeInstallPlan -Policy $policy -PackageName $PackageName -Spec $Spec `
        -ExplicitUserRequest -CandidateNames @($PackageName)
    if (-not [bool]$plan.ok) {
        $exitCode = 2
        $plan | ConvertTo-Json -Depth 8 -Compress
        exit $exitCode
    }

    if (-not $Confirm) {
        [ordered]@{
            ok = $true; changed = $false; requiresConfirmation = $true
            plan = $plan.verify; note = 'planning only; pass -Confirm to build and verify a candidate'
        } | ConvertTo-Json -Depth 8 -Compress
        exit 0
    }

    $verifyScript = Join-Path $here 'Invoke-AutoUpgradeVerify.ps1'
    $arguments = @{
        DshHome = $homeDir
        Profile = $Profile
        TargetType = 'Plugin'
        Plugin = [string]$plan.verify.plugin
        Spec = [string]$plan.verify.spec
        AddBundle = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) { $arguments['DshCommand'] = $DshCommand }
    & $verifyScript @arguments
    exit $LASTEXITCODE
} catch {
    $exitCode = 1
    [ordered]@{
        ok = $false; reasonCode = 'INSTALL_NEW_ERROR'; canSwitch = $false
        error = $_.Exception.Message
    } | ConvertTo-Json -Compress
}
exit $exitCode
