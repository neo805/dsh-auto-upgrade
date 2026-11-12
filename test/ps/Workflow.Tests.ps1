# Workflow integration tests: mutation lock, entry-file state, commit and rollback.
# Run: pwsh -File test/ps/Workflow.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'

function Resolve-WorkflowReportPath {
    param($Summary, [string]$HomeDir, [string]$Field = 'reportJson')
    $leaf = [System.IO.Path]::GetFileName([string]$Summary.$Field)
    return (Join-Path $HomeDir "auto-upgrade\reports\$leaf")
}
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$hangPnpm = Join-Path $PSScriptRoot '..\fixtures\fake-pnpm-hang.cmd'
Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force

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
$candidateVersions = @{
    $candidate1 = '1.1.0'
    $candidate2 = '1.2.0'
    $candidate3 = '1.3.0'
    $candidate4 = '1.4.0'
}
foreach ($candidateDir in @($candidate1, $candidate2, $candidate3, $candidate4)) {
    $pluginDir = Join-Path $candidateDir 'node_modules\demo-plugin'
    New-Item -ItemType Directory -Force -Path $pluginDir | Out-Null
    $version = $candidateVersions[$candidateDir]
    Set-Content -Path (Join-Path $pluginDir 'package.json') -Value ('{"name":"demo-plugin","version":"' + $version + '"}') -Encoding utf8
}

$lock = $null
try {
    # ------------------------------------------------------------ verify -> entry
    $v1 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $candidate1, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj1 = $v1.json | ConvertFrom-Json
    Assert-Equal 0 $v1.code 'workflow: verify exit 0'
    Assert-Equal 'verified' $vj1.phase 'workflow: verify phase'
    Assert-True (Test-Path $entryPath) 'entry: written after verify'
    $entry = if (Test-Path $entryPath) { Get-Content $entryPath -Raw } else { '' }
    Assert-Match $entry ([regex]::Escape($vj1.txnId)) 'entry: verify writes transaction id'
    Assert-Match $entry '未动' 'entry: verify says production untouched'
    $vReport1Path = Resolve-WorkflowReportPath -Summary $vj1 -HomeDir $fixtureHome
    Assert-True ($v1.text -notmatch [regex]::Escape($fixtureHome)) 'verify-cli: stdout contains no absolute home path'
    Assert-Match $v1.text '\$DSH_HOME' 'verify-cli: stdout uses the home placeholder'
    $vReport1 = Get-Content -LiteralPath $vReport1Path -Raw | ConvertFrom-Json
    Assert-True $vReport1.finalized 'verify-report: success is finalized'
    Assert-True $vReport1.evidenceComplete 'verify-report: success evidence is complete'
    Assert-True $vReport1.readyToPromote 'verify-report: success is promotable'
    Assert-Equal 'verified' $vReport1.verificationLevel 'verify-report: level is verified'
    $txRecord1 = Get-Content -LiteralPath (Join-Path $fixtureHome "auto-upgrade\tx\$($vj1.txnId).json") -Raw | ConvertFrom-Json
    Assert-True $txRecord1.evidenceComplete 'verify-tx: evidence complete matches report'
    Assert-True $txRecord1.readyToPromote 'verify-tx: ready matches report'
    Assert-Equal $vj1.reportHash $txRecord1.reportHash 'verify-tx: report hash is bound to the transaction'

    # A read-only scan must not erase an active verification's recovery entry.
    $scanAfterVerify = Invoke-Script @($scanScript, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $scanAfterVerify.code 'scan-active: scan succeeds beside verified transaction'
    $entryAfterScan = Get-Content $entryPath -Raw
    Assert-Match $entryAfterScan ([regex]::Escape($vj1.txnId)) 'scan-active: verified txn id survives scan'
    Assert-Match $entryAfterScan ('Restore-AutoUpgrade\.ps1.*' + [regex]::Escape($vj1.txnId)) 'scan-active: restore command survives scan'
    Assert-Equal $vj1.txnId (Get-AutoUpgradeState -DshHome $fixtureHome).activeTransaction 'scan-active: active pointer survives scan'

    # ------------------------------------------------------------ DryRun never mutates, alone or combined
    $record1Path = Join-Path $fixtureHome "auto-upgrade\tx\$($vj1.txnId).json"
    $record1Hash = (Get-FileHash -LiteralPath $record1Path -Algorithm SHA256).Hash
    $journal1Hash = (Get-FileHash -LiteralPath (Join-Path $fixtureHome 'auto-upgrade\journal.jsonl') -Algorithm SHA256).Hash
    $dry = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-DryRun', '-DshCommand', $stub)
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
    $blockedConfirm = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 3 $blockedConfirm.code 'lock: confirm blocked'
    $blockedConfirmJson = $blockedConfirm.json | ConvertFrom-Json
    Assert-Equal 'locked' $blockedConfirmJson.status 'lock: confirm reports structured locked status'
    Assert-True (-not $blockedConfirmJson.ok) 'lock: confirm does not report ok=true'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'lock: blocked confirm leaves live untouched'
    $blockedCommit = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Commit')
    Assert-Equal 3 $blockedCommit.code 'lock: commit blocked'
    $blockedRestore = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj1.txnId)
    Assert-Equal 3 $blockedRestore.code 'lock: restore blocked'
    $blockedRestoreDry = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj1.txnId, '-DryRun')
    Assert-Equal 3 $blockedRestoreDry.code 'lock: restore dry-run also respects the transaction lock'
    Assert-True (Test-Path (Join-Path $fixtureHome "auto-upgrade\shadow\$($vj1.txnId)")) 'lock: blocked restore keeps candidate'
    Exit-AutoUpgradeLock -Lock $lock
    $lock = $null

    # ------------------------------------------------------------ confirm -> commit -> entry
    $s1 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $s1.code 'workflow: switch exit 0'
    $s1j = $s1.json | ConvertFrom-Json
    Assert-Match $s1j.next 'Invoke-AutoUpgradeSwitch\.ps1.*-Postcheck' 'switch-next: promoted candidate points to standalone Postcheck'
    Assert-True ($s1j.next -notmatch '-Commit') 'switch-next: Commit is not offered before health evidence'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry '已切换' 'entry: switch writes promoted state'
    $scanAfterSwitch = Invoke-Script @($scanScript, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $scanAfterSwitch.code 'scan-active: scan succeeds beside promoted transaction'
    $entryAfterSwitchScan = Get-Content $entryPath -Raw
    Assert-Match $entryAfterSwitchScan ([regex]::Escape($vj1.txnId)) 'scan-active: promoted txn id survives scan'
    Assert-Match $entryAfterSwitchScan '已切换' 'scan-active: promoted production state survives scan'
    $postcheck1 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $postcheck1.code 'workflow: standalone Postcheck succeeds before Commit'
    $blockedCommit2 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 0 $blockedCommit2.code 'workflow: commit exit 0'
    $record = Get-Content (Join-Path $fixtureHome "auto-upgrade\tx\$($vj1.txnId).json") -Raw | ConvertFrom-Json
    Assert-Equal 'committed' $record.phase 'workflow: record committed'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry '已提交' 'entry: commit writes committed state'
    Assert-True ($entry -notmatch '待复验/提交') 'entry: commit clears pending wording'
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $fixtureHome).activeTransaction 'active: terminal commit clears active'
    $scanAfterTerminal = Invoke-Script @($scanScript, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $scanAfterTerminal.code 'scan-terminal: scan succeeds after commit'
    $entryAfterTerminal = Get-Content $entryPath -Raw
    Assert-Match $entryAfterTerminal 'IDLE（只读扫描完成）' 'scan-terminal: terminal scan restores idle entry'

    # ------------------------------------------------------------ failed DryRun never rewrites recovery state
    $foreignHome = Join-Path $tmp 'foreign-home'
    $foreignTx = Join-Path $foreignHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $foreignTx | Out-Null
    Copy-Item -LiteralPath $record1Path -Destination (Join-Path $foreignTx "$($vj1.txnId).json")
    $foreignEntry = Join-Path $foreignHome 'AUTO-UPGRADE-START-HERE.md'
    Set-Content -LiteralPath $foreignEntry -Value 'preserve-me-dry-run' -Encoding utf8
    $foreignRecordHash = (Get-FileHash -LiteralPath (Join-Path $foreignTx "$($vj1.txnId).json") -Algorithm SHA256).Hash
    $failedSwitchDry = Invoke-Script @($switchScript, '-DshHome', $foreignHome, '-TxnId', $vj1.txnId, '-DryRun')
    Assert-Equal 2 $failedSwitchDry.code 'dry-run-contract: invalid context fails'
    Assert-Equal 'preserve-me-dry-run' (Get-Content -LiteralPath $foreignEntry -Raw).Trim() 'dry-run-contract: failed Switch DryRun leaves entry untouched'
    Assert-Equal $foreignRecordHash (Get-FileHash -LiteralPath (Join-Path $foreignTx "$($vj1.txnId).json") -Algorithm SHA256).Hash 'dry-run-contract: failed Switch DryRun leaves transaction untouched'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $foreignHome 'auto-upgrade\state.json'))) 'dry-run-contract: failed Switch DryRun writes no state'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $foreignHome 'auto-upgrade\journal.jsonl'))) 'dry-run-contract: failed Switch DryRun writes no journal'

    Set-Content -LiteralPath $foreignEntry -Value 'preserve-me-restore' -Encoding utf8
    $failedRestoreDry = Invoke-Script @($restoreScript, '-DshHome', $foreignHome, '-TxnId', $vj1.txnId, '-DryRun')
    Assert-Equal 2 $failedRestoreDry.code 'dry-run-contract: invalid-context Restore DryRun fails'
    Assert-Equal 'preserve-me-restore' (Get-Content -LiteralPath $foreignEntry -Raw).Trim() 'dry-run-contract: failed Restore DryRun leaves entry untouched'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $foreignHome 'auto-upgrade\state.json'))) 'dry-run-contract: failed Restore DryRun writes no state'

    # ------------------------------------------------------------ second transaction -> rollback command
    $v2 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.2.0', '-SkipInstall', '-CandidatePath', $candidate2, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj2 = $v2.json | ConvertFrom-Json
    Assert-Equal 0 $v2.code 'workflow: second verify exit 0'
    $s2 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj2.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $s2.code 'workflow: second switch exit 0'
    $oldCommitRetry = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj1.txnId, '-Commit')
    Assert-Equal 0 $oldCommitRetry.code 'old-commit: committed retry remains idempotent beside newer txn'
    $oldCommitRetryJson = $oldCommitRetry.json | ConvertFrom-Json
    Assert-True (-not $oldCommitRetryJson.changed) 'old-commit: retry reports no filesystem change'
    Assert-Match (Get-Content $entryPath -Raw) ([regex]::Escape($vj2.txnId)) 'old-commit: newer entry is preserved'
    Assert-Equal $vj2.txnId (Get-AutoUpgradeState -DshHome $fixtureHome).activeTransaction 'old-commit: newer active pointer is preserved'
    $lock = Enter-AutoUpgradeLock -Path $lockPath
    Assert-True ($null -ne $lock) 'lock: reacquired for rollback test'
    $blockedRollback = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj2.txnId, '-Rollback', '-DshCommand', $stub)
    Assert-Equal 3 $blockedRollback.code 'lock: rollback blocked'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.2.0"}}' 'lock: blocked rollback leaves live candidate in place'
    Exit-AutoUpgradeLock -Lock $lock
    $lock = $null
    $dry = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj2.txnId, '-DryRun')
    $dryj = $dry.json | ConvertFrom-Json
    Assert-Equal 0 $dry.code 'workflow: restore dry-run exit 0'
    Assert-Equal 'rollback-activated' $dryj.action 'workflow: restore dry-run predicts the actual action'
    $r2 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj2.txnId, '-Rollback', '-DshCommand', $stub)
    Assert-Equal 0 $r2.code 'workflow: rollback exit 0'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry '已回滚' 'entry: rollback writes rolled-back state'
    Assert-Match $entry 'Invoke-AutoUpgradeScan\.ps1' 'entry: rollback offers a valid scan command'
    Assert-True ($entry -notmatch 'Invoke-AutoUpgradeVerify\.ps1 -Profiles') 'entry: rollback command does not use an invalid Verify parameter'

    # ------------------------------------------------------------ failed verify -> Restore auto-select
    $savedDumpExit = $env:FAKE_DUMP_EXIT
    try {
        $env:FAKE_DUMP_EXIT = '3'
        $v3 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.3.0', '-SkipInstall', '-CandidatePath', $candidate3, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    } finally {
        $env:FAKE_DUMP_EXIT = $savedDumpExit
    }
    $vj3 = $v3.json | ConvertFrom-Json
    Assert-Equal 2 $v3.code 'workflow: failed gate exits 2'
    Assert-Equal 'failed' $vj3.phase 'workflow: failed gate phase'
    $vReport3Path = Resolve-WorkflowReportPath -Summary $vj3 -HomeDir $fixtureHome
    $vReport3 = Get-Content -LiteralPath $vReport3Path -Raw | ConvertFrom-Json
    Assert-Equal 'failed' $vReport3.verificationLevel 'verify-report: failed gate is not labelled verified'
    Assert-True (-not $vReport3.readyToPromote) 'verify-report: failed gate is not promotable'
    Assert-True (-not $vReport3.evidenceComplete) 'verify-report: failed gate has incomplete evidence'
    $v3MdPath = [System.IO.Path]::ChangeExtension($vReport3Path, '.md')
    Assert-Match (Get-Content -LiteralPath $v3MdPath -Raw) '验证级别：failed' 'verify-report: failed markdown states failed, not pending'
    $r3 = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub)
    Assert-Equal 0 $r3.code 'workflow: restore auto-selects a failed candidate'
    $rj3 = $r3.json | ConvertFrom-Json
    Assert-Equal 'aborted' $rj3.phase 'workflow: failed candidate aborted'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' 'workflow: failed candidate leaves live untouched'

    # ------------------------------------------------------------ terminal no-op must not hide a newer active transaction
    $v4 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.4.0', '-SkipInstall', '-CandidatePath', $candidate4, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj4 = $v4.json | ConvertFrom-Json
    Assert-Equal 0 $v4.code 'entry-current: fourth verify succeeds'
    $s4 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj4.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $s4.code 'entry-current: fourth transaction promoted'
    $oldNoop = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj3.txnId)
    $oldNoopj = $oldNoop.json | ConvertFrom-Json
    Assert-Equal 0 $oldNoop.code 'entry-current: old terminal restore is a successful no-op'
    Assert-True (-not $oldNoopj.changed) 'entry-current: old terminal restore reports changed=false'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry ([regex]::Escape($vj4.txnId)) 'entry-current: old no-op keeps the newer transaction in the entry file'
    $cleanup4 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj4.txnId, '-Rollback', '-DshCommand', $stub)
    Assert-Equal 0 $cleanup4.code 'entry-current: fourth transaction rolled back for cleanup'

    # ------------------------------------------------------------ rehearsal is never promotable
    $vRehearsal = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.4.0', '-SkipInstall', '-CandidatePath', $candidate4, '-NoBoot', '-DshCommand', $stub)
    $vRehearsalj = $vRehearsal.json | ConvertFrom-Json
    Assert-Equal 0 $vRehearsal.code 'rehearsal: dump-only verification completes'
    Assert-Equal 'rehearsed' $vRehearsalj.phase 'rehearsal: phase is distinct from verified'
    Assert-True (-not $vRehearsalj.readyToPromote) 'rehearsal: readyToPromote is false'
    $vRehearsalReportPath = Resolve-WorkflowReportPath -Summary $vRehearsalj -HomeDir $fixtureHome
    $vRehearsalReport = Get-Content -LiteralPath $vRehearsalReportPath -Raw | ConvertFrom-Json
    Assert-Equal 'rehearsed' $vRehearsalReport.verificationLevel 'rehearsal-report: level is rehearsed'
    Assert-True $vRehearsalReport.evidenceComplete 'rehearsal-report: report evidence is finalized'
    Assert-True (-not $vRehearsalReport.readyToPromote) 'rehearsal-report: report is never promotable'
    $rehearsalDry = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vRehearsalj.txnId, '-DryRun')
    Assert-Equal 2 $rehearsalDry.code 'rehearsal: Switch refuses to preview promotion'
    $rehearsalCleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vRehearsalj.txnId)
    Assert-Equal 0 $rehearsalCleanup.code 'rehearsal: candidate can be aborted'

    # ------------------------------------------------------------ incomplete candidate is rejected before gates
    $candidateBad = Join-Path $tmp 'candidate-bad'
    New-Item -ItemType Directory -Force -Path $candidateBad | Out-Null
    Set-Content -Path (Join-Path $candidateBad 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"9.9.9"}}' -Encoding utf8
    $badShape = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '9.9.9', '-SkipInstall', '-CandidatePath', $candidateBad, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    Assert-Equal 2 $badShape.code 'candidate-shape: missing dependency fails verification'
    $badShapej = $badShape.json | ConvertFrom-Json
    Assert-Equal 'failed' $badShapej.phase 'candidate-shape: transaction is failed'
    Assert-Match $badShapej.error 'missing declared dependencies' 'candidate-shape: failure names the missing dependency'
    $badShapeCleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $badShapej.txnId)
    Assert-Equal 0 $badShapeCleanup.code 'candidate-shape: failed transaction is aborted before the next verify'

    $candidateMismatch = Join-Path $tmp 'candidate-mismatch'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidateMismatch 'node_modules\demo-plugin') | Out-Null
    Set-Content -Path (Join-Path $candidateMismatch 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.2.0"}}' -Encoding utf8
    Set-Content -Path (Join-Path $candidateMismatch 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.4.0"}' -Encoding utf8
    $mismatch = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.2.0', '-SkipInstall', '-CandidatePath', $candidateMismatch, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $mismatchj = $mismatch.json | ConvertFrom-Json
    Assert-Equal 2 $mismatch.code 'candidate-version: mismatched installed version fails'
    Assert-Equal 'failed' $mismatchj.phase 'candidate-version: transaction is failed'
    Assert-Match $mismatchj.error 'does not satisfy requested' 'candidate-version: mismatch is explicit'
    $mismatchCleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $mismatchj.txnId)
    Assert-Equal 0 $mismatchCleanup.code 'candidate-version: failed transaction is aborted before the next verify'

    $candidateTag = Join-Path $tmp 'candidate-tag'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidateTag 'node_modules\demo-plugin') | Out-Null
    Set-Content -Path (Join-Path $candidateTag 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"latest"}}' -Encoding utf8
    Set-Content -Path (Join-Path $candidateTag 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.4.0"}' -Encoding utf8
    $tagRun = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', 'latest', '-SkipInstall', '-CandidatePath', $candidateTag, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $tagj = $tagRun.json | ConvertFrom-Json
    Assert-Equal 2 $tagRun.code 'candidate-version: moving dist-tag fails'
    Assert-Match $tagj.error 'moving dist-tag' 'candidate-version: dist-tag reason is explicit'
    $tagCleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $tagj.txnId)
    Assert-Equal 0 $tagCleanup.code 'candidate-version: dist-tag transaction is aborted before the next verify'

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
    $hangCleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $hangj.txnId)
    Assert-Equal 0 $hangCleanup.code 'install-timeout: failed candidate can be aborted'

    # ------------------------------------------------------------ restore reports a physical change even if entry persistence fails
    $candidate5 = Join-Path $tmp 'candidate5'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidate5 'node_modules\demo-plugin') | Out-Null
    Set-Content -Path (Join-Path $candidate5 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.5.0"}}' -Encoding utf8
    Set-Content -Path (Join-Path $candidate5 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.5.0"}' -Encoding utf8
    $v5 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.5.0', '-SkipInstall', '-CandidatePath', $candidate5, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj5 = $v5.json | ConvertFrom-Json
    Assert-Equal 0 $v5.code 'restore-truth: fifth verify succeeds'
    $s5 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj5.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $s5.code 'restore-truth: fifth transaction promoted'
    $entryLock = [System.IO.File]::Open($entryPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $r5 = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj5.txnId)
    } finally {
        $entryLock.Dispose()
    }
    $rj5 = $r5.json | ConvertFrom-Json
    Assert-Equal 1 $r5.code 'restore-truth: failed entry write returns failure'
    Assert-True $rj5.changed 'restore-truth: changed reflects the completed rollback'
    Assert-Equal 'rolled-back' $rj5.phase 'restore-truth: reported phase matches disk'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' 'restore-truth: live is restored before the entry write fails'

    $r5Retry = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj5.txnId)
    $rj5Retry = $r5Retry.json | ConvertFrom-Json
    Assert-Equal 0 $r5Retry.code 'restore-retry: terminal noop repairs after entry failure'
    Assert-True $rj5Retry.changed 'restore-retry: repair is reported as a change'
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $fixtureHome).activeTransaction 'restore-retry: stale active owner is cleared'
    Assert-Match (Get-Content $entryPath -Raw) '已恢复' 'restore-retry: entry is repaired to rolled-back state'

    # ------------------------------------------------------------ verify evidence never persists machine paths
    $candidate6 = Join-Path $tmp 'candidate6'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidate6 'node_modules\demo-plugin') | Out-Null
    Set-Content -Path (Join-Path $candidate6 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"file:C:\\Users\\Sample\\private.tgz"}}' -Encoding utf8
    Set-Content -Path (Join-Path $candidate6 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.6.0"}' -Encoding utf8
    $v6 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', 'file:C:\Users\Sample\private.tgz', '-SkipInstall', '-CandidatePath', $candidate6, '-NoBoot', '-DshCommand', $stub)
    $vj6 = $v6.json | ConvertFrom-Json
    Assert-Equal 0 $v6.code 'verify-redaction: file-spec candidate succeeds'
    $v6ReportPath = Resolve-WorkflowReportPath -Summary $vj6 -HomeDir $fixtureHome
    $v6Raw = Get-Content -LiteralPath $v6ReportPath -Raw
    Assert-True ($v6Raw -notmatch 'Sample') 'verify-redaction: foreign user path is replaced'
    Assert-True ($v6Raw -notmatch [regex]::Escape($fixtureHome)) 'verify-redaction: custom home is replaced'
    Assert-Match $v6Raw '\$DSH_HOME' 'verify-redaction: placeholder is persisted'
    $v6Cleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj6.txnId)
    Assert-Equal 0 $v6Cleanup.code 'verify-redaction: rehearsal is aborted before the next verify'

    # ------------------------------------------------------------ gate-written candidate manifests stay promotable
    $candidate7 = Join-Path $tmp 'candidate7'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidate7 'node_modules\demo-plugin') | Out-Null
    Set-Content -Path (Join-Path $candidate7 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.7.0"}}' -Encoding utf8
    Set-Content -Path (Join-Path $candidate7 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.7.0"}' -Encoding utf8
    $savedBootWrite = $env:FAKE_BOOT_WRITE_SETTINGS
    try {
        $env:FAKE_BOOT_WRITE_SETTINGS = 'during-boot'
        $v7 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.7.0', '-SkipInstall', '-CandidatePath', $candidate7, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    } finally {
        $env:FAKE_BOOT_WRITE_SETTINGS = $savedBootWrite
    }
    $vj7 = $v7.json | ConvertFrom-Json
    Assert-Equal 0 $v7.code 'boot-write: verify succeeds when gate writes a candidate manifest'
    Assert-True (Test-Path -LiteralPath (Join-Path $fixtureHome "auto-upgrade\shadow\$($vj7.txnId)\home\profiles\demo\settings.yaml")) 'boot-write: settings were written inside the candidate'
    $dry7 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj7.txnId, '-DryRun', '-DshCommand', $stub)
    $dryj7 = $dry7.json | ConvertFrom-Json
    Assert-Equal 0 $dry7.code 'boot-write: dry-run accepts the final candidate fingerprint'
    Assert-True $dryj7.canExecute 'boot-write: candidate remains promotable after gate writes'
    $v7Cleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj7.txnId)
    Assert-Equal 0 $v7Cleanup.code 'boot-write: candidate can be aborted'

    # ------------------------------------------------------------ a gate rewrite of the exact target is refused after boot
    $candidate13 = Join-Path $tmp 'candidate13'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidate13 'node_modules\demo-plugin') | Out-Null
    Set-Content -Path (Join-Path $candidate13 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.13.0"}}' -Encoding utf8
    Set-Content -Path (Join-Path $candidate13 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.13.0"}' -Encoding utf8
    $savedRewriteTarget = $env:FAKE_BOOT_REWRITE_TARGET
    try {
        $env:FAKE_BOOT_REWRITE_TARGET = '9.9.9'
        $v13 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.13.0', '-SkipInstall', '-CandidatePath', $candidate13, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    } finally {
        $env:FAKE_BOOT_REWRITE_TARGET = $savedRewriteTarget
    }
    $vj13 = $v13.json | ConvertFrom-Json
    Assert-Equal 2 $v13.code 'boot-target-drift: post-gate shape mismatch fails verification'
    Assert-Equal 'failed' $vj13.phase 'boot-target-drift: transaction converges to failed'
    Assert-Match $vj13.error 'does not satisfy requested' 'boot-target-drift: changed exact target is named'
    $dry13 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj13.txnId, '-DryRun')
    Assert-Equal 2 $dry13.code 'boot-target-drift: failed transaction cannot be promoted'
    $v13Cleanup = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-DshCommand', $stub, '-TxnId', $vj13.txnId)
    Assert-Equal 0 $v13Cleanup.code 'boot-target-drift: failed candidate can be aborted'

    # ------------------------------------------------------------ postcheck really runs and survives runtime writes
    $savedPostcheckSettings = $env:FAKE_BOOT_WRITE_SETTINGS
    $savedPostcheckMarker = $env:FAKE_BOOT_NO_MARKER
    try {
        $candidate8 = Join-Path $tmp 'candidate8'
        New-Item -ItemType Directory -Force -Path (Join-Path $candidate8 'node_modules\demo-plugin') | Out-Null
        Set-Content -Path (Join-Path $candidate8 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.8.0"}}' -Encoding utf8
        Set-Content -Path (Join-Path $candidate8 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.8.0"}' -Encoding utf8
        $v8 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.8.0', '-SkipInstall', '-CandidatePath', $candidate8, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
        $vj8 = $v8.json | ConvertFrom-Json
        Assert-Equal 0 $v8.code 'postcheck: verification succeeds'

        $env:FAKE_BOOT_WRITE_SETTINGS = 'postcheck-success'
        Remove-Item Env:FAKE_BOOT_NO_MARKER -ErrorAction SilentlyContinue
        $s8 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj8.txnId, '-Confirm', '-Postcheck', '-DshCommand', $stub)
        $sj8 = $s8.json | ConvertFrom-Json
        Assert-Equal 0 $s8.code ('postcheck: successful switch exits 0 :: ' + $s8.text)
        Assert-True ($null -ne $sj8.postcheck) 'postcheck: result is present instead of null'
        Assert-True ($null -ne $sj8.postcheck -and [bool]$sj8.postcheck.ok) 'postcheck: result reports success'
        Assert-Equal 200 $sj8.postcheck.status 'postcheck: live HTTP probe ran'
        Assert-True (Test-Path -LiteralPath (Join-Path $profileDir 'settings.yaml')) 'postcheck: live gate really executed'
        $c8 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj8.txnId, '-Commit', '-DshCommand', $stub)
        $cj8 = $c8.json | ConvertFrom-Json
        Assert-Equal 0 $c8.code 'postcheck: commit still succeeds after runtime settings write'
        Assert-Equal 'committed' $cj8.phase 'postcheck: committed phase after runtime settings write'

        $candidate9 = Join-Path $tmp 'candidate9'
        New-Item -ItemType Directory -Force -Path (Join-Path $candidate9 'node_modules\demo-plugin') | Out-Null
        Set-Content -Path (Join-Path $candidate9 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.9.0"}}' -Encoding utf8
        Set-Content -Path (Join-Path $candidate9 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.9.0"}' -Encoding utf8
        $v9 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.9.0', '-SkipInstall', '-CandidatePath', $candidate9, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
        $vj9 = $v9.json | ConvertFrom-Json
        Assert-Equal 0 $v9.code 'postcheck-fail: verification succeeds'

        $env:FAKE_BOOT_WRITE_SETTINGS = 'postcheck-failure'
        $env:FAKE_BOOT_NO_MARKER = '1'
        $s9 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj9.txnId, '-Confirm', '-Postcheck', '-DshCommand', $stub)
        $sj9 = $s9.json | ConvertFrom-Json
        Assert-Equal 2 $s9.code 'postcheck-fail: failed postcheck exits 2'
        Assert-Equal 'rolled-back' $sj9.phase 'postcheck-fail: automatic rollback converges'
        Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.8.0"}}' 'postcheck-fail: live is back on the previous version'
        Assert-Match (Get-Content -LiteralPath (Join-Path $profileDir 'settings.yaml') -Raw) 'postcheck-success' 'postcheck-fail: previous runtime settings are restored'
        Assert-Equal $null (Get-AutoUpgradeState -DshHome $fixtureHome).activeTransaction 'postcheck-fail: active ownership is cleared after rollback'
        $env:FAKE_BOOT_WRITE_SETTINGS = $savedPostcheckSettings
        $env:FAKE_BOOT_NO_MARKER = $savedPostcheckMarker

        $candidate10 = Join-Path $tmp 'candidate10'
        New-Item -ItemType Directory -Force -Path (Join-Path $candidate10 'node_modules\demo-plugin') | Out-Null
        Set-Content -Path (Join-Path $candidate10 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.10.0"}}' -Encoding utf8
        Set-Content -Path (Join-Path $candidate10 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.10.0"}' -Encoding utf8
        $v10 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.10.0', '-SkipInstall', '-CandidatePath', $candidate10, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
        $vj10 = $v10.json | ConvertFrom-Json
        Assert-Equal 0 $v10.code 'commit-repair: verification succeeds'
        $s10 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj10.txnId, '-Confirm', '-DshCommand', $stub)
        Assert-Equal 0 $s10.code 'commit-repair: promotion succeeds'
        $p10 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj10.txnId, '-Postcheck', '-DshCommand', $stub)
        Assert-Equal 0 $p10.code 'commit-repair: health evidence is recorded before entry failure'

        $entryLock = [System.IO.File]::Open($entryPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $c10 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj10.txnId, '-Commit', '-DshCommand', $stub)
        } finally {
            $entryLock.Dispose()
        }
        $cj10 = $c10.json | ConvertFrom-Json
        Assert-Equal 1 $c10.code 'commit-repair: entry write failure exits 1'
        Assert-Equal 'committed' $cj10.phase 'commit-repair: transaction is committed before entry failure'
        Assert-True $cj10.changed 'commit-repair: persisted phase change is reported'
        Assert-Match $cj10.next 'Invoke-AutoUpgradeSwitch\.ps1.*-Commit' 'commit-repair: guidance points to idempotent Commit, not Restore'

        $c10Retry = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj10.txnId, '-Commit', '-DshCommand', $stub)
        $cj10Retry = $c10Retry.json | ConvertFrom-Json
        Assert-Equal 0 $c10Retry.code 'commit-repair: idempotent Commit retry exits 0'
        Assert-True ($null -ne $cj10Retry.PSObject.Properties['alreadyCommitted'] -and [bool]$cj10Retry.alreadyCommitted) ('commit-repair: retry reports already committed :: ' + $c10Retry.text)
        Assert-True ($null -ne $cj10Retry.PSObject.Properties['entryUpdated'] -and [bool]$cj10Retry.entryUpdated) ('commit-repair: retry repairs the entry :: ' + $c10Retry.text)
        Assert-True ($null -ne $cj10Retry.PSObject.Properties['changed'] -and [bool]$cj10Retry.changed) 'commit-repair: retry reports the entry repair as changed'
        Assert-Equal $null (Get-AutoUpgradeState -DshHome $fixtureHome).activeTransaction 'commit-repair: retry clears the active owner'

        $candidate11 = Join-Path $tmp 'candidate11'
        New-Item -ItemType Directory -Force -Path (Join-Path $candidate11 'node_modules\demo-plugin') | Out-Null
        Set-Content -Path (Join-Path $candidate11 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.11.0"}}' -Encoding utf8
        Set-Content -Path (Join-Path $candidate11 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.11.0"}' -Encoding utf8
        $lockedOutput = Join-Path $tmp 'verify-output-locked.json'
        Set-Content -Path $lockedOutput -Value '{}' -Encoding utf8
        $outputLock = [System.IO.File]::Open($lockedOutput, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $v11 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.11.0', '-SkipInstall', '-CandidatePath', $candidate11, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000', '-OutputPath', $lockedOutput)
        } finally {
            $outputLock.Dispose()
        }
        $vj11 = $v11.json | ConvertFrom-Json
        Assert-Equal 1 $v11.code 'output-path: locked file changes the CLI exit code only'
        Assert-Equal 'verified' $vj11.phase 'output-path: transaction remains verified'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$vj11.outputError)) 'output-path: error is structured in stdout'
        Assert-Match (Get-Content -LiteralPath $entryPath -Raw) 'VERIFIED' 'output-path: final entry remains VERIFIED'
        Assert-True ((Get-Content -LiteralPath $entryPath -Raw) -notmatch 'FAILED') 'output-path: final entry is not downgraded'

        $copiedHome = Join-Path $tmp 'copied-home'
        Copy-Item -LiteralPath $fixtureHome -Destination $copiedHome -Recurse -Force
        $copiedRestore = Invoke-Script @($restoreScript, '-DshHome', $copiedHome, '-DshCommand', $stub, '-TxnId', $vj11.txnId)
        Assert-Equal 2 $copiedRestore.code 'context: copied home restore is refused'
        Assert-Match $copiedRestore.text 'another home' 'context: copied home refusal names the foreign path'
        Assert-File (Join-Path $copiedHome 'profiles\demo\package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.10.0"}}' 'context: copied live is untouched'

        $s11 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj11.txnId, '-Confirm', '-DshCommand', $stub)
        Assert-Equal 0 $s11.code 'rollback-repair: switch succeeds'
        $entryLock = [System.IO.File]::Open($entryPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $r11 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj11.txnId, '-Rollback', '-DshCommand', $stub)
        } finally {
            $entryLock.Dispose()
        }
        $rj11 = $r11.json | ConvertFrom-Json
        Assert-Equal 1 $r11.code 'rollback-repair: entry failure returns failure after physical rollback'
        Assert-Equal 'rolled-back' $rj11.phase 'rollback-repair: physical phase is rolled-back'
        Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.10.0"}}' 'rollback-repair: live was restored before entry failure'
        $r11Retry = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj11.txnId, '-Rollback', '-DshCommand', $stub)
        $rj11Retry = $r11Retry.json | ConvertFrom-Json
        Assert-Equal 0 $r11Retry.code 'rollback-repair: same Rollback retry succeeds'
        Assert-True ([bool]$rj11Retry.changed) 'rollback-repair: retry reports the repaired entry'
        Assert-Equal $null (Get-AutoUpgradeState -DshHome $fixtureHome).activeTransaction 'rollback-repair: retry clears the active owner'

        $candidate12 = Join-Path $tmp 'candidate12'
        New-Item -ItemType Directory -Force -Path (Join-Path $candidate12 'node_modules\demo-plugin') | Out-Null
        Set-Content -Path (Join-Path $candidate12 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.12.0"}}' -Encoding utf8
        Set-Content -Path (Join-Path $candidate12 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.12.0"}' -Encoding utf8
        $v12 = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.12.0', '-SkipInstall', '-CandidatePath', $candidate12, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
        $vj12 = $v12.json | ConvertFrom-Json
        Assert-Equal 0 $v12.code 'postcheck-entry: verify succeeds'
        $s12 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj12.txnId, '-Confirm', '-DshCommand', $stub)
        Assert-Equal 0 $s12.code 'postcheck-entry: promotion succeeds'
        $postcheckEntryLock = [System.IO.File]::Open($entryPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $p12 = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj12.txnId, '-Postcheck', '-DshCommand', $stub)
        } finally {
            $postcheckEntryLock.Dispose()
        }
        $pj12 = $p12.json | ConvertFrom-Json
        Assert-Equal 1 $p12.code 'postcheck-entry: entry failure is reported after health evidence'
        Assert-Equal 'promoted' $pj12.phase 'postcheck-entry: phase remains promoted'
        Assert-True ([bool]$pj12.changed) 'postcheck-entry: persisted attestation is reported as changed'
        Assert-Match $pj12.next 'Restore-AutoUpgrade\.ps1' 'postcheck-entry: recovery guidance is preserved'

        $closeHome = Join-Path $tmp 'close-failed-home'
        $closeLive = Join-Path $closeHome 'profiles\demo'
        $closeData = Join-Path $closeHome 'auto-upgrade'
        $closeCandidate = Join-Path $closeData 'shadow\close-1\home\profiles\demo'
        New-Item -ItemType Directory -Force -Path $closeLive, $closeCandidate | Out-Null
        Set-Content -Path (Join-Path $closeLive 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
        Set-Content -Path (Join-Path $closeCandidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
        $closeTxn = New-AutoUpgradeTransaction -DataDir $closeData -Profile 'demo' -LivePath $closeLive -CandidatePath $closeCandidate -Now '2026-10-26T06:00:00+08:00' -TxnId 'close-1'
        $closeTxn.phase = 'failed'
        Write-TextAtomic -Path $closeTxn.recordPath -Text ((ConvertTo-CanonicalJson -Value $closeTxn) + "`n")
        $null = Set-AutoUpgradeActiveTransaction -DshHome $closeHome -TxnId $closeTxn.txnId
        Remove-Item -LiteralPath $closeCandidate -Recurse -Force
        Set-Content -Path (Join-Path $closeLive 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"externally-replaced"}}' -Encoding utf8
        $closeRun = Invoke-Script @($restoreScript, '-DshHome', $closeHome, '-DshCommand', $stub, '-TxnId', $closeTxn.txnId, '-CloseFailed')
        Assert-Equal 0 $closeRun.code ('failed-close-cli: explicit close succeeds :: ' + $closeRun.text)
        $closeJson = $closeRun.json | ConvertFrom-Json
        Assert-Equal 'aborted' $closeJson.phase 'failed-close-cli: terminal phase is aborted'
        $closePersisted = Get-Content -LiteralPath $closeTxn.recordPath -Raw | ConvertFrom-Json
        Assert-Equal 'aborted' $closePersisted.phase 'failed-close-cli: phase is persisted'
        Assert-Equal $null (Get-AutoUpgradeState -DshHome $closeHome).activeTransaction 'failed-close-cli: active owner is cleared'
        Assert-File (Join-Path $closeLive 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"externally-replaced"}}' 'failed-close-cli: external live is untouched'
    } finally {
        $env:FAKE_BOOT_WRITE_SETTINGS = $savedPostcheckSettings
        $env:FAKE_BOOT_NO_MARKER = $savedPostcheckMarker
    }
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
