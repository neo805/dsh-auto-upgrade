# T6-R2/R3: normal-host live activation, persistent commits, and fail-closed boundaries.
# This is deliberately a fake-host contract test. A temporary port-0 boot is not AC-6 evidence.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.LiveActivation.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host 'FAIL [T6-R2/contract] AutoUpgrade.LiveActivation.psm1 is missing; live staged activation is not implemented' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

function New-LiveConfig {
    return @'
- id: base
  name: '@deepseek-ai/dsh-base'
- id: web-app
  name: '@deepseek-ai/dsh-web-app'
- id: p1
  name: 'plugin-one'
- id: p2
  name: 'plugin-two'
- id: p3
  name: 'plugin-three'
- id: p4
  name: 'plugin-four'
- id: p5
  name: 'plugin-five'
- id: p6
  name: 'plugin-six'
'@
}

function New-LiveCallbacks {
    param(
        [System.Collections.ArrayList]$Events,
        [hashtable]$Options = @{}
    )
    $live = [System.Collections.ArrayList]@()
    $state = @{ commitCount = 0; probeCount = 0 }
    $commit = {
        param($payload)
        $state.commitCount++
        [void]$Events.Add("commit:$($payload.phase):$(@($payload.enabledBundles) -join ',')")
        if ($Options.commitThrows -and $payload.phase -eq 'batch-1') { throw 'injected commit failure' }
        $live.Clear()
        foreach ($bundle in @($payload.enabledBundles)) { [void]$live.Add([string]$bundle) }
        return @{ ok = $true; configHash = "hash-$($state.commitCount)" }
    }.GetNewClosure()
    $stop = {
        param($payload)
        [void]$Events.Add('stop')
        return @{ ok = $true; hostId = 'owned-web'; pid = 4242; startTime = '2026-11-14T00:00:00Z' }
    }.GetNewClosure()
    $start = {
        param($payload)
        [void]$Events.Add("start:$($payload.phase):$(@($payload.enabledBundles) -join ',')")
        $expected = @($payload.enabledBundles | Sort-Object)
        $actual = @($live | Sort-Object)
        if (($expected -join ',') -ne ($actual -join ',')) {
            throw "host started before the live enabled set was committed: expected=$($expected -join ',') actual=$($actual -join ',')"
        }
        return @{ ok = $true; hostId = 'owned-web'; pid = 4242; startTime = '2026-11-14T00:00:00Z' }
    }.GetNewClosure()
    $probe = {
        param($payload)
        $state.probeCount++
        [void]$Events.Add("probe:$($payload.phase)")
        if ($Options.failBaseline -and $payload.phase -eq 'baseline') {
            return @{ ok = $false; error = 'base runtime failed'; activeEntryIds = @() }
        }
        return @{ ok = $true; activeEntryIds = @($payload.enabledEntryIds); hostId = 'owned-web'; pid = 4242; startTime = '2026-11-14T00:00:00Z' }
    }.GetNewClosure()
    $detect = {
        param($payload)
        [void]$Events.Add("detect:$($payload.phase)")
        if ($Options.concurrentAt -eq $payload.phase) {
            return @{ detected = $true; reasonCode = 'CONCURRENT_HOST_DETECTED'; foreignHost = @{ pid = 9999; startTime = 'external'; commandLine = 'dsh web --profile web' } }
        }
        return @{ detected = $false }
    }.GetNewClosure()
    $rollback = {
        param($payload)
        [void]$Events.Add("rollback:$($payload.reason)")
        return @{ ok = $true }
    }.GetNewClosure()
    return @{ CommitEnabledSet = $commit; StopHost = $stop; StartHost = $start; ProbeHost = $probe; DetectConcurrentHost = $detect; RollbackCore = $rollback }
}

function Invoke-LiveCase {
    param([hashtable]$Callbacks, [int]$BatchSize = 5)
    return Invoke-AutoUpgradeLiveStagedActivation -ConfigText (New-LiveConfig) -Bundles @('plugin-one','plugin-two','plugin-three','plugin-four','plugin-five','plugin-six') -BatchSize $BatchSize @Callbacks
}

$events = [System.Collections.ArrayList]@()
$callbacks = New-LiveCallbacks -Events $events
$result = Invoke-LiveCase -Callbacks $callbacks
Assert-True ([bool]$result.ok) 'T6-R2: happy path succeeds'
Assert-Equal 'committed' $result.terminal 'T6-R2: complete live activation has committed terminal state'
Assert-Equal 0 (@($result.failedBundles).Count) 'T6-R2: no plugin is blamed on the happy path'
Assert-Equal 4 (@($result.probes).Count) 'T6-R2: baseline, both batches and final probes are retained as evidence'
Assert-Equal 'plugin-one,plugin-two,plugin-three,plugin-four,plugin-five,plugin-six' (@($result.committedEnabledBundles) -join ',') 'T6-R2: all healthy plugins are enabled'
Assert-True (@($events | Where-Object { $_ -eq 'start:baseline:' }).Count -eq 1) 'T6-R2: first new-core host is a third-party-disabled baseline'
Assert-True (@($events | Where-Object { $_ -like 'commit:baseline:*' }).Count -eq 1) 'T6-R2: baseline disabled set is committed before baseline start'
Assert-True (@($events | Where-Object { $_ -like 'start:batch-*' }).Count -ge 2) 'T6-R2: six plugins require multiple batches at batch size five'
Assert-True (@($events | Where-Object { $_ -like 'commit:batch-*' }).Count -ge 2) 'T6-R2: every batch has a persistent pre-start commit'
Assert-True (@($events | Where-Object { $_ -eq 'start:final:plugin-one,plugin-two,plugin-three,plugin-four,plugin-five,plugin-six' }).Count -eq 1) 'T6-R2: final host uses the complete verified set'
for ($index = 0; $index -lt $events.Count; $index++) {
    if ($events[$index] -like 'start:*') {
        $before = @($events | Select-Object -First $index | Where-Object { $_ -like 'commit:*' })
        Assert-True ($before.Count -gt 0) "T6-R2: start at event $index follows a live commit"
    }
    if ($events[$index] -like 'commit:*') {
        Assert-True ($index -gt 0 -and $events[$index - 1] -eq 'stop') "T6-R2: commit at event $index follows a host stop"
    }
}
Assert-Equal 0 (@($events | Where-Object { $_ -like 'rollback:*' }).Count) 'T6-R2: healthy activation never rolls back core'

# The upgrade tool itself is disabled until the final batch. If it were activated
# earlier, a failure in a later batch could remove the skill needed to recover.
$selfEvents = [System.Collections.ArrayList]@()
$selfCallbacks = New-LiveCallbacks -Events $selfEvents
$selfConfig = (New-LiveConfig) -replace "name: 'plugin-two'", "name: 'dsh-auto-upgrade'"
$selfResult = Invoke-AutoUpgradeLiveStagedActivation -ConfigText $selfConfig -Bundles @('plugin-one','dsh-auto-upgrade','plugin-three') -BatchSize 2 @selfCallbacks
Assert-True ([bool]$selfResult.ok) 'T6-R2: self last activation succeeds'
Assert-True (@($selfEvents | Where-Object { $_ -like 'start:batch-*' -and $_ -match 'dsh-auto-upgrade' }).Count -ge 1) 'T6-R2: auto-upgrade starts only in a later batch'
$batchStarts = @($selfEvents | Where-Object { $_ -like 'start:batch-*' })
Assert-True ($batchStarts.Count -ge 2 -and $batchStarts[-1] -match 'dsh-auto-upgrade$') 'T6-R2: auto-upgrade is the final ordinary batch'
$firstBatchStarts = @($selfEvents | Where-Object { $_ -like 'start:batch-1:*' })
Assert-True ($firstBatchStarts.Count -eq 1 -and $firstBatchStarts[0] -notmatch 'dsh-auto-upgrade') 'T6-R2: auto-upgrade is not bundled with ordinary plugins'

$baselineEvents = [System.Collections.ArrayList]@()
$baselineCallbacks = New-LiveCallbacks -Events $baselineEvents -Options @{ failBaseline = $true }
$baselineResult = Invoke-LiveCase -Callbacks $baselineCallbacks
Assert-Equal 'rolled-back' $baselineResult.terminal 'T6-R3: baseline failure rolls back core'
Assert-Equal 'BASELINE_FAILED' $baselineResult.reasonCode 'T6-R3: baseline failure has a stable reason code'
Assert-Equal 0 (@($baselineResult.failedBundles).Count) 'T6-R3: baseline failure does not blame a plugin'
Assert-Equal 0 (@($baselineEvents | Where-Object { $_ -like 'start:batch-*' }).Count) 'T6-R3: baseline failure stops later batches'
Assert-Equal 1 (@($baselineEvents | Where-Object { $_ -like 'rollback:*' }).Count) 'T6-R3: baseline failure invokes the core rollback callback once'

$commitEvents = [System.Collections.ArrayList]@()
$commitCallbacks = New-LiveCallbacks -Events $commitEvents -Options @{ commitThrows = $true }
$commitResult = Invoke-LiveCase -Callbacks $commitCallbacks
Assert-Equal 'attention' $commitResult.terminal 'T6-R2: live commit failure is recoverable ATTENTION'
Assert-Equal 'LIVE_COMMIT_FAILED' $commitResult.reasonCode 'T6-R2: commit failure has a stable reason code'
Assert-Equal 0 (@($commitEvents | Where-Object { $_ -like 'rollback:*' }).Count) 'T6-R2: ambiguous commit failure does not blindly rename another live core'

$concurrentEvents = [System.Collections.ArrayList]@()
$concurrentCallbacks = New-LiveCallbacks -Events $concurrentEvents -Options @{ concurrentAt = 'preflight' }
$concurrentResult = Invoke-LiveCase -Callbacks $concurrentCallbacks
Assert-Equal 'attention' $concurrentResult.terminal 'T6-R3: a foreign host pauses automation'
Assert-Equal 'CONCURRENT_HOST_DETECTED' $concurrentResult.reasonCode 'T6-R3: concurrent host has a stable reason code'
Assert-Equal 0 (@($concurrentEvents | Where-Object { $_ -eq 'stop' -or $_ -like 'commit:*' -or $_ -like 'start:*' }).Count) 'T6-R3: foreign host is never killed and no mutation precedes detection'
Assert-Equal 0 (@($concurrentEvents | Where-Object { $_ -like 'rollback:*' }).Count) 'T6-R3: foreign host does not trigger blind rollback'

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL live-activation: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS live-activation: $($script:Assertions) assertions"
