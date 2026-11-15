# Finalization catch paths must trust persisted evidence, not caller-local flags.
# Run: pwsh -File test/ps/Finalization.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
. (Join-Path $PSScriptRoot 'ToolEvidenceFixture.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$sourceScripts = Join-Path $root 'scripts'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
Import-Module (Join-Path $sourceScripts 'lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $sourceScripts 'lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $sourceScripts 'lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $sourceScripts 'lib\AutoUpgrade.Transaction.psm1') -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-finalize-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

function Save-RecordFile {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

try {
    # Inject one deterministic failure in a copied executor tree: the authoritative record and
    # report are already saved, but the audit append throws. The CLI catch must preserve them.
    $injected = Join-Path $tmp 'injected'
    Copy-Item -LiteralPath $sourceScripts -Destination $injected -Recurse
    $injectedTransaction = Join-Path $injected 'lib\AutoUpgrade.Transaction.psm1'
    # The checkout normalizes .psm1 to CRLF; compare on LF-normalized text so the
    # injection stays independent of the host's line-ending policy.
    $transactionText = ([System.IO.File]::ReadAllText($injectedTransaction) -replace "`r`n", "`n")
    $needle = (@'
    Add-JournalEntry -Path $JournalPath -Phase $Record.phase -Target $Record.txnId -Op 'verify.evidence-final' -Ok $true -Detail @{
        reportHash = $ReportHash
    }
'@ -replace "`r`n", "`n")
    if (-not $transactionText.Contains($needle)) {
        throw 'finalization injection could not find the evidence-final journal append'
    }
    $transactionText = $transactionText.Replace($needle, "    throw 'injected evidence-final journal failure'")
    [System.IO.File]::WriteAllText($injectedTransaction, $transactionText)
    $injectedVerify = Join-Path $injected 'Invoke-AutoUpgradeVerify.ps1'
    $injectedRevert = Join-Path $injected 'Invoke-AutoUpgradeRevert.ps1'

    # ------------------------------------------------------------ Verify keeps a durable verified state
    $verifyHome = Join-Path $tmp 'verify-home'
    $verifyLive = Join-Path $verifyHome 'profiles\demo'
    $verifyCandidate = Join-Path $tmp 'verify-candidate'
    New-Item -ItemType Directory -Force -Path $verifyLive, (Join-Path $verifyCandidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $verifyLive 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $verifyLive 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $verifyCandidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $verifyCandidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8

    $verifyEvidence = New-TestToolAbEvidence -DshHome $verifyHome -LivePath $verifyLive -CandidatePath $verifyCandidate -Name 'finalize-verify'
    $verifyRun = Invoke-ToolEvidenceScript -Arguments @($injectedVerify, '-DshHome', $verifyHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $verifyCandidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000') -ToolEvidence $verifyEvidence -Name 'finalize-verify-run'
    $verifyJson = $verifyRun.json | ConvertFrom-Json
    Assert-True ($verifyRun.code -ne 0) 'verify-finalization: the injected journal failure is surfaced'
    Assert-Equal 'verified' ([string]$verifyJson.phase) 'verify-finalization: durable verified phase is preserved'
    Assert-Match ($verifyRun.text + $verifyJson.error) 'evidence-final|journal' 'verify-finalization: the journal failure is named'
    $verifyRecord = Read-TransactionRecord -Path (Join-Path $verifyHome "auto-upgrade\tx\$($verifyJson.txnId).json")
    Assert-Equal 'verified' ([string]$verifyRecord.phase) 'verify-finalization: record remains verified'
    Assert-True ([bool]$verifyRecord.evidenceComplete) 'verify-finalization: evidenceComplete remains true'
    Assert-True ([bool]$verifyRecord.readyToPromote) 'verify-finalization: readyToPromote remains true'
    Assert-Equal 'verified' ([string]$verifyRecord.verificationLevel) 'verify-finalization: verificationLevel remains verified'
    Assert-Equal (Get-FileHashHex -Path $verifyRecord.reportPath) ([string]$verifyRecord.reportHash) 'verify-finalization: final report hash still matches'
    Assert-True (Test-AutoUpgradeDurableFinalization -Record $verifyRecord) 'verify-finalization: durable helper agrees with disk'
    Assert-Match ([string]$verifyJson.next) 'Invoke-AutoUpgradeSwitch\.ps1.*-DryRun' 'verify-finalization: next command can continue the verified transaction'
    $verifyEntryText = Get-Content -LiteralPath (Join-Path $verifyHome 'AUTO-UPGRADE-START-HERE.md') -Raw
    Assert-True ($verifyEntryText -notmatch 'FINALIZING') 'verify-finalization: durable entry does not remain FINALIZING'
    Assert-Match $verifyEntryText ([regex]::Escape([string]$verifyJson.txnId)) 'verify-finalization: repaired entry keeps the transaction id'
    Assert-Match $verifyEntryText 'VERIFIED|最终化|收尾' 'verify-finalization: repaired entry describes the durable state'
    Assert-Match $verifyEntryText 'Invoke-AutoUpgradeSwitch\.ps1.*-DryRun' 'verify-finalization: repaired entry points to Switch DryRun'

    # A failure before durable evidence finalization must not leave a successful-looking report.
    $injectedFinalize = Join-Path $tmp 'injected-finalize'
    Copy-Item -LiteralPath $sourceScripts -Destination $injectedFinalize -Recurse
    $injectedFinalizeTransaction = Join-Path $injectedFinalize 'lib\AutoUpgrade.Transaction.psm1'
    $finalizeText = ([System.IO.File]::ReadAllText($injectedFinalizeTransaction) -replace "`r`n", "`n")
    $finalizeJournalBlock = (@'
    Add-JournalEntry -Path $JournalPath -Phase $VerificationLevel -Target $Record.txnId -Op 'verify.finalize' -Ok $true -Detail @{
        readyToPromote = [bool]$ReadyToPromote
        reportHash     = $ReportHash
    }
'@ -replace "`r`n", "`n")
    if (-not $finalizeText.Contains($finalizeJournalBlock)) {
        throw 'pre-finalization injection could not find the verify.finalize journal append'
    }
    $finalizeText = $finalizeText.Replace($finalizeJournalBlock, "    throw 'injected pre-durable verify.finalize journal failure'`n")
    [System.IO.File]::WriteAllText($injectedFinalizeTransaction, $finalizeText)
    $injectedFinalizeVerify = Join-Path $injectedFinalize 'Invoke-AutoUpgradeVerify.ps1'
    $preFinalHome = Join-Path $tmp 'pre-final-home'
    $preFinalLive = Join-Path $preFinalHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $preFinalLive | Out-Null
    Set-Content -LiteralPath (Join-Path $preFinalLive 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $preFinalLive 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $preFinalEvidence = New-TestToolAbEvidence -DshHome $preFinalHome -LivePath $preFinalLive -CandidatePath $verifyCandidate -Name 'pre-final-verify'
    $preFinalRun = Invoke-ToolEvidenceScript -Arguments @($injectedFinalizeVerify, '-DshHome', $preFinalHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $verifyCandidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000') -ToolEvidence $preFinalEvidence -Name 'pre-final-verify-run'
    $preFinalJson = $preFinalRun.json | ConvertFrom-Json
    Assert-Equal 1 $preFinalRun.code 'pre-finalization: unexpected journal failure exits 1'
    Assert-Equal 'failed' ([string]$preFinalJson.phase) 'pre-finalization: transaction converges to failed'
    Assert-True (-not [bool]$preFinalJson.ok) 'pre-finalization: CLI is not ok'
    $preFinalRecord = Read-TransactionRecord -Path (Join-Path $preFinalHome "auto-upgrade\tx\$($preFinalJson.txnId).json")
    Assert-Equal 'failed' ([string]$preFinalRecord.phase) 'pre-finalization: persisted record is failed'
    $preFinalReport = Get-JsonFile -Path ([string]$preFinalRecord.reportPath)
    Assert-Equal $false ([bool]$preFinalReport.ok) 'pre-finalization: failed report does not stay ok=true'
    Assert-Equal $true ([bool]$preFinalReport.gatePassed) 'pre-finalization: report preserves the actual gate result'
    Assert-Equal 'failed' ([string]$preFinalReport.verificationLevel) 'pre-finalization: report level is failed'
    Assert-True (-not [bool]$preFinalReport.readyToPromote) 'pre-finalization: failed report is not promotable'
    Assert-True (-not [bool]$preFinalReport.evidenceComplete) 'pre-finalization: failed report has incomplete evidence'

    # ------------------------------------------------------------ Revert keeps a finalized T2 and immutable T1
    $revertHome = Join-Path $tmp 'revert-home'
    $revertLive = Join-Path $revertHome 'profiles\demo'
    $revertCandidate = Join-Path $revertHome 'auto-upgrade\shadow\T1\home\profiles\demo'
    New-Item -ItemType Directory -Force -Path $revertLive, $revertCandidate | Out-Null
    Set-Content -LiteralPath (Join-Path $revertLive 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $revertLive 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $revertCandidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $revertCandidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8

    $revertData = Join-Path $revertHome 'auto-upgrade'
    $t1 = New-AutoUpgradeTransaction -DataDir $revertData -Profile 'demo' -LivePath $revertLive -CandidatePath $revertCandidate -Now '2026-10-27T10:00:00+08:00' -TxnId 'T1'
    $t1 = Set-AutoUpgradePhase -Record $t1 -Phase 'staged' -JournalPath (Join-Path $revertData 'journal.jsonl')
    $t1 = Set-AutoUpgradeCandidateFingerprint -Record $t1
    $t1Report = [ordered]@{
        schemaVersion = 3; generatedAt = '2026-10-27T10:00:01+08:00'; mode = 'verify'
        txnId = 'T1'; profile = 'demo'; gatePassed = $true; finalized = $true
        evidenceComplete = $true; readyToPromote = $true; verificationLevel = 'verified'
        toolProbe = New-TestToolProbeMatrix -Record $t1 -LivePath $revertLive
    }
    $t1ReportPath = Join-Path $revertData 'reports\T1-verify.json'
    Write-TextAtomic -Path $t1ReportPath -Text ((ConvertTo-CanonicalJson -Value $t1Report) + "`n")
    $t1 = Complete-AutoUpgradeVerification -Record $t1 -JournalPath (Join-Path $revertData 'journal.jsonl') -ReadyToPromote $true `
        -ReportPath $t1ReportPath -ReportHash (Get-FileHashHex -Path $t1ReportPath) -VerificationLevel 'verified'
    Invoke-Promote -Record $t1 -JournalPath (Join-Path $revertData 'journal.jsonl')
    $t1.phase = 'committed'
    Save-RecordFile -Record $t1
    $t1Bytes = Get-Content -LiteralPath $t1.recordPath -Raw

    $revertRun = Invoke-Script @($injectedRevert, '-DshHome', $revertHome, '-TxnId', 'T1', '-Confirm')
    $revertJson = $revertRun.json | ConvertFrom-Json
    Assert-Equal 1 $revertRun.code 'revert-finalization: the injected journal failure exits 1'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$revertJson.txnId)) 'revert-finalization: the finalized T2 id is returned'
    Assert-Match ([string]$revertJson.next) 'Invoke-AutoUpgradeSwitch\.ps1.*-DryRun' 'revert-finalization: next command can continue T2'
    $t2 = Read-TransactionRecord -Path (Join-Path $revertData "tx\$($revertJson.txnId).json")
    Assert-Equal 'verified' ([string]$t2.phase) 'revert-finalization: T2 stays verified instead of being aborted'
    Assert-True ([bool]$t2.evidenceComplete) 'revert-finalization: T2 evidence remains complete'
    Assert-True ([bool]$t2.readyToPromote) 'revert-finalization: T2 remains promotable'
    Assert-Equal (Get-FileHashHex -Path $t2.reportPath) ([string]$t2.reportHash) 'revert-finalization: T2 final report hash matches'
    Assert-Equal $t1Bytes (Get-Content -LiteralPath $t1.recordPath -Raw) 'revert-finalization: T1 bytes remain unchanged'
    Assert-Equal ([string]$revertJson.txnId) ([string](Get-AutoUpgradeState -DshHome $revertHome).activeTransaction) 'revert-finalization: active owner points at the preserved T2'
    Assert-Match (Get-Content -LiteralPath (Join-Path $revertHome 'profiles\demo\package.json') -Raw) '1\.1\.0' 'revert-finalization: live remains on the current version'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL finalization: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS finalization: $($script:Assertions) assertions" -ForegroundColor Green
exit 0