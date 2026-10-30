# R13 terminal health-repair ownership and durable changed-accounting tests.
# Run: pwsh -File test/ps/TerminalRepairBoundary.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1') -Force
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-terminal-repair-' + [guid]::NewGuid().ToString('n'))
$hostDescriptor = [pscustomobject]@{
    executable = $stub; version = '0.2.1-rc.2'; source = 'fixture'
    packageJson = 'C:\fixture\dsh\package.json'; packageRoot = 'C:\fixture\dsh'
    nodeModulesRoot = 'C:\fixture'; node = 'C:\fixture\node.exe'; pnpm = 'C:\fixture\pnpm.mjs'
}

function Save-TerminalRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function New-TerminalOwnerScenario {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [switch]$WithoutNewer
    )
    $homeDir = Join-Path $tmp $Name
    $data = Join-Path $homeDir 'auto-upgrade'
    $journal = Join-Path $data 'journal.jsonl'
    $records = @{}
    foreach ($spec in @(
            @{ Id = 'T-OLD'; Profile = 'old'; Phase = 'rolled-back'; Now = '2026-10-30T00:00:00.000+00:00' }
            @{ Id = 'T-NEW'; Profile = 'new'; Phase = 'committed'; Now = '2026-10-30T01:00:00.000+00:00' }
        )) {
        if ($WithoutNewer -and $spec.Id -eq 'T-NEW') { continue }
        $live = Join-Path $homeDir "profiles\$($spec.Profile)"
        $candidate = Join-Path $data "shadow\$($spec.Id)\home\profiles\$($spec.Profile)"
        New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value "{`"name`":`"$($spec.Profile)`",`"version`":`"1.0.0`"}" -Encoding utf8
        Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value "{`"name`":`"$($spec.Profile)`",`"version`":`"1.1.0`"}" -Encoding utf8
        $record = New-AutoUpgradeTransaction -DataDir $data -Profile $spec.Profile -LivePath $live -CandidatePath $candidate `
            -Now $spec.Now -TxnId $spec.Id
        Remove-Item -LiteralPath $candidate -Recurse -Force
        $record.phase = $spec.Phase
        Save-TerminalRecord -Record $record
        $records[$spec.Id] = $record
    }
    $ownerId = if ($WithoutNewer) { 'T-OLD' } else { 'T-NEW' }
    $null = Set-AutoUpgradeStateValues -DshHome $homeDir -Values ([ordered]@{ phase = 'IDLE'; activeTransaction = $null })
    $entryPath = Join-Path $homeDir 'AUTO-UPGRADE-START-HERE.md'
    $entry = Set-AutoUpgradeEntryFile -DshHome $homeDir -TxnId $ownerId -Phase "TERMINAL（$ownerId）" `
        -Summary 'newest terminal owner' -ProductionState 'unchanged' -RecoveryCommand 'scan' `
        -Evidence 'terminal evidence' -Now '2026-10-30T02:00:00.000+00:00'
    if (-not $entry.written) { throw "terminal fixture could not write its owner entry: $($entry.skippedFor)" }
    return [pscustomobject]@{
        Home = $homeDir; Data = $data; Journal = $journal; Old = $records['T-OLD']; New = $records['T-NEW']
        EntryPath = $entryPath
    }
}

function Assert-OldTerminalRefused {
    param($Scenario, [ValidateSet('restore', 'switch')][string]$EntryPoint)
    $recordPath = $Scenario.Old.recordPath
    $recordHashBefore = Get-FileHashHex -Path $recordPath
    $entryHashBefore = Get-FileHashHex -Path $Scenario.EntryPath
    $probeMarker = Join-Path $Scenario.Home "probe-$EntryPoint-started.txt"
    $env:FAKE_BOOT_RECORD_HOME = $probeMarker
    try {
        if ($EntryPoint -eq 'restore') {
            $run = Invoke-Script @($restoreScript, '-DshHome', $Scenario.Home, '-TxnId', 'T-OLD', '-DshCommand', $stub)
        } else {
            $run = Invoke-Script @($switchScript, '-DshHome', $Scenario.Home, '-TxnId', 'T-OLD', '-Rollback', '-DshCommand', $stub)
        }
    } finally {
        Remove-Item Env:FAKE_BOOT_RECORD_HOME -ErrorAction SilentlyContinue
    }
    $json = $run.json | ConvertFrom-Json
    Assert-Equal 3 $run.code "terminal-owner/$EntryPoint`: stale health repair is an owner conflict"
    Assert-Equal 'transaction-authority' ([string]$json.status) "terminal-owner/$EntryPoint`: structured owner status"
    Assert-Equal $false ([bool]$json.changed) "terminal-owner/$EntryPoint`: preflight has no business mutation"
    Assert-True (-not (Test-Path -LiteralPath $probeMarker)) "terminal-owner/$EntryPoint`: no probe is started"
    Assert-Equal $recordHashBefore (Get-FileHashHex -Path $recordPath) "terminal-owner/$EntryPoint`: old tx bytes are unchanged"
    Assert-Equal $entryHashBefore (Get-FileHashHex -Path $Scenario.EntryPath) "terminal-owner/$EntryPoint`: newer entry is unchanged"
    Assert-Equal 0 @((Read-TransactionRecord -Path $recordPath).attestations).Count "terminal-owner/$EntryPoint`: no stale attestation is appended"
}

try {
    foreach ($entryPoint in @('restore', 'switch')) {
        $scenario = New-TerminalOwnerScenario -Name "old-terminal-$entryPoint"
        $healthReady = Get-AutoUpgradeReadiness -Action POSTCHECK_LIVE_BASE -DshHome $scenario.Home `
            -Record $scenario.Old -HostDescriptor $hostDescriptor -ApplyAuthorized $true
        Assert-Equal 'deny' ([string]$healthReady.decision) "terminal-readiness/$entryPoint`: stale live-base repair is denied"
        Assert-Equal 'OWNER_CONFLICT' ([string]$healthReady.reasonCode) "terminal-readiness/$entryPoint`: live-base reason is ownership"
        $recoverReady = Get-AutoUpgradeReadiness -Action RECOVER -DshHome $scenario.Home `
            -Record $scenario.Old -HostDescriptor $hostDescriptor -ApplyAuthorized $true
        Assert-Equal 'deny' ([string]$recoverReady.decision) "terminal-readiness/$entryPoint`: stale recovery noop is denied"
        Assert-Equal 'OWNER_CONFLICT' ([string]$recoverReady.reasonCode) "terminal-readiness/$entryPoint`: recovery reason is ownership"
        Assert-OldTerminalRefused -Scenario $scenario -EntryPoint $entryPoint
    }

    # If health/evidence persistence really changed the tx before an entry write failed, the
    # final JSON must derive changed from durable facts rather than an unset in-memory flag.
    $changed = New-TerminalOwnerScenario -Name 'changed-accounting' -WithoutNewer
    $changedRecordPath = $changed.Old.recordPath
    $changedHashBefore = Get-FileHashHex -Path $changedRecordPath
    New-Item -ItemType Directory -Force -Path "$($changed.EntryPath).tmp" | Out-Null
    $changedProbeMarker = Join-Path $changed.Home 'changed-probe-started.txt'
    $env:FAKE_BOOT_RECORD_HOME = $changedProbeMarker
    try {
        $changedRun = Invoke-Script @($restoreScript, '-DshHome', $changed.Home, '-TxnId', 'T-OLD', '-DshCommand', $stub)
    } finally {
        Remove-Item Env:FAKE_BOOT_RECORD_HOME -ErrorAction SilentlyContinue
    }
    $changedJson = $changedRun.json | ConvertFrom-Json
    $changedHashAfter = Get-FileHashHex -Path $changedRecordPath
    $durableChange = $changedHashAfter -cne $changedHashBefore
    Assert-True ($changedRun.code -ne 0) 'changed-accounting: injected entry-write failure is surfaced'
    Assert-True (Test-Path -LiteralPath $changedProbeMarker -PathType Leaf) 'changed-accounting: probe really ran before the entry failure'
    Assert-True $durableChange 'changed-accounting: tx really changed before the entry failure'
    Assert-True (@((Read-TransactionRecord -Path $changedRecordPath).attestations).Count -ge 1) 'changed-accounting: durable attestation was appended'
    Assert-Equal $durableChange ([bool]$changedJson.changed) 'changed-accounting: JSON changed matches the before/after tx hash'
} finally {
    Remove-Item Env:FAKE_BOOT_RECORD_HOME -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL terminal-repair-boundary: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS terminal-repair-boundary: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
