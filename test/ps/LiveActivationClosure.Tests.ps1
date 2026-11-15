# Live activation closure: probe-evidence sets, rollback, lifecycle failures and foreign hosts.
# All hosts and commits are in-memory fixtures except the profile sentinel temp files.
# Run: pwsh -File test/ps/LiveActivationClosure.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.LiveActivation.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.ProfileActivation.psm1') -Force -ErrorAction Stop

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-live-closure-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

$setKey = {
    param([AllowNull()]$Items)
    return (@($Items | ForEach-Object { [string]$_ } | Sort-Object) -join ',')
}

function New-LiveClosureFixture {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$ProbeBehavior,
        [scriptblock]$DetectBehavior = { param($phase) $false },
        [string]$ThrowOperation,
        [string]$ThrowPhase,
        [Parameter(Mandatory = $true)][string]$SentinelPath
    )
    $setKey = $script:setKey
    $state = [pscustomobject]@{
        events = [System.Collections.Generic.List[object]]::new()
        probeBehavior = $ProbeBehavior
        detectBehavior = $DetectBehavior
        throwOperation = $ThrowOperation
        throwPhase = $ThrowPhase
        sentinelPath = $SentinelPath
        sequence = 0
    }
    $addEvent = {
        param($operation, $phase, $enabledBundles, $outcome = 'ok')
        $state.sequence++
        $state.events.Add([pscustomobject]@{
            sequence = $state.sequence
            operation = $operation
            phase = [string]$phase
            enabled = @($enabledBundles)
            setKey = (& $setKey $enabledBundles)
            outcome = $outcome
        }) | Out-Null
    }.GetNewClosure()

    $commit = {
        param($context)
        $phase = [string]$context.phase
        $enabledBundles = @($context.enabledBundles)
        if ($state.throwOperation -eq 'commit' -and $state.throwPhase -eq $phase) { throw "controlled commit failure at $phase" }
        & $addEvent 'commit' $phase $enabledBundles
        Set-Content -LiteralPath $state.sentinelPath -Value ("$phase|" + (& $setKey $enabledBundles)) -Encoding UTF8
        return @{ ok = $true; previousText = $null }
    }.GetNewClosure()
    $stop = {
        param($context)
        $phase = [string]$context.phase
        if ($state.throwOperation -eq 'stop' -and $state.throwPhase -eq $phase) { throw "controlled stop failure at $phase" }
        & $addEvent 'stop' $phase @()
        return @{ ok = $true }
    }.GetNewClosure()
    $start = {
        param($context)
        $phase = [string]$context.phase
        $enabledBundles = @($context.enabledBundles)
        if ($state.throwOperation -eq 'start' -and $state.throwPhase -eq $phase) { throw "controlled start failure at $phase" }
        & $addEvent 'start' $phase $enabledBundles
        return @{ ok = $true }
    }.GetNewClosure()
    $probe = {
        param($context)
        $phase = [string]$context.phase
        $enabledBundles = @($context.enabledBundles)
        $probeResult = & $state.probeBehavior $phase $enabledBundles
        $ok = if ($null -eq $probeResult) { $true } elseif ($probeResult -is [bool]) { $probeResult } else { [bool]$probeResult.ok }
        $failed = if ($null -ne $probeResult -and $probeResult -isnot [bool]) { @($probeResult.failedBundles) } else { @() }
        & $addEvent 'probe' $phase $enabledBundles $(if ($ok) { 'ok' } else { 'failed' })
        if (-not $ok) {
            return @{ ok = $false; failedBundles = $failed; reasonCode = 'LIVE_INTERACTION_FAILED'; error = "controlled probe failure at $phase" }
        }
        return @{ ok = $true; failedBundles = @() }
    }.GetNewClosure()
    $rollback = {
        param($context)
        $phase = [string]$context.phase
        & $addEvent 'rollback-core' $phase @()
        Set-Content -LiteralPath $state.sentinelPath -Value "rollback-core|$phase" -Encoding UTF8
        return @{ ok = $true }
    }.GetNewClosure()
    $detect = {
        param($context)
        $phase = [string]$context.phase
        $foreign = [bool](& $state.detectBehavior $phase)
        & $addEvent 'detect' $phase @() $(if ($foreign) { 'foreign' } else { 'clear' })
        if ($foreign) {
            Set-Content -LiteralPath $state.sentinelPath -Value 'USER-FOREIGN-HOST-SENTINEL' -Encoding UTF8
            return @{ detected = $true; foreign = $true; ownedByRollout = $false; reasonCode = 'CONCURRENT_HOST_DETECTED'; error = "controlled foreign host at $phase" }
        }
        return @{ detected = $false; foreign = $false; ownedByRollout = $false }
    }.GetNewClosure()
    return [pscustomobject]@{
        state = $state
        commit = $commit
        stop = $stop
        start = $start
        probe = $probe
        rollback = $rollback
        detect = $detect
    }
}

function Invoke-LiveClosureFixture {
    param(
        [Parameter(Mandatory = $true)]$Fixture,
        [Parameter(Mandatory = $true)][string]$ConfigText,
        [Parameter(Mandatory = $true)][string[]]$Bundles,
        [int]$BatchSize = 1
    )
    try {
        $result = Invoke-AutoUpgradeLiveStagedActivation -ConfigText $ConfigText -Bundles $Bundles -BatchSize $BatchSize `
            -CommitEnabledSet $Fixture.commit -StopHost $Fixture.stop -StartHost $Fixture.start -ProbeHost $Fixture.probe `
            -RollbackCore $Fixture.rollback -DetectConcurrentHost $Fixture.detect
        return [pscustomobject]@{ result = $result; error = $null }
    } catch {
        return [pscustomobject]@{ result = $null; error = $_.Exception.Message }
    }
}

$twoBundleConfig = @'
- id: alpha-entry
  name: alpha-plugin
  loader: local
- id: beta-entry
  name: beta-plugin
  loader: local
'@

try {
    # A failed final all-enabled-set probe must be retried, then rolled back to a
    # smaller set that has its own successful probe. Alpha was proven in batch 1;
    # beta is the failing final increment.
    $finalSentinel = Join-Path $tmp 'final.sentinel'
    $finalFixture = New-LiveClosureFixture -SentinelPath $finalSentinel -ProbeBehavior {
        param($phase, $enabledBundles)
        if ($phase -like 'final*' -and (& $setKey $enabledBundles) -eq 'alpha-plugin,beta-plugin') {
            return @{ ok = $false; failedBundles = @('beta-plugin') }
        }
        return @{ ok = $true }
    }.GetNewClosure()
    $finalRun = Invoke-LiveClosureFixture -Fixture $finalFixture -ConfigText $twoBundleConfig -Bundles @('alpha-plugin', 'beta-plugin') -BatchSize 1
    $finalResult = $finalRun.result
    Assert-True ($null -ne $finalResult) "final recovery: activation returned a result instead of throwing: $($finalRun.error)"
    if ($null -ne $finalResult) {
        $finalProbes = @($finalFixture.state.events | Where-Object { $_.operation -eq 'probe' -and $_.phase -like 'final*' })
        Assert-True ($finalProbes.Count -ge 2) 'final recovery: failed final set is retried before degradation'
        Assert-Equal 'committed-degraded' $finalResult.terminal 'final recovery: verified alpha plus failed beta is degraded, never plain committed'
        Assert-Equal 'alpha-plugin' (& $setKey $finalResult.committedEnabledBundles) 'final recovery: commits only the smaller probe-verified alpha set'
        Assert-Equal 'beta-plugin' (& $setKey $finalResult.failedBundles) 'final recovery: only beta is attributed to the failed final increment'
        $overlap = @($finalResult.committedEnabledBundles | Where-Object { $_ -in @($finalResult.failedBundles) })
        Assert-Equal 0 $overlap.Count 'final recovery: committed and failed sets are disjoint'
        $firstFinalFailure = $finalFixture.state.events | Where-Object { $_.operation -eq 'probe' -and $_.phase -like 'final*' -and $_.outcome -eq 'failed' } | Select-Object -First 1
        $verifiedFallback = if ($null -ne $firstFinalFailure) {
            @($finalFixture.state.events | Where-Object {
                $_.sequence -gt $firstFinalFailure.sequence -and $_.operation -eq 'probe' -and $_.outcome -eq 'ok' -and $_.setKey -eq 'alpha-plugin'
            }).Count -gt 0
        } else { $false }
        Assert-True $verifiedFallback 'final recovery: fallback alpha set has a successful probe after the final failure'
        $lastCommit = $finalFixture.state.events | Where-Object { $_.operation -eq 'commit' } | Select-Object -Last 1
        Assert-Equal 'alpha-plugin' $lastCommit.setKey 'final recovery: durable profile and reported committed set agree'
    }

    # Batch interaction failure requires a rollback/recovery commit and probe before
    # proceeding. Independent alpha evidence must not also classify alpha as failed.
    $batchSentinel = Join-Path $tmp 'batch.sentinel'
    $batchFixture = New-LiveClosureFixture -SentinelPath $batchSentinel -ProbeBehavior {
        param($phase, $enabledBundles)
        $set = & $setKey $enabledBundles
        if ($phase -eq 'batch-1' -and $set -eq 'alpha-plugin,beta-plugin') {
            return @{ ok = $false; failedBundles = @('alpha-plugin', 'beta-plugin') }
        }
        if ($phase -like '*single*' -and $set -eq 'beta-plugin') {
            return @{ ok = $false; failedBundles = @('beta-plugin') }
        }
        return @{ ok = $true }
    }.GetNewClosure()
    $batchRun = Invoke-LiveClosureFixture -Fixture $batchFixture -ConfigText $twoBundleConfig -Bundles @('alpha-plugin', 'beta-plugin') -BatchSize 2
    $batchResult = $batchRun.result
    Assert-True ($null -ne $batchResult) "batch recovery: activation returned a result instead of throwing: $($batchRun.error)"
    if ($null -ne $batchResult) {
        Assert-Equal 'committed-degraded' $batchResult.terminal 'batch recovery: any failed bundle makes the terminal state degraded'
        Assert-Equal 'alpha-plugin' (& $setKey $batchResult.committedEnabledBundles) 'batch recovery: independently verified alpha remains committed'
        Assert-Equal 'beta-plugin' (& $setKey $batchResult.failedBundles) 'batch recovery: only independently failing beta is failed'
        $batchOverlap = @($batchResult.committedEnabledBundles | Where-Object { $_ -in @($batchResult.failedBundles) })
        Assert-Equal 0 $batchOverlap.Count 'batch recovery: committed/failed sets do not overlap after interaction failure'
        $recoveryCommit = $batchFixture.state.events | Where-Object {
            $_.operation -eq 'commit' -and $_.phase -match '(?i)rollback|recover' -and $_.setKey -ne 'alpha-plugin,beta-plugin'
        } | Select-Object -First 1
        Assert-True ($null -ne $recoveryCommit) 'batch recovery: failed batch is rolled back before a final success is declared'
        if ($null -ne $recoveryCommit) {
            $recoveryProbe = @($batchFixture.state.events | Where-Object {
                $_.sequence -gt $recoveryCommit.sequence -and $_.operation -eq 'probe' -and $_.outcome -eq 'ok' -and $_.setKey -eq $recoveryCommit.setKey
            })
            Assert-True ($recoveryProbe.Count -gt 0) 'batch recovery: rollback enabled set has its own successful probe'
        }
    }

    # A start/commit exception is a lifecycle/infrastructure failure. It cannot be
    # used as plugin evidence to disable alpha or produce committed-degraded.
    $lifecycleSentinel = Join-Path $tmp 'lifecycle.sentinel'
    $lifecycleFixture = New-LiveClosureFixture -SentinelPath $lifecycleSentinel -ThrowOperation 'start' -ThrowPhase 'batch-1-single-alpha-plugin' -ProbeBehavior {
        param($phase, $enabledBundles)
        if ($phase -eq 'batch-1') { return @{ ok = $false; failedBundles = @('alpha-plugin') } }
        return @{ ok = $true }
    }.GetNewClosure()
    $lifecycleRun = Invoke-LiveClosureFixture -Fixture $lifecycleFixture -ConfigText $twoBundleConfig -Bundles @('alpha-plugin') -BatchSize 1
    $lifecycleResult = $lifecycleRun.result
    Assert-True ($null -ne $lifecycleResult) "lifecycle: infrastructure exception becomes a durable result, not an unclassified throw: $($lifecycleRun.error)"
    if ($null -ne $lifecycleResult) {
        Assert-Equal 'attention' $lifecycleResult.terminal 'lifecycle: start exception requires ATTENTION'
        Assert-Equal '' (& $setKey $lifecycleResult.failedBundles) 'lifecycle: no probe evidence means no failed plugin attribution'
        Assert-Equal '' (& $setKey $lifecycleResult.committedEnabledBundles) 'lifecycle: failed start is not reported as a committed set'
        Assert-Match $lifecycleResult.error '(?i)start|lifecycle|controlled' 'lifecycle: error identifies the failing lifecycle operation'
    }

    # All-disable is a valid managed state and repeated commits are byte-idempotent.
    $allDisabledProfile = Join-Path $tmp 'all-disabled-profile'
    New-Item -ItemType Directory -Force -Path $allDisabledProfile | Out-Null
    $allDisabledPath = Join-Path $allDisabledProfile 'cordis.patch.yml'
    Set-Content -LiteralPath $allDisabledPath -Value "# unrelated user line`n- id: 'user-owned'`n  enabled: false`n" -Encoding UTF8
    $null = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $allDisabledProfile -ConfigText $twoBundleConfig `
        -Bundles @('alpha-plugin', 'beta-plugin') -EnabledBundles @()
    $allDisabledOnce = Get-Content -LiteralPath $allDisabledPath -Raw
    $null = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $allDisabledProfile -ConfigText $twoBundleConfig `
        -Bundles @('alpha-plugin', 'beta-plugin') -EnabledBundles @()
    $allDisabledTwice = Get-Content -LiteralPath $allDisabledPath -Raw
    Assert-Match $allDisabledOnce "(?m)^- id: 'alpha-entry'" 'all-disable: alpha entry disabled in managed state'
    Assert-Match $allDisabledOnce "(?m)^- id: 'beta-entry'" 'all-disable: beta entry disabled in managed state'
    Assert-Equal $allDisabledOnce $allDisabledTwice 'all-disable: repeated empty enabled set is byte-idempotent'
    Assert-Match $allDisabledOnce "(?m)^# unrelated user line" 'all-disable: unrelated user patch rows survive'

    # A pre-disabled bundle legitimately has no loader entry in merged config. It is
    # already inactive and must not make every subsequent all/partial commit fail.
    $preDisabledProfile = Join-Path $tmp 'pre-disabled-profile'
    New-Item -ItemType Directory -Force -Path $preDisabledProfile | Out-Null
    $preDisabledPath = Join-Path $preDisabledProfile 'cordis.patch.yml'
    $preDisabledText = "# user pre-disabled beta`n- id: 'beta-entry'`n  disabled: true`n"
    Set-Content -LiteralPath $preDisabledPath -Value $preDisabledText -Encoding UTF8
    $alphaOnlyConfig = @'
- id: alpha-entry
  name: alpha-plugin
  loader: local
'@
    $preDisabledError = $null
    try {
        $null = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $preDisabledProfile -ConfigText $alphaOnlyConfig `
            -Bundles @('alpha-plugin', 'beta-plugin') -EnabledBundles @('alpha-plugin')
        $preDisabledOnce = Get-Content -LiteralPath $preDisabledPath -Raw
        $null = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $preDisabledProfile -ConfigText $alphaOnlyConfig `
            -Bundles @('alpha-plugin', 'beta-plugin') -EnabledBundles @('alpha-plugin')
        $preDisabledTwice = Get-Content -LiteralPath $preDisabledPath -Raw
    } catch {
        $preDisabledError = $_.Exception.Message
        $preDisabledOnce = ''
        $preDisabledTwice = ''
    }
    Assert-True ([string]::IsNullOrEmpty($preDisabledError)) "pre-disabled: missing merged entry is accepted as already inactive (error: $preDisabledError)"
    Assert-Equal 1 ([regex]::Matches($preDisabledOnce, "(?m)^- id: 'beta-entry'").Count) 'pre-disabled: existing user disable row is not duplicated'
    Assert-Equal $preDisabledOnce $preDisabledTwice 'pre-disabled: repeated commit is byte-idempotent'
    Assert-Match $preDisabledOnce '(?m)^# user pre-disabled beta' 'pre-disabled: unrelated user lines remain'

    # Foreign host before any mutation: no commit/stop/start may touch the sentinel.
    $preForeignSentinel = Join-Path $tmp 'foreign-pre.sentinel'
    Set-Content -LiteralPath $preForeignSentinel -Value 'ORIGINAL-USER-BYTES' -Encoding UTF8
    $preForeignFixture = New-LiveClosureFixture -SentinelPath $preForeignSentinel -DetectBehavior { param($phase) $phase -eq 'preflight' }.GetNewClosure() -ProbeBehavior { $true }
    $preForeignRun = Invoke-LiveClosureFixture -Fixture $preForeignFixture -ConfigText $twoBundleConfig -Bundles @('alpha-plugin') -BatchSize 1
    Assert-Equal 'attention' $preForeignRun.result.terminal 'foreign preflight: terminal state is ATTENTION'
    Assert-File $preForeignSentinel 'USER-FOREIGN-HOST-SENTINEL' 'foreign preflight: user sentinel is not overwritten by commit/rollback'
    Assert-Equal 0 @($preForeignFixture.state.events | Where-Object { $_.operation -in @('commit', 'stop', 'start') }).Count `
        'foreign preflight: no lifecycle or profile mutation is attempted'

    # Foreign host appears after baseline, at batch 1. Detection writes a distinct
    # user sentinel; no subsequent batch/final commit may overwrite those bytes.
    $midForeignSentinel = Join-Path $tmp 'foreign-mid.sentinel'
    Set-Content -LiteralPath $midForeignSentinel -Value 'ORIGINAL-USER-BYTES' -Encoding UTF8
    $midForeignFixture = New-LiveClosureFixture -SentinelPath $midForeignSentinel -DetectBehavior { param($phase) $phase -eq 'batch-1' }.GetNewClosure() -ProbeBehavior { $true }
    $midForeignRun = Invoke-LiveClosureFixture -Fixture $midForeignFixture -ConfigText $twoBundleConfig -Bundles @('alpha-plugin') -BatchSize 1
    Assert-True ($null -ne $midForeignRun.result) "foreign mid-batch: returns durable ATTENTION rather than throwing: $($midForeignRun.error)"
    if ($null -ne $midForeignRun.result) {
        Assert-Equal 'attention' $midForeignRun.result.terminal 'foreign mid-batch: freezes at ATTENTION'
        Assert-Match $midForeignRun.result.reasonCode '(?i)CONCURRENT|FOREIGN|HOST' 'foreign mid-batch: reason identifies concurrent host'
    }
    Assert-File $midForeignSentinel 'USER-FOREIGN-HOST-SENTINEL' 'foreign mid-batch: later commit/finalization cannot overwrite foreign-user bytes'
} catch {
    Assert-True $false "unhandled live-activation-closure test error: $($_.Exception.Message)`n$($_.ScriptStackTrace)"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL live-activation-closure: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS live-activation-closure: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
