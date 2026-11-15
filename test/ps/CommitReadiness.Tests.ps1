# R14: first-COMMIT readiness must share executor shape/ownership proof and scene identity.
# Run: pwsh -File test/ps/CommitReadiness.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1') -Force
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-commit-readiness-' + [guid]::NewGuid().ToString('n'))
$hostDescriptor = [pscustomobject]@{
    executable = 'C:\fixture\dsh.cmd'; version = '0.2.1-rc.2'; source = 'fixture'
    packageJson = 'C:\fixture\dsh\package.json'; packageRoot = 'C:\fixture\dsh'
    nodeModulesRoot = 'C:\fixture'; node = 'C:\fixture\node.exe'; pnpm = 'C:\fixture\pnpm.mjs'
}

function Save-CommitFixtureRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function New-VerifiedCommitFixture {
    param([Parameter(Mandatory = $true)][string]$Name, [switch]$RuntimeOnlyCandidate)
    $homeDir = Join-Path $tmp $Name
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data "shadow\$Name\home\profiles\demo"
    $journal = Join-Path $data 'journal.jsonl'
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'settings.yaml') -Value 'runtime: base' -Encoding utf8
    $candidateVersion = if ($RuntimeOnlyCandidate) { '1.0.0' } else { '1.1.0' }
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value ('{"name":"demo","version":"' + $candidateVersion + '"}') -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'settings.yaml') -Value 'runtime: candidate' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-31T00:00:00.000+00:00' -TxnId $Name
    $record = Set-AutoUpgradePhase -Record $record -Phase staged -JournalPath $journal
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
    return [pscustomobject]@{ Home = $homeDir; Data = $data; Live = $live; Candidate = $candidate; Journal = $journal; Record = $record }
}

function New-PromotedCommitFixture {
    param([Parameter(Mandatory = $true)][string]$Name, [switch]$RuntimeOnlyCandidate)
    $fixture = New-VerifiedCommitFixture -Name $Name -RuntimeOnlyCandidate:$RuntimeOnlyCandidate
    Invoke-Promote -Record $fixture.Record -JournalPath $fixture.Journal
    $gate = [pscustomobject]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
        note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
        durationMs = 1; error = $null; hostExecutable = $hostDescriptor.executable
        hostProbe = [pscustomobject]@{
            schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
            endpoint = 'pluginInventory/list'; durationMs = 1; entryCount = 1; activeCount = 1
            entries = @([pscustomobject]@{ entryId = 'demo'; moduleName = 'demo'; enabled = $true; fiberPhase = 'active' })
            error = $null
        }
    }
    $reference = Write-AutoUpgradePostcheckAttestation -Record $fixture.Record -DshHome $fixture.Home `
        -Gate $gate -HostDescriptor $hostDescriptor -AttemptId "pc-$Name" `
        -RequireToolProbe -ToolProbe (Get-TestReportToolProbe -Record $fixture.Record)
    $fixture.Record = Add-AutoUpgradeAttestationReference -Record $fixture.Record -Reference $reference -JournalPath $fixture.Journal
    return $fixture
}

function Get-CommitReady {
    param($Fixture, [string]$Action = 'COMMIT', [bool]$Preview = $false, [bool]$Apply = $true)
    return Get-AutoUpgradeReadiness -Action $Action -DshHome $Fixture.Home -Record $Fixture.Record `
        -HostDescriptor $hostDescriptor -Preview $Preview -ApplyAuthorized $Apply
}

try {
    $valid = New-PromotedCommitFixture -Name 'valid'
    $validResult = Get-CommitReady -Fixture $valid
    Assert-Equal 'ready' ([string]$validResult.decision) 'commit-readiness/control: valid activated evidence is ready'
    Assert-Equal 'OK' ([string]$validResult.reasonCode) 'commit-readiness/control: valid activated evidence has OK'
    $preview = Get-CommitReady -Fixture $valid -Preview $true -Apply $false
    Assert-Equal 'ready' ([string]$preview.decision) 'commit-readiness/preview: DryRun does not require apply authorization'
    Assert-Equal 'OK' ([string]$preview.reasonCode) 'commit-readiness/preview: authorized preview keeps OK'
    $executeWithoutApply = Get-CommitReady -Fixture $valid -Apply $false
    Assert-Equal 'deny' ([string]$executeWithoutApply.decision) 'commit-readiness/execute: real Commit still requires apply'
    Assert-Equal 'APPLY_AUTHORIZATION_MISSING' ([string]$executeWithoutApply.reasonCode) 'commit-readiness/execute: missing apply is explicit'

    foreach ($drift in @('missing-quarantine', 'candidate-recreated', 'quarantine-drift')) {
        $fixture = New-PromotedCommitFixture -Name $drift
        if ($drift -eq 'missing-quarantine') {
            Remove-Item -LiteralPath $fixture.Record.quarantinePath -Recurse -Force
        } elseif ($drift -eq 'candidate-recreated') {
            New-Item -ItemType Directory -Force -Path $fixture.Record.candidatePath | Out-Null
            Set-Content -LiteralPath (Join-Path $fixture.Record.candidatePath 'package.json') -Value '{"name":"demo","version":"foreign"}' -Encoding utf8
        } else {
            Set-Content -LiteralPath (Join-Path $fixture.Record.quarantinePath 'package.json') -Value '{"name":"demo","version":"foreign"}' -Encoding utf8
        }
        $before = [System.IO.File]::ReadAllText($fixture.Record.recordPath)
        $ready = Get-CommitReady -Fixture $fixture
        Assert-Equal 'deny' ([string]$ready.decision) "commit-readiness/$drift`: readiness rejects what executor rejects"
        Assert-Equal 'IDENTITY_MISMATCH' ([string]$ready.reasonCode) "commit-readiness/$drift`: physical identity failure is structured"
        $executorError = $null
        try { $null = Complete-Transaction -Record $fixture.Record -JournalPath $fixture.Journal -HostDescriptor $hostDescriptor } catch { $executorError = $_.Exception.Message }
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$executorError)) "commit-readiness/$drift`: executor refuses the same site"
        Assert-Equal $before ([System.IO.File]::ReadAllText($fixture.Record.recordPath)) "commit-readiness/$drift`: refusal leaves the transaction unchanged"
    }

    # ownership-v1 deliberately excludes runtime files. A legal runtime-only candidate has a
    # distinct manifest but the same ownership as base, so phase/scene must disambiguate it.
    $rolled = New-VerifiedCommitFixture -Name 'same-ownership-base' -RuntimeOnlyCandidate
    Assert-Equal $rolled.Record.baseOwnershipFingerprint $rolled.Record.candidateOwnershipFingerprint 'commit-readiness/same-ownership: fixture ownership is identical'
    Assert-True ([string]$rolled.Record.baseManifestFingerprint -cne [string]$rolled.Record.candidateManifestFingerprint) 'commit-readiness/same-ownership: fixture manifest remains distinct'
    Remove-Item -LiteralPath $rolled.Record.candidatePath -Recurse -Force
    $rolled.Record.phase = 'rolled-back'
    Save-CommitFixtureRecord -Record $rolled.Record
    $baseReady = Get-CommitReady -Fixture $rolled -Action 'POSTCHECK_LIVE_BASE' -Preview $true -Apply $false
    Assert-Equal 'base' ([string]$baseReady.facts.liveIdentity) 'commit-readiness/same-ownership: rolled-back live is classified as base'
    Assert-Equal 'ready' ([string]$baseReady.decision) 'commit-readiness/same-ownership: valid live-base health repair can re-enter'

    $promotedSame = New-PromotedCommitFixture -Name 'same-ownership-candidate' -RuntimeOnlyCandidate
    $candidateReady = Get-CommitReady -Fixture $promotedSame -Action 'POSTCHECK_LIVE_CANDIDATE' -Preview $true -Apply $false
    Assert-Equal 'candidate' ([string]$candidateReady.facts.liveIdentity) 'commit-readiness/same-ownership: promoted live remains candidate'
    Assert-Equal 'ready' ([string]$candidateReady.decision) 'commit-readiness/same-ownership: candidate Postcheck remains valid'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL commit-readiness: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS commit-readiness: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
