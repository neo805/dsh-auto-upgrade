#requires -Version 7.0
<#
.SYNOPSIS
    The isolation fallback must follow named evidence, not suspicion.

.DESCRIPTION
    A boot that fails because one plugin refuses the new runtime contract is the common
    real-world case, and the answer is to disable that plugin and finish the upgrade. A
    boot that fails because the candidate itself is broken has no bundle to blame, and
    disabling plugins there would hide a real defect. These assertions pin that boundary,
    the operator-facing options, and the wiring that makes the fallback reachable without
    a flag.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$isolationModule = Join-Path $root 'scripts\lib\AutoUpgrade.Isolation.psm1'
Import-Module $isolationModule -Force

function New-RefusedBoot {
    param(
        [string]$Entry = 'effort-router',
        [string]$Package = 'dsh-effort-router',
        [string]$RefusalClass = 'runtime-contract',
        [string]$ReasonCode = 'BUNDLE_REFUSED_CONTRACT'
    )
    return [ordered]@{
        gate                 = 'start'
        ok                   = $false
        status               = 503
        marker               = $false
        error                = "fatal activation log: did not activate (1 entry); $Entry ($Package) class: unsupported DSH runtime"
        reasonCode           = $ReasonCode
        refusalClass         = $RefusalClass
        failingEntries       = @([ordered]@{
                entry        = $Entry
                package      = $Package
                level        = 'Error'
                refusalClass = $RefusalClass
                message      = 'unsupported DSH runtime "0.2.2-rc.5"; Refusing to load.'
            })
        activationDiagnostics = @("$Entry ($Package): Error: unsupported DSH runtime; Refusing to load.")
    }
}

function New-UnattributedBoot {
    return [ordered]@{
        gate           = 'start'
        ok             = $false
        status         = 'timeout'
        marker         = $false
        error          = 'boot gate: host did not announce a URL within 120000 ms'
        reasonCode     = 'BOOT_TIMEOUT'
        refusalClass   = $null
        failingEntries = @()
    }
}

# --- decision: only attributed failures are isolatable -------------------------------
$decision = Get-AutoUpgradeIsolationDecision -BootGate (New-RefusedBoot)
Assert-True $decision.warranted 'a refusal the host named warrants isolation'
Assert-Equal 'attributed-refusal' $decision.reasonKind 'decision names the cause'
Assert-Equal 1 @($decision.entries).Count 'decision carries the dead entry'
Assert-Equal 'effort-router' @($decision.entries)[0] 'entry id is preserved'
Assert-Equal 'runtime-contract' $decision.refusalClass 'refusal class is carried for the report'

Assert-True (-not (Get-AutoUpgradeIsolationDecision -BootGate (New-UnattributedBoot)).warranted) 'a timeout has no bundle to blame'
Assert-Equal 'unattributed' (Get-AutoUpgradeIsolationDecision -BootGate (New-UnattributedBoot)).reasonKind 'unattributed failure is named as such'
Assert-True (-not (Get-AutoUpgradeIsolationDecision -BootGate ([ordered]@{ ok = $true; failingEntries = @() })).warranted) 'a passing boot is never isolated'
Assert-True (-not (Get-AutoUpgradeIsolationDecision -BootGate (New-RefusedBoot) -AlreadyIsolated).warranted) 'isolation does not repeat after it already ran'
Assert-True (-not (Get-AutoUpgradeIsolationDecision -BootGate $null).warranted) 'absent evidence is not evidence'
Assert-True (-not (Get-AutoUpgradeIsolationDecision -BootGate ([ordered]@{ ok = $false; failingEntries = @([ordered]@{ package = 'x' }) })).warranted) 'an entry without an id cannot be disabled'

# a refusal with only a package (no entry id) is still reported, not silently dropped
$packageOnly = [ordered]@{ ok = $false; failingEntries = @([ordered]@{ package = 'dsh-effort-router'; refusalClass = 'runtime-contract' }) }
Assert-True (-not (Get-AutoUpgradeIsolationDecision -BootGate $packageOnly).warranted) 'package-only refusal cannot target an overlay entry'

# --- next actions: the operator gets the choice that unblocks the upgrade ------------
$actions = @(Get-AutoUpgradeVerifyNextActions -BootGate (New-RefusedBoot) -IsCore -Profile 'web' -Spec '0.2.2-rc.5' -ScriptRoot '$env:DSH_HOME/auto-upgrade/scripts')
Assert-Equal 2 $actions.Count 'a named refusal offers two real choices'
Assert-Equal 'isolate-and-continue' $actions[0].action 'the first choice finishes the upgrade'
Assert-Equal 1 $actions[0].priority 'the unblocking choice is listed first'
Assert-True ($actions[0].command -match '-IsolateBundles') 'the first choice is runnable as given'
Assert-True ($actions[0].command -match "-Spec '0\.2\.2-rc\.5'") 'the command carries the target spec'
Assert-True ($actions[0].command -match '-Profile web') 'the command carries the profile'
Assert-True ($actions[0].consequence -match 'effort-router') 'the consequence names the plugin that will be disabled'
Assert-Equal 'hold-core' $actions[1].action 'staying put remains a valid choice'
Assert-True ($actions[1].consequence -match 'effort-router') 'the hold choice names what is waited on'
Assert-True ($null -eq $actions[1].command) 'holding is not a command against production'

$autoActions = @(Get-AutoUpgradeVerifyNextActions -BootGate (New-RefusedBoot) -IsCore -Profile 'web' -Spec '0.2.2-rc.5' -Isolated -DisabledEntryIds @('effort-router'))
Assert-Equal 1 $autoActions.Count 'after isolation the choice is a review, not another run'
Assert-Equal 'review-disabled-bundles' $autoActions[0].action 'the review action names the step'
Assert-True ($autoActions[0].consequence -match 'effort-router') 'the review names the disabled entry'

$unattributedActions = @(Get-AutoUpgradeVerifyNextActions -BootGate (New-UnattributedBoot) -IsCore -Profile 'web' -Spec '0.2.2-rc.5')
Assert-Equal 1 $unattributedActions.Count 'nothing is offered when nothing is attributable'
Assert-Equal 'rerun-and-inspect' $unattributedActions[0].action 'unattributed failure points at evidence, not at plugins'
Assert-True ($unattributedActions[0].consequence -match '掩盖候选缺陷') 'the consequence explains why isolation is withheld'

Assert-Equal 0 @(Get-AutoUpgradeVerifyNextActions -BootGate ([ordered]@{ ok = $true }) -IsCore).Count 'a passing boot needs no next action'
Assert-Equal 0 @(Get-AutoUpgradeVerifyNextActions -BootGate $null -IsCore).Count 'no evidence, no invented action'

# --- wiring: the fallback is the default, not a flag ---------------------------------
$verifyText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1') -Raw
Assert-True ($verifyText -match '\[switch\]\$NoAutoIsolate') 'the auto fallback can be switched off explicitly'
Assert-True ($verifyText -match 'Get-AutoUpgradeIsolationDecision -BootGate \(ConvertTo-GateEvidence -Gate \$bootGate\)') 'the fallback is driven by the gate evidence, not by the flag'
Assert-True ($verifyText -match 'if \(\$IsolateBundles -and \$dumpGate\.ok\)') 'explicit isolation still works'
Assert-True ($verifyText -match 'mode         = \$isolationMode') 'the report records how isolation was triggered'
Assert-True ($verifyText -match 'resolved     = \(@\(\$isolation\.failed\)\.Count -gt 0\)') 'the report says whether isolation actually disabled anything'
Assert-True ($verifyText -match 'nextActions       = @\(\$nextActions\)') 'the report carries the operator choices'

# the two triggers must share one implementation, or the fallback silently drifts
$isolationBlocks = [regex]::Matches($verifyText, 'Invoke-AutoUpgradeBundleIsolation').Count
Assert-Equal 1 $isolationBlocks 'isolation planning is invoked from exactly one place'

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "✗ $failure" }
    Write-Host "FAIL boot isolation: $($script:Failures.Count) of $($script:Assertions) assertions failed"
    exit 1
}
Write-Host "PASS boot isolation: $($script:Assertions) assertions"
exit 0