#requires -Version 7.0
<#
.SYNOPSIS
    Post-rollback health evidence for the restored live profile.

.DESCRIPTION
    Physical rollback and production health are separate claims. This module runs the
    same boot-web-v1 probe used for candidates, but binds the result to scene=live-base
    and the transaction's base ownership. It never re-promotes the candidate.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Evidence.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Gates.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Transaction.psm1')

function Invoke-AutoUpgradeLiveBaseHealth {
    <#
    .SYNOPSIS  Probe the restored live profile and persist live-base attestation.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [string]$DshCommand,
        [ValidateRange(100, 600000)][int]$TimeoutMs = 20000,
        [ValidateRange(1, 120)][int]$ProbeTimeoutSeconds = 10,
        [ValidateRange(0, 120)][int]$SettleSeconds = 0,
        [ValidateRange(0, 120000)][int]$CleanupBudgetMs = 2000
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    # A normal host boot may rewrite runtime-only state. The base-health probe must not leave
    # those writes in the restored profile: preserve the two non-ownership manifests, probe,
    # restore them, then bind the attestation to the restored runtime state.
    $runtimeNames = @('settings.yaml', 'compatibility.json')
    $runtimeBefore = @{}
    # `livePath` is the renamed artifact: a profile directory for profile transactions,
    # the packageRoot for core. A host boot always writes runtime state into
    # `$DSH_HOME/profiles/<profile>`, so binding the preservation path to livePath would
    # write the packageRoot for core and leave the real profile modified.
    $profilePath = if ((Get-AutoUpgradeRecordTargetKind -Record $Record) -eq 'core') {
        $profilesRoot = Join-Path $DshHome 'profiles'
        Assert-AutoUpgradePathWithin -Path (Join-Path $profilesRoot ([string]$Record.profile)) -Root $profilesRoot
    } else {
        [string]$Record.livePath
    }
    foreach ($name in $runtimeNames) {
        $path = Join-Path $profilePath $name
        $runtimeBefore[$name] = if (Test-Path -LiteralPath $path -PathType Leaf) {
            [pscustomobject]@{ exists = $true; bytes = [System.IO.File]::ReadAllBytes($path) }
        } else {
            [pscustomobject]@{ exists = $false; bytes = $null }
        }
    }
    try {
        $gate = Invoke-BootGate -DshCommand $DshCommand -Profile ([string]$Record.profile) -DshHome $DshHome `
            -TimeoutMs $TimeoutMs -ProbeTimeoutSeconds $ProbeTimeoutSeconds -SettleSeconds $SettleSeconds `
            -CleanupBudgetMs $CleanupBudgetMs
    } finally {
        foreach ($name in $runtimeNames) {
            $path = Join-Path $profilePath $name
            $before = $runtimeBefore[$name]
            try {
                if ($before.exists) {
                    [System.IO.File]::WriteAllBytes($path, $before.bytes)
                } elseif (Test-Path -LiteralPath $path -PathType Leaf) {
                    Remove-Item -LiteralPath $path -Force
                }
            } catch {
                # Preserve the probe result; the subsequent ownership/manifest computation will
                # still fail closed if the runtime state could not be restored.
            }
        }
    }
    $descriptor = $null
    try {
        if (-not [string]::IsNullOrWhiteSpace($DshCommand)) {
            $descriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $DshHome -DshCommand $DshCommand
        } else {
            $descriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $DshHome
        }
    } catch {
        if (-not [string]::IsNullOrWhiteSpace($DshCommand)) { throw }
        $descriptor = $null
    }
    if ($null -ne $descriptor -and -not [string]::IsNullOrWhiteSpace([string]$descriptor.executable)) {
        $reference = Write-AutoUpgradePostcheckAttestation -Record $Record -DshHome $DshHome `
            -Gate $gate -HostDescriptor $descriptor -Scene 'live-base'
    } else {
        $dshInfo = Get-DshVersion -DshHome $DshHome
        $reference = Write-AutoUpgradePostcheckAttestation -Record $Record -DshHome $DshHome `
            -Gate $gate -HostVersion $dshInfo.version -HostSource $dshInfo.source -Scene 'live-base'
    }
    $updated = Add-AutoUpgradeAttestationReference -Record $Record -Reference $reference -JournalPath $JournalPath
    # Gate.ok is only a probe result. The fresh validator is the success criterion: it proves
    # the attestation still describes this transaction, this live directory and this host.
    $fresh = Test-AutoUpgradePostcheckEvidence -Record $updated -Scene 'live-base' -HostDescriptor $descriptor
    $status = if ([bool]$gate.ok -and [bool]$fresh.ok) { 'passed' } else { 'failed' }
    $watch.Stop()
    return [pscustomobject]@{
        Record    = $updated
        Gate      = $gate
        Reference = $reference
        Status    = $status
        Problems  = @($fresh.problems)
        HealthMs  = [int]$watch.ElapsedMilliseconds
    }
}

function Test-AutoUpgradeLiveBaseHealth {
    <#
    .SYNOPSIS  Validate the latest live-base evidence against the current live profile.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()]$HostDescriptor
    )

    $refs = @($Record.attestations | Where-Object {
            [string]$_.type -eq 'postcheck' -and [string]$_.scene -eq 'live-base'
        })
    if ($refs.Count -eq 0) {
        return [pscustomobject]@{
            present = $false; ok = $false; status = 'missing'; problems = @('live-base evidence is missing')
            reference = $null; document = $null
        }
    }
    $result = Test-AutoUpgradePostcheckEvidence -Record $Record -Scene 'live-base' -HostDescriptor $HostDescriptor
    return [pscustomobject]@{
        present   = $true
        ok        = [bool]$result.ok
        status    = if ($result.ok) { 'passed' } else { 'failed' }
        problems  = @($result.problems)
        reference = $result.reference
        document  = $result.document
    }
}

Export-ModuleMember -Function @(
    'Invoke-AutoUpgradeLiveBaseHealth'
    'Test-AutoUpgradeLiveBaseHealth'
)
