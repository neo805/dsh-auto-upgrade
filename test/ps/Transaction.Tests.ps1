# Transaction tests for dsh-auto-upgrade (dependency-free harness).
# Run: pwsh -File test/ps/Transaction.Tests.ps1

$ErrorActionPreference = 'Stop'
$script:Failures = [System.Collections.Generic.List[string]]::new()
$script:Assertions = 0

function Assert-Equal { param($Expected, $Actual, [string]$Name)
    $script:Assertions++
    $e = if ($null -eq $Expected) { '<null>' } else { [string]$Expected }
    $a = if ($null -eq $Actual) { '<null>' } else { [string]$Actual }
    if ($e -cne $a) { $script:Failures.Add("$Name`n  expected: $e`n  actual  : $a") } }
function Assert-True { param([bool]$Condition, [string]$Name)
    $script:Assertions++
    if (-not $Condition) { $script:Failures.Add($Name) } }
function Assert-File { param([string]$Path, [string]$Content, [string]$Name)
    $script:Assertions++
    if (-not (Test-Path -LiteralPath $Path)) { $script:Failures.Add("$Name (missing $Path)"); return }
    $actual = (Get-Content -LiteralPath $Path -Raw)
    if ($null -ne $actual) { $actual = $actual.TrimEnd("`r", "`n") }
    if ($null -ne $Content -and $actual -cne $Content) { $script:Failures.Add("$Name (content mismatch: got '$actual')") } }

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Transaction.psm1'
if (-not (Test-Path $modulePath)) { Write-Host "FAIL: module not found at $modulePath" -ForegroundColor Red; exit 1 }
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module $modulePath -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-txn-' + [guid]::NewGuid().ToString('n'))
$data = Join-Path $tmp 'auto-upgrade'
$live = Join-Path $tmp 'home\profiles\demo'
$candidate = Join-Path $data 'shadow\demo-1\profiles\demo'
$journal = Join-Path $data 'journal.jsonl'
New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
Set-Content -Path (Join-Path $live 'package.json') -Value '{"v":"old"}' -Encoding utf8
Set-Content -Path (Join-Path $candidate 'package.json') -Value '{"v":"new"}' -Encoding utf8

try {
    # ------------------------------------------------------------ volume guard
    Assert-True (Test-SameVolume -PathA $live -PathB $candidate) 'volume: same temp volume'
    Assert-True (-not (Test-SameVolume -PathA $live -PathB 'Z:\nowhere\x')) 'volume: different root rejected'

    # ------------------------------------------------------------ create
    $txn = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo' -LivePath $live -CandidatePath $candidate -Now '2026-10-18T23:00:00+08:00'
    Assert-True ($txn.txnId -match '^demo-\d{14}-[0-9a-f]{6}$') "txn: id shape ($($txn.txnId))"
    Assert-Equal 'created' $txn.phase 'txn: starts created'
    Assert-True (Test-Path (Join-Path $data "tx\$($txn.txnId).json")) 'txn: record persisted'

    # ------------------------------------------------------------ promote refuses before verified
    $threw = $false
    try { Invoke-Promote -Record $txn -JournalPath $journal } catch { $threw = $true }
    Assert-True $threw 'promote: refuses from created'
    Assert-File (Join-Path $live 'package.json') '{"v":"old"}' 'promote: live untouched after refusal'

    # ------------------------------------------------------------ stage -> verify -> promote
    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journal
    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'verified' -JournalPath $journal
    Invoke-Promote -Record $txn -JournalPath $journal
    Assert-Equal 'promoted' $txn.phase 'promote: phase'
    Assert-File (Join-Path $live 'package.json') '{"v":"new"}' 'promote: live replaced'
    Assert-File (Join-Path $txn.quarantinePath 'package.json') '{"v":"old"}' 'promote: original quarantined'
    Assert-True (-not (Test-Path $candidate)) 'promote: candidate consumed'

    # ------------------------------------------------------------ rollback
    Invoke-RollbackTransaction -Record $txn -JournalPath $journal
    Assert-Equal 'rolled-back' $txn.phase 'rollback: phase'
    Assert-File (Join-Path $live 'package.json') '{"v":"old"}' 'rollback: live restored'
    Assert-True (-not (Test-Path (Join-Path $live '.discarded'))) 'rollback: no stray discard in live'

    # ------------------------------------------------------------ failure compensation
    $live2 = Join-Path $tmp 'home2\profiles\demo2'
    New-Item -ItemType Directory -Force -Path $live2 | Out-Null
    Set-Content -Path (Join-Path $live2 'package.json') -Value '{"v":"orig"}' -Encoding utf8
    $missingCandidate = Join-Path $data 'shadow\missing'
    $txn2 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2' -LivePath $live2 -CandidatePath $missingCandidate -Now '2026-10-18T23:05:00+08:00'
    $txn2 = Set-AutoUpgradePhase -Record $txn2 -Phase 'verified' -JournalPath $journal
    $failed = $false
    try { Invoke-Promote -Record $txn2 -JournalPath $journal } catch { $failed = $true }
    Assert-True $failed 'compensation: promote throws'
    Assert-Equal 'rolled-back' $txn2.phase 'compensation: phase rolled-back'
    Assert-File (Join-Path $live2 'package.json') '{"v":"orig"}' 'compensation: live restored'

    # ------------------------------------------------------------ abort before promote
    $live3 = Join-Path $tmp 'home3\profiles\demo3'
    $cand3 = Join-Path $data 'shadow\demo3-1\profiles\demo3'
    New-Item -ItemType Directory -Force -Path $live3, $cand3 | Out-Null
    Set-Content -Path (Join-Path $live3 'package.json') -Value '{"v":"a"}' -Encoding utf8
    $txn3 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo3' -LivePath $live3 -CandidatePath $cand3 -Now '2026-10-18T23:10:00+08:00'
    Invoke-RollbackTransaction -Record $txn3 -JournalPath $journal
    Assert-Equal 'aborted' $txn3.phase 'abort: phase'
    Assert-True (-not (Test-Path $cand3)) 'abort: candidate moved aside'
    Assert-File (Join-Path $live3 'package.json') '{"v":"a"}' 'abort: live untouched'

    # ------------------------------------------------------------ commit
    $live4 = Join-Path $tmp 'home4\profiles\demo4'
    $cand4 = Join-Path $data 'shadow\demo4-1\profiles\demo4'
    New-Item -ItemType Directory -Force -Path $live4, $cand4 | Out-Null
    Set-Content -Path (Join-Path $live4 'package.json') -Value '{"v":"old4"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand4 'package.json') -Value '{"v":"new4"}' -Encoding utf8
    $txn4 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo4' -LivePath $live4 -CandidatePath $cand4 -Now '2026-10-18T23:15:00+08:00'
    $txn4 = Set-AutoUpgradePhase -Record $txn4 -Phase 'verified' -JournalPath $journal
    Invoke-Promote -Record $txn4 -JournalPath $journal
    Complete-Transaction -Record $txn4 -JournalPath $journal
    Assert-Equal 'committed' $txn4.phase 'commit: phase'
    Assert-True (Test-Path $txn4.quarantinePath) 'commit: quarantine kept as evidence'

    # ------------------------------------------------------------ journal
    $read = Read-Journal -Path $journal
    Assert-True ($read.entries.Count -ge 10) "journal: entries recorded ($($read.entries.Count))"
    Assert-Equal 0 $read.corrupted 'journal: no corruption'
    $ops = $read.entries | ForEach-Object { $_.op }
    Assert-True ($ops -contains 'promote.quarantine') 'journal: quarantine step'
    Assert-True ($ops -contains 'promote.activate') 'journal: activate step'
    Assert-True ($ops -contains 'rollback.restore') 'journal: rollback step'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL transaction: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS transaction: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
