# R14: promotion compensation must depend only on proven quarantine, not the failed candidate.
# Run: pwsh -File test/ps/PromoteCompensation.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
$txnModule = Get-Module AutoUpgrade.Transaction
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-promote-compensation-' + [guid]::NewGuid().ToString('n'))

try {
    $homeDir = Join-Path $tmp 'home'
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data 'shadow\compensate\home\profiles\demo'
    $journal = Join-Path $data 'journal.jsonl'
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-31T00:00:00.000+00:00' -TxnId 'compensate'
    $record = Set-AutoUpgradePhase -Record $record -Phase staged -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $reportPath = Join-Path $data 'reports\compensate.json'
    $report = [ordered]@{
        schemaVersion = 3; txnId = 'compensate'; profile = 'demo'
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        toolProbe = New-TestToolProbeMatrix -Record $record -LivePath $live
    }
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath)

    # Arm the candidate-only read fault exactly when the second rename fails. Every earlier
    # planning/identity guard still reads the real candidate; compensation then has no need
    # for that failed artifact and must restore the proven base from quarantine.
    & $txnModule {
        param($CandidatePath)
        $script:OriginalMoveForCompensation = (Get-Command Move-Directory).ScriptBlock
        $script:OriginalIdentityForCompensation = (Get-Command Get-ProfileIdentitySnapshot).ScriptBlock
        $script:CompensationCandidate = $CandidatePath
        $script:CompensationMoveCount = 0
        $script:CompensationFaultArmed = $false
        function script:Move-Directory {
            param([string]$From, [string]$To)
            $script:CompensationMoveCount++
            if ($script:CompensationMoveCount -eq 2) {
                $script:CompensationFaultArmed = $true
                throw 'injected second rename failure'
            }
            & $script:OriginalMoveForCompensation -From $From -To $To
        }
        function script:Get-ProfileIdentitySnapshot {
            param([string]$ProfilePath)
            if ($script:CompensationFaultArmed -and
                [string]::Equals([IO.Path]::GetFullPath($ProfilePath), [IO.Path]::GetFullPath($script:CompensationCandidate), [StringComparison]::OrdinalIgnoreCase)) {
                throw 'injected candidate-only identity read failure'
            }
            & $script:OriginalIdentityForCompensation -ProfilePath $ProfilePath
        }
    } $candidate

    $promoteError = $null
    try { Invoke-Promote -Record $record -JournalPath $journal } catch { $promoteError = $_.Exception.Message }
    Assert-Match ([string]$promoteError) 'second rename failure' 'promote-compensation: the second rename failure is exercised'
    Assert-Equal $true (& $txnModule { $script:CompensationFaultArmed }) 'promote-compensation: candidate-only fault was armed'
    Assert-Equal 'rolled-back' ([string]$record.phase) 'promote-compensation: proven quarantine restores the base despite candidate read failure'
    Assert-Equal $true (Test-Path -LiteralPath $record.livePath -PathType Container) 'promote-compensation: live is restored, not left missing'
    Assert-Equal $false (Test-Path -LiteralPath $record.quarantinePath -PathType Container) 'promote-compensation: quarantine is consumed by restoration'
    Assert-Equal $true (Test-Path -LiteralPath $record.candidatePath -PathType Container) 'promote-compensation: failed candidate remains isolated evidence'
    Assert-File (Join-Path $record.livePath 'package.json') '{"name":"demo","version":"1.0.0"}' 'promote-compensation: restored live is the verified base bytes'
} finally {
    if ($txnModule) {
        & $txnModule {
            if ($script:OriginalMoveForCompensation) { Set-Item function:Move-Directory -Value $script:OriginalMoveForCompensation }
            if ($script:OriginalIdentityForCompensation) { Set-Item function:Get-ProfileIdentitySnapshot -Value $script:OriginalIdentityForCompensation }
            Remove-Variable OriginalMoveForCompensation, OriginalIdentityForCompensation, CompensationCandidate, CompensationMoveCount, CompensationFaultArmed -Scope Script -ErrorAction SilentlyContinue
        }
    }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL promote-compensation: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS promote-compensation: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
