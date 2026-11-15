# T6-R3: failure attribution must preserve a healthy new core whenever possible.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.LiveActivation.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host 'FAIL [T6-R3/contract] failure policy cannot run before AutoUpgrade.LiveActivation.psm1 exists' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

$baseline = Resolve-AutoUpgradeActivationFailure -Phase baseline -ProbeResult @{ ok = $false; error = 'base failed' } -KnownGoodBundles @() -FailedBundles @()
Assert-Equal 'BASELINE_FAILED' $baseline.reasonCode 'T6-R3: baseline failure reason'
Assert-Equal 'rolled-back' $baseline.terminal 'T6-R3: baseline failure rolls back core'
Assert-True ([bool]$baseline.rollbackCore) 'T6-R3: baseline explicitly requests core rollback'
Assert-Equal 0 (@($baseline.failedBundles).Count) 'T6-R3: baseline has no plugin attribution'

$single = Resolve-AutoUpgradeActivationFailure -Phase batch -ProbeResult @{ ok = $false; failedBundles = @('plugin-one','plugin-two'); singleFailures = @('plugin-two'); batchConfirmed = $true } -KnownGoodBundles @('plugin-one') -FailedBundles @()
Assert-Equal 'disable-failed-continue' $single.action 'T6-R3: isolated plugin failure continues the rollout'
Assert-Equal 'plugin-two' (@($single.failedBundles) -join ',') 'T6-R3: only the failing single is disabled'
Assert-Equal 'running' $single.terminal 'T6-R3: a batch failure is not a core terminal failure'
Assert-True (-not [bool]$single.rollbackCore) 'T6-R3: plugin failure never implies core rollback'

$interaction = Resolve-AutoUpgradeActivationFailure -Phase batch -ProbeResult @{ ok = $false; failedBundles = @('plugin-one','plugin-two'); singleFailures = @(); batchConfirmed = $false; interactionFailure = $true } -KnownGoodBundles @() -FailedBundles @()
Assert-Equal 'disable-failed-continue' $interaction.action 'T6-R3: interaction failure conservatively disables the suspect batch'
Assert-Equal 'plugin-one,plugin-two' (@($interaction.failedBundles) -join ',') 'T6-R3: interaction failure does not invent a single culprit'
Assert-True (-not [bool]$interaction.rollbackCore) 'T6-R3: interaction failure preserves core'

$final = Resolve-AutoUpgradeActivationFailure -Phase final -ProbeResult @{ ok = $false; error = 'combined set failed' } -KnownGoodBundles @('plugin-one','plugin-three') -FailedBundles @('plugin-two')
Assert-Equal 'running' $final.terminal 'NEXT-STAGE: a failed final set is not itself a terminal verified subset'
Assert-Equal 'retry-final' $final.action 'NEXT-STAGE: final failure first requests a retry/retract cycle'
Assert-True (@($final.committedEnabledBundles).Count -eq 0) 'NEXT-STAGE: failed final bundles cannot be committed without a later successful probe'
Assert-Equal 'plugin-two' (@($final.failedBundles) -join ',') 'NEXT-STAGE: earlier isolated failures remain attributed'
Assert-True (-not [bool]$final.rollbackCore) 'NEXT-STAGE: final interaction failure alone does not prove the core unhealthy'

$noSubset = Resolve-AutoUpgradeActivationFailure -Phase final -ProbeResult @{ ok = $false; error = 'combined set failed' } -KnownGoodBundles @() -FailedBundles @()
Assert-Equal 'running' $noSubset.terminal 'NEXT-STAGE: empty known-good also enters retry/retract instead of skipping recovery'
Assert-Equal 'retry-final' $noSubset.action 'NEXT-STAGE: only exhausted retry/retract may become ATTENTION or rollback'
Assert-True (-not [bool]$noSubset.rollbackCore) 'NEXT-STAGE: no subset is not proof that core itself failed'

$foreign = Get-AutoUpgradeConcurrentHostDecision -Observation @{ detected = $true; foreign = $true; pid = 9001; startTime = 'external'; commandLine = 'dsh web --profile web' }
Assert-Equal 'CONCURRENT_HOST_DETECTED' $foreign.reasonCode 'T6-R3: foreign host reason code'
Assert-Equal 'attention' $foreign.terminal 'T6-R3: foreign host pauses for recovery'
Assert-True (-not [bool]$foreign.killHost) 'T6-R3: user-owned host is never killed'
Assert-True (-not [bool]$foreign.rollbackCore) 'T6-R3: foreign live core is never blindly rolled back'

$owned = Get-AutoUpgradeConcurrentHostDecision -Observation @{ detected = $true; foreign = $false; ownedByRollout = $true; pid = 4242; startTime = 'owned'; commandLine = 'dsh web --profile web' }
Assert-Equal $false ([bool]$foreign.killHost) 'T6-R3: ownership decision does not grant foreign kill permission'
Assert-Equal 'planned-host' $owned.reasonCode 'T6-R3: planned owned host is not an intervention'
Assert-True ([bool]$owned.allowPlannedStop) 'T6-R3: owned host may be stopped by the supervisor'

$pidReuse = Get-AutoUpgradeConcurrentHostDecision -Observation @{ detected = $true; foreign = $true; pid = 4242; startTime = 'different-start'; commandLine = 'other-process'; expectedStartTime = 'owned'; expectedCommandLine = 'dsh web --profile web' }
Assert-Equal 'CONCURRENT_HOST_DETECTED' $pidReuse.reasonCode 'T6-R3: PID reuse with different identity is foreign'
Assert-True (-not [bool]$pidReuse.killHost) 'T6-R3: PID reuse never authorizes a kill'

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL failure-policy: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS failure-policy: $($script:Assertions) assertions"
