# Workflow integration tests: mutation lock, entry-file state, commit and rollback.
# Run: pwsh -File test/ps/Workflow.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-dsh.cmd'
$hangPnpm = Join-Path $PSScriptRoot '..\fixtures\fake-pnpm-hang.cmd'
Import-Module $coreModule -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-workflow-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$profileDir = Join-Path $fixtureHome 'profiles\demo'
$candidate1 = Join-Path $tmp 'candidate1'
$candidate2 = Join-Path $tmp 'candidate2'
$candidate3 = Join-Path $tmp 'candidate3'
$candidate4 = Join-Path $tmp 'candidate4'
$entryPath = Join-Path $fixtureHome 'AUTO-UPGRADE-START-HERE.md'
$lockPath = Join-Path $fixtureHome 'auto-upgrade\locks\upgrade.lock'
New-Item -ItemType Directory -Force -Path $profileDir, $candidate1, $candidate2, $candidate3, $candidate4 | Out-Null
Set-Content -Path (Join-Path $profileDir 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
Set-Content -Path (Join-Path $candidate1 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
Set-Content -Path (Join-Path $candidate2 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.2.0"}}' -Encoding utf8
Set-Content -Path (Join-Path $candidate3 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.3.0"}}' -Encoding utf8
Set-Content -Path (Join-Path $candidate4 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.4.0"}}' -Encoding utf8
foreach ($candidateDir in @($candidate1, $candidate2, $candidate3, $candidate4)) {
    $pluginDir = Join-Path $candidateDir 'node_modules\demo-plugin'
    New-Item -ItemType Directory -Force -Path $pluginDir | Out-Null
    Set-Content -Path (Join-Path $pluginDir 'package.json') -Value '{"name":"demo-plugin","version":"1.4.0"}' -Encoding utf8
}

$lock = $null
try {
    # ------------------------------------------------------------ verify -> entry
    $v1 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-SkipInstall', '-CandidatePath', $candidate1, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj1 = $v1.json | ConvertFrom-Json
    Assert-Equal 0 $v1.code 'workflow: verify exit 0'
    Assert-Equal 'verified' $vj1.phase 'workflow: verify phase'
    Assert-True (Test-Path $entryPath) 'entry: written after verify'
    $entry = if (Test-Path $entryPath) { Get-Content $entryPath -Raw } else { '' }
    Assert-Match $entry ([regex]::Escape($vj1.txnId)) 'entry: verify writes transaction id'
    Assert-Match $entry '未动' 'entry: verify says production untouched'

    # ------------------------------------------------------------ DryRun never mutates, alone or combined
    $record1Path = Join-Path $fixtureHome "auto-upgrade\tx\$($vj1.txnId).json"
    $record1Hash = (Get-FileHash -LiteralPath $record1Path -Algorithm SHA256).Hash
    $journal1Hash = (Get-FileHash -LiteralPath (Join-Path $fixtureHome 'auto-upgrade\journal.jsonl') -Algorithm SHA256).Hash
    $dry = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-DryRun')
    $dryj = $dry.json | ConvertFrom-Json
    Assert-Equal 0 $dry.code 'dry-run: verified transaction is previewable'
    Assert-True $dryj.canExecute 'dry-run: shared planner says executable'
    Assert-Equal $record1Hash (Get-FileHash -LiteralPath $record1Path -Algorithm SHA256).Hash 'dry-run: transaction record unchanged'
    Assert-Equal $journal1Hash (Get-FileHash -LiteralPath (Join-Path $fixtureHome 'auto-upgrade\journal.jsonl') -Algorithm SHA256).Hash 'dry-run: journal unchanged'

    foreach ($conflict in @('-DryRun,-Rollback', '-DryRun,-Commit', '-Rollback,-Commit')) {
        $parts = $conflict -split ','
        $beforeHash = (Get-FileHash -LiteralPath $record1Path -Algorithm SHA256).Hash
        $conflicted = Invoke-Script (@($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId) + $parts)
        Assert-Equal 3 $conflicted.code "dry-run: $conflict is refused"
        Assert-Equal $beforeHash (Get-FileHash -LiteralPath $record1Path -Algorithm SHA256).Hash "dry-run: $conflict leaves the record unchanged"
        Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' "dry-run: $conflict leaves live untouched"
    }

    # ------------------------------------------------------------ every mutation is blocked by the lock
    $lock = Enter-AutoUpgradeLock -Path $lockPath
    Assert-True ($null -ne $lock) 'lock: acquired by test'
    $blockedConfirm = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Confirm')
    Assert-Equal 3 $blockedConfirm.code 'lock: confirm blocked'
    $blockedConfirmJson = $blockedConfirm.json | ConvertFrom-Json
    Assert-Equal 'locked' $blockedConfirmJson.status 'lock: confirm reports structured locked status'
    Assert-True (-not $blockedConfirmJson.ok) 'lock: confirm does not report ok=true'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'lock: blocked confirm leaves live untouched'
    $blockedCommit = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Commit')
    Assert-Equal 3 $blockedCommit.code 'lock: commit blocked'
    $blockedRestore = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId)
    Assert-Equal 3 $blockedRestore.code 'lock: restore blocked'
    $blockedRestoreDry = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-DryRun')
    Assert-Equal 3 $blockedRestoreDry.code 'lock: restore dry-run also respects the transaction lock'
    Assert-True (Test-Path (Join-Path $fixtureHome "auto-upgrade\shadow\$($vj1.txnId)")) 'lock: blocked restore keeps candidate'
    Exit-AutoUpgradeLock -Lock $lock
    $lock = $null

    # ------------------------------------------------------------ confirm -> commit -> entry
    $s1 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Confirm')
    Assert-Equal 0 $s1.code 'workflow: switch exit 0'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry '已切换' 'entry: switch writes promoted state'
    $blockedCommit2 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Commit')
    Assert-Equal 0 $blockedCommit2.code 'workflow: commit exit 0'
    $record = Get-Content (Join-Path $fixtureHome "auto-upgrade\tx\$($vj1.txnId).json") -Raw | ConvertFrom-Json
    Assert-Equal 'committed' $record.phase 'workflow: record committed'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry '已提交' 'entry: commit writes committed state'
    Assert-True ($entry -notmatch '待复验/提交') 'entry: commit clears pending wording'

    # ------------------------------------------------------------ second transaction -> rollback command
    $v2 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-SkipInstall', '-CandidatePath', $candidate2, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj2 = $v2.json | ConvertFrom-Json
    Assert-Equal 0 $v2.code 'workflow: second verify exit 0'
    $s2 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj2.txnId, '-Confirm')
    Assert-Equal 0 $s2.code 'workflow: second switch exit 0'
    $lock = Enter-AutoUpgradeLock -Path $lockPath
    Assert-True ($null -ne $lock) 'lock: reacquired for rollback test'
    $blockedRollback = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj2.txnId, '-Rollback')
    Assert-Equal 3 $blockedRollback.code 'lock: rollback blocked'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.2.0"}}' 'lock: blocked rollback leaves live candidate in place'
    Exit-AutoUpgradeLock -Lock $lock
    $lock = $null
    $dry = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $vj2.txnId, '-DryRun')
    $dryj = $dry.json | ConvertFrom-Json
    Assert-Equal 0 $dry.code 'workflow: restore dry-run exit 0'
    Assert-Equal 'rollback-activated' $dryj.action 'workflow: restore dry-run predicts the actual action'
    $r2 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj2.txnId, '-Rollback')
    Assert-Equal 0 $r2.code 'workflow: rollback exit 0'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry '已回滚' 'entry: rollback writes rolled-back state'
    Assert-Match $entry 'Invoke-AutoUpgradeScan\.ps1' 'entry: rollback offers a valid scan command'
    Assert-True ($entry -notmatch 'Invoke-AutoUpgradeVerify\.ps1 -Profiles') 'entry: rollback command does not use an invalid Verify parameter'

    # ------------------------------------------------------------ failed verify -> Restore auto-select
    $savedDumpExit = $env:FAKE_DUMP_EXIT
    try {
        $env:FAKE_DUMP_EXIT = '3'
        $v3 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-SkipInstall', '-CandidatePath', $candidate3, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    } finally {
        $env:FAKE_DUMP_EXIT = $savedDumpExit
    }
    $vj3 = $v3.json | ConvertFrom-Json
    Assert-Equal 2 $v3.code 'workflow: failed gate exits 2'
    Assert-Equal 'failed' $vj3.phase 'workflow: failed gate phase'
    $r3 = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome)
    Assert-Equal 0 $r3.code 'workflow: restore auto-selects a failed candidate'
    $rj3 = $r3.json | ConvertFrom-Json
    Assert-Equal 'aborted' $rj3.phase 'workflow: failed candidate aborted'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' 'workflow: failed candidate leaves live untouched'

    # ------------------------------------------------------------ terminal no-op must not hide a newer active transaction
    $v4 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-SkipInstall', '-CandidatePath', $candidate4, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj4 = $v4.json | ConvertFrom-Json
    Assert-Equal 0 $v4.code 'entry-current: fourth verify succeeds'
    $s4 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj4.txnId, '-Confirm')
    Assert-Equal 0 $s4.code 'entry-current: fourth transaction promoted'
    $oldNoop = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $vj3.txnId)
    $oldNoopj = $oldNoop.json | ConvertFrom-Json
    Assert-Equal 0 $oldNoop.code 'entry-current: old terminal restore is a successful no-op'
    Assert-True (-not $oldNoopj.changed) 'entry-current: old terminal restore reports changed=false'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry ([regex]::Escape($vj4.txnId)) 'entry-current: old no-op keeps the newer transaction in the entry file'
    $cleanup4 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj4.txnId, '-Rollback')
    Assert-Equal 0 $cleanup4.code 'entry-current: fourth transaction rolled back for cleanup'

    # ------------------------------------------------------------ rehearsal is never promotable
    $vRehearsal = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-SkipInstall', '-CandidatePath', $candidate4, '-NoBoot', '-DshCommand', $stub)
    $vRehearsalj = $vRehearsal.json | ConvertFrom-Json
    Assert-Equal 0 $vRehearsal.code 'rehearsal: dump-only verification completes'
    Assert-Equal 'rehearsed' $vRehearsalj.phase 'rehearsal: phase is distinct from verified'
    Assert-True (-not $vRehearsalj.readyToPromote) 'rehearsal: readyToPromote is false'
    $rehearsalDry = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vRehearsalj.txnId, '-DryRun')
    Assert-Equal 2 $rehearsalDry.code 'rehearsal: Switch refuses to preview promotion'
    $rehearsalCleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $vRehearsalj.txnId)
    Assert-Equal 0 $rehearsalCleanup.code 'rehearsal: candidate can be aborted'

    # ------------------------------------------------------------ incomplete candidate is rejected before gates
    $candidateBad = Join-Path $tmp 'candidate-bad'
    New-Item -ItemType Directory -Force -Path $candidateBad | Out-Null
    Set-Content -Path (Join-Path $candidateBad 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"9.9.9"}}' -Encoding utf8
    $badShape = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-SkipInstall', '-CandidatePath', $candidateBad, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    Assert-Equal 2 $badShape.code 'candidate-shape: missing dependency fails verification'
    $badShapej = $badShape.json | ConvertFrom-Json
    Assert-Equal 'failed' $badShapej.phase 'candidate-shape: transaction is failed'
    Assert-Match $badShapej.error 'missing declared dependencies' 'candidate-shape: failure names the missing dependency'

    # ------------------------------------------------------------ install timeout releases the transaction lock
    $hangStarted = Get-Date
    $hang = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.4.0', '-PnpmCommand', $hangPnpm, '-InstallTimeoutMs', '500', '-DshCommand', $stub)
    $hangj = $hang.json | ConvertFrom-Json
    $hangElapsed = [int]((Get-Date) - $hangStarted).TotalSeconds
    Assert-Equal 2 $hang.code 'install-timeout: verify fails with a gate/candidate exit code'
    Assert-Equal 'failed' $hangj.phase 'install-timeout: transaction converges to failed'
    Assert-Match $hangj.error 'timed out' 'install-timeout: error is explicit'
    Assert-True ($hangElapsed -lt 15) "install-timeout: returns within the budget ($hangElapsed s)"
    $lockAfterTimeout = Enter-AutoUpgradeLock -Path $lockPath
    Assert-True ($null -ne $lockAfterTimeout) 'install-timeout: transaction lock is released'
    if ($null -ne $lockAfterTimeout) { Exit-AutoUpgradeLock -Lock $lockAfterTimeout }
    $hangCleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $hangj.txnId)
    Assert-Equal 0 $hangCleanup.code 'install-timeout: failed candidate can be aborted'
} finally {
    if ($null -ne $lock) { Exit-AutoUpgradeLock -Lock $lock }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL workflow: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS workflow: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
