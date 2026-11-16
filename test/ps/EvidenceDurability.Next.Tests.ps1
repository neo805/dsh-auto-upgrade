# NEXT: durable ATTENTION and immutable attestation pairs.
# Run: pwsh -File test/ps/EvidenceDurability.Next.Tests.ps1
# These tests are deliberately red until Scan preserves closed-unverified and the
# attestation writer gives same-millisecond writes distinct immutable identities.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force

$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-evidence-durability-next-' + [guid]::NewGuid().ToString('n'))

function New-DurabilityFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('failed', 'staged')][string]$Phase = 'failed',
        [switch]$ForeignLive
    )
    $homeDir = Join-Path $tmp $Name
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data "shadow\$Name\home\profiles\demo"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-16T00:00:00.000+00:00' -TxnId $Name
    $record.phase = $Phase
    Write-TextAtomic -Path $record.recordPath -Text ((ConvertTo-CanonicalJson -Value $record) + "`n")
    $null = Set-AutoUpgradeActiveTransaction -DshHome $homeDir -TxnId $Name
    if ($Phase -eq 'failed') { Remove-Item -LiteralPath $candidate -Recurse -Force }
    if ($ForeignLive) {
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0-external"}}' -Encoding utf8
    }
    return [pscustomobject]@{ Home = $homeDir; Data = $data; Live = $live; Candidate = $candidate; Record = $record }
}

function New-DurabilityGate {
    return [ordered]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null
        url = 'http://127.0.0.1:1'; status = 200; marker = $true; durationMs = 1; error = $null
        hostExecutable = 'C:\fixture\dsh.cmd'
    }
}

try {
    # A successful read-only Scan must not erase the durable outcome of CloseFailed.
    $closed = New-DurabilityFixture -Name 'closed-scan' -Phase failed -ForeignLive
    $closeRun = Invoke-Script @($restoreScript, '-DshHome', $closed.Home, '-DshCommand', $stub, '-TxnId', 'closed-scan', '-CloseFailed')
    $closeJson = $closeRun.json | ConvertFrom-Json
    Assert-Equal 0 $closeRun.code ('durability/close: CloseFailed fixture succeeds :: ' + $closeRun.text)
    Assert-Equal 'closed-unverified' ([string]$closeJson.status) 'durability/close: fixture reaches closed-unverified'
    Assert-Equal 'ATTENTION' ([string](Get-AutoUpgradeState -DshHome $closed.Home).phase) 'durability/close: fixture starts in ATTENTION'

    $scanRun = Invoke-Script @($scanScript, '-DshHome', $closed.Home, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $scanRun.code ('durability/scan: clean scan itself succeeds :: ' + $scanRun.text)
    $scanJson = $scanRun.json | ConvertFrom-Json
    Assert-Equal $true ([bool]$scanJson.ok) 'durability/scan: scan reports a clean result'
    $afterScan = Get-AutoUpgradeState -DshHome $closed.Home
    Assert-Equal 'ATTENTION' ([string]$afterScan.phase) 'durability/scan: clean Scan cannot return closed-unverified state to IDLE'
    Assert-Equal 'close-failed-unverified' ([string]$afterScan.attention) 'durability/scan: clean Scan preserves the attention reason'
    $entryAfterScan = Get-Content -LiteralPath (Join-Path $closed.Home 'AUTO-UPGRADE-START-HERE.md') -Raw
    Assert-Match $entryAfterScan 'closed-unverified' 'durability/scan: entry retains the explicit closed-unverified warning'
    Assert-True ($entryAfterScan -notmatch 'IDLE（只读扫描完成）') 'durability/scan: entry is not replaced by a routine IDLE scan message'

    # Identical -Now values model a same-millisecond collision without sleeping or wall-clock dependence.
    $attested = New-DurabilityFixture -Name 'same-ms' -Phase staged
    $attested.Record.candidateOwnershipFingerprint = Get-ProfileOwnershipFingerprint -ProfilePath $attested.Live
    $sameNow = '2026-11-16T01:02:03.004+00:00'
    $gate = New-DurabilityGate
    $first = Write-AutoUpgradePostcheckAttestation -Record $attested.Record -DshHome $attested.Home `
        -Gate $gate -HostVersion '0.2.2-rc.2' -HostSource 'fixture' -AttemptId 'same-ms-attempt-a' -Now $sameNow
    $firstDocument = Get-Content -LiteralPath $first.path -Raw | ConvertFrom-Json
    $firstMainPath = [string]$first.path
    $firstRawPath = [string]$firstDocument.rawEvidencePath
    $firstMainHash = Get-FileHashHex -Path $firstMainPath
    $firstRawHash = Get-FileHashHex -Path $firstRawPath

    $second = Write-AutoUpgradePostcheckAttestation -Record $attested.Record -DshHome $attested.Home `
        -Gate $gate -HostVersion '0.2.2-rc.2' -HostSource 'fixture' -AttemptId 'same-ms-attempt-b' -Now $sameNow
    $secondDocument = Get-Content -LiteralPath $second.path -Raw | ConvertFrom-Json
    Assert-True ($firstMainPath -cne [string]$second.path) 'durability/same-ms: main attestation paths are unique'
    Assert-True ($firstRawPath -cne [string]$secondDocument.rawEvidencePath) 'durability/same-ms: raw evidence paths are unique'
    Assert-Equal $firstMainHash (Get-FileHashHex -Path $firstMainPath) 'durability/same-ms: first main bytes and hash remain immutable'
    Assert-Equal $firstRawHash (Get-FileHashHex -Path $firstRawPath) 'durability/same-ms: first raw bytes and hash remain immutable'
    Assert-Equal $firstMainHash ([string]$first.sha256) 'durability/same-ms: first reference still binds the first main file'
    Assert-Equal $firstRawHash ([string]$firstDocument.rawEvidenceHash) 'durability/same-ms: first main still binds the first raw file'

    foreach ($pair in @(
            @{ Name = 'first'; Reference = $first },
            @{ Name = 'second'; Reference = $second }
        )) {
        $attested.Record.attestations = @($pair.Reference)
        $validation = Test-AutoUpgradePostcheckEvidence -Record $attested.Record
        Assert-True ([bool]$validation.ok) "durability/same-ms: $($pair.Name) main/raw pair validates: $($validation.problems -join ';')"
    }
} catch {
    Assert-True $false "unhandled evidence-durability-next error: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL evidence-durability-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS evidence-durability-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
