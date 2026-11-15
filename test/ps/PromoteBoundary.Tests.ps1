# R13 per-rename identity guards: drift after the initial PromotePlan must not be activated
# or mislabeled as a healthy rollback.
# Run: pwsh -File test/ps/PromoteBoundary.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
$txnModule = Get-Module AutoUpgrade.Transaction
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-promote-boundary-' + [guid]::NewGuid().ToString('n'))

function New-PromoteBoundaryScenario {
    param([Parameter(Mandatory = $true)][string]$Name)
    $homeDir = Join-Path $tmp $Name
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data "shadow\$Name\home\profiles\demo"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'index.js') -Value 'candidate-original' -Encoding utf8
    $journal = Join-Path $data 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-30T00:00:00.000+00:00' -TxnId $Name
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $report = [ordered]@{
        schemaVersion = 3; txnId = $Name; profile = 'demo'
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        toolProbe = New-TestToolProbeMatrix -Record $record -LivePath $live
    }
    $reportPath = Join-Path $data "reports\$Name-verification.json"
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath)
    return [pscustomobject]@{
        Name = $Name; Home = $homeDir; Data = $data; Live = $live; Candidate = $candidate
        Journal = $journal; Record = $record
    }
}

function Invoke-PromoteWithDrift {
    param(
        [Parameter(Mandatory = $true)]$Scenario,
        [Parameter(Mandatory = $true)][ValidateSet('live-after-intent', 'candidate-after-first', 'quarantine-after-first')][string]$Mode
    )
    & $txnModule {
        param($ScenarioValue, $DriftMode)
        $script:BoundaryOriginalMove = (Get-Item Function:Move-Directory).ScriptBlock
        $script:BoundaryOriginalJournal = (Get-Item Function:Add-JournalEntry).ScriptBlock
        $script:BoundaryMoveCount = 0
        $script:BoundaryScenario = $ScenarioValue
        $script:BoundaryMode = $DriftMode
        function script:Move-Directory {
            param([string]$From, [string]$To)
            & $script:BoundaryOriginalMove -From $From -To $To
            $script:BoundaryMoveCount++
            if ($script:BoundaryMoveCount -eq 1 -and $script:BoundaryMode -eq 'candidate-after-first') {
                Set-Content -LiteralPath (Join-Path $script:BoundaryScenario.Candidate 'index.js') -Value 'candidate-drifted-content' -Encoding utf8
            }
            if ($script:BoundaryMoveCount -eq 1 -and $script:BoundaryMode -eq 'quarantine-after-first') {
                Set-Content -LiteralPath (Join-Path $script:BoundaryScenario.Record.quarantinePath 'package.json') -Value '{"name":"demo","version":"9.9.9-quarantine"}' -Encoding utf8
            }
        }
        function script:Add-JournalEntry {
            param($Path, $Phase, $Target, $Op, [bool]$Ok = $true, $Detail = $null)
            & $script:BoundaryOriginalJournal -Path $Path -Phase $Phase -Target $Target -Op $Op -Ok $Ok -Detail $Detail
            if ($script:BoundaryMode -eq 'live-after-intent' -and $Op -eq 'promote.intent') {
                Set-Content -LiteralPath (Join-Path $script:BoundaryScenario.Live 'package.json') -Value '{"name":"demo","version":"9.9.9-live"}' -Encoding utf8
            }
        }
    } $Scenario $Mode
    $errorText = $null
    try {
        try { Invoke-Promote -Record $Scenario.Record -JournalPath $Scenario.Journal } catch { $errorText = $_.Exception.Message }
    } finally {
        & $txnModule {
            Set-Item -Path Function:script:Move-Directory -Value $script:BoundaryOriginalMove
            Set-Item -Path Function:script:Add-JournalEntry -Value $script:BoundaryOriginalJournal
            Remove-Variable BoundaryOriginalMove, BoundaryOriginalJournal, BoundaryMoveCount, BoundaryScenario, BoundaryMode -Scope Script -ErrorAction SilentlyContinue
        }
    }
    return $errorText
}

try {
    # Drift after durable intent but before the first rename: foreign live must stay in place,
    # not be moved aside as if it were the verified base.
    $live = New-PromoteBoundaryScenario -Name 'live-drift'
    $liveError = Invoke-PromoteWithDrift -Scenario $live -Mode 'live-after-intent'
    Assert-True ($null -ne $liveError) 'promote/live-drift: pre-rename guard rejects the drift'
    Assert-Match ([string]$liveError) 'live|base|manifest|ownership|fingerprint|drift' 'promote/live-drift: error identifies live/base identity'
    Assert-Equal 'failed' ([string](Read-TransactionRecord -Path $live.Record.recordPath).phase) 'promote/live-drift: durable phase is failed, not rolled-back or promoted'
    Assert-File (Join-Path $live.Live 'package.json') '{"name":"demo","version":"9.9.9-live"}' 'promote/live-drift: foreign live bytes are preserved'
    Assert-True (Test-Path -LiteralPath $live.Candidate -PathType Container) 'promote/live-drift: candidate remains isolated'
    Assert-True (-not (Test-Path -LiteralPath $live.Record.quarantinePath)) 'promote/live-drift: no foreign quarantine is created'

    # Only manifest/ownership would miss this case: index.js changes the frozen whole-tree
    # candidate-content fingerprint after live has already moved into quarantine.
    $candidate = New-PromoteBoundaryScenario -Name 'candidate-drift'
    $candidateError = Invoke-PromoteWithDrift -Scenario $candidate -Mode 'candidate-after-first'
    Assert-True ($null -ne $candidateError) 'promote/candidate-drift: second pre-rename guard rejects changed content'
    Assert-Match ([string]$candidateError) 'candidate|content|fingerprint' 'promote/candidate-drift: error identifies candidate content identity'
    Assert-Equal 'rolled-back' ([string](Read-TransactionRecord -Path $candidate.Record.recordPath).phase) 'promote/candidate-drift: durable phase records the verified restore'
    Assert-File (Join-Path $candidate.Live 'package.json') '{"name":"demo","version":"1.0.0"}' 'promote/candidate-drift: live is the original base'
    Assert-File (Join-Path $candidate.Candidate 'index.js') 'candidate-drifted-content' 'promote/candidate-drift: changed candidate is not activated'
    Assert-True (-not (Test-Path -LiteralPath $candidate.Record.quarantinePath)) 'promote/candidate-drift: safe compensation consumes quarantine'

    # If quarantine itself changes, shape-only compensation would restore foreign bytes and
    # falsely call that rolled-back. Keep the ambiguous site for recovery instead.
    $quarantine = New-PromoteBoundaryScenario -Name 'quarantine-drift'
    $quarantineError = Invoke-PromoteWithDrift -Scenario $quarantine -Mode 'quarantine-after-first'
    Assert-True ($null -ne $quarantineError) 'promote/quarantine-drift: changed original is detected before activation'
    Assert-Match ([string]$quarantineError) 'quarantine|base|original|fingerprint' 'promote/quarantine-drift: error identifies quarantine/base identity'
    Assert-Equal 'failed' ([string](Read-TransactionRecord -Path $quarantine.Record.recordPath).phase) 'promote/quarantine-drift: durable phase is not a healthy rollback'
    Assert-True (-not (Test-Path -LiteralPath $quarantine.Live)) 'promote/quarantine-drift: unsafe compensation does not invent live'
    Assert-File (Join-Path $quarantine.Record.quarantinePath 'package.json') '{"name":"demo","version":"9.9.9-quarantine"}' 'promote/quarantine-drift: foreign quarantine remains as evidence'
    Assert-File (Join-Path $quarantine.Candidate 'package.json') '{"name":"demo","version":"1.1.0"}' 'promote/quarantine-drift: candidate remains unactivated'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL promote-boundary: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS promote-boundary: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
