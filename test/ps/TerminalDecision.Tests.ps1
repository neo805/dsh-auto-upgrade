# Terminal outcome, repair-owner, readiness authorization, and filesystem-shape regressions.
# Run: pwsh -File test/ps/TerminalDecision.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Health.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1') -Force

$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$stub = Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-terminal-decision-' + [guid]::NewGuid().ToString('n'))

function Get-TdMember {
    param($Value, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        if ($Value.Contains($Name)) { return $Value[$Name] }
        return $null
    }
    $property = $Value.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Convert-TdJson {
    param($Run, [Parameter(Mandatory = $true)][string]$Name)
    try { return ($Run.json | ConvertFrom-Json) } catch {
        Assert-True $false "$Name/stdout is one JSON result: $($_.Exception.Message); output=$($Run.text)"
        return [pscustomobject]@{}
    }
}

function Invoke-TdProcess {
    param(
        [Parameter(Mandatory = $true)][string]$Script,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$ProbeHome
    )
    $previousProbeHome = $env:FAKE_BOOT_RECORD_HOME
    $previousProbeMs = $env:FAKE_PROBE_MS
    try {
        $env:FAKE_BOOT_RECORD_HOME = $ProbeHome
        $env:FAKE_PROBE_MS = '1'
        return Invoke-Script -Arguments (@($Script) + $Arguments)
    } finally {
        $env:FAKE_BOOT_RECORD_HOME = $previousProbeHome
        $env:FAKE_PROBE_MS = $previousProbeMs
    }
}

function Open-TdReadLock {
    param([Parameter(Mandatory = $true)][string]$Path)
    # Reads remain possible, while Write-TextAtomic cannot replace the locked destination.
    return [System.IO.File]::Open(
        $Path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read)
}

function Get-TdHash {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return '<missing>'
    }
    return Get-FileHashHex -Path $Path
}

function Get-TdTreeDigest {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Container)) {
        return '<missing>'
    }
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $lines = @(Get-ChildItem -LiteralPath $fullPath -Recurse -File | Sort-Object FullName | ForEach-Object {
            $relative = [System.IO.Path]::GetRelativePath($fullPath, $_.FullName)
            "$relative=$(Get-FileHashHex -Path $_.FullName)"
        })
    return ($lines -join "`n")
}

function Get-TdSiteSnapshot {
    param([Parameter(Mandatory = $true)]$Fixture)
    $oldRecord = $Fixture['old']
    $newRecord = $Fixture['new']
    $data = Join-Path ([string]$Fixture.home) 'auto-upgrade'
    return [ordered]@{
        oldRecord = Get-TdHash -Path ([string]$oldRecord.recordPath)
        newRecord = if ($null -eq $newRecord) { '<none>' } else { Get-TdHash -Path ([string]$newRecord.recordPath) }
        entry = Get-TdHash -Path ([string]$Fixture.entry)
        state = Get-TdHash -Path (Join-Path ([string]$Fixture.home) 'auto-upgrade\state.json')
        journal = Get-TdHash -Path (Join-Path $data 'journal.jsonl')
        live = Get-TdTreeDigest -Path ([string]$oldRecord.livePath)
        attestations = Get-TdTreeDigest -Path (Join-Path $data 'attestations')
    }
}

function Assert-TdSiteUnchanged {
    param($Before, $After, [Parameter(Mandatory = $true)][string]$Name)
    Assert-Equal ($Before | ConvertTo-Json -Depth 5 -Compress) ($After | ConvertTo-Json -Depth 5 -Compress) `
        "$Name/record, entry, state, journal, live and attestations are unchanged"
}

function Set-TdState {
    param([Parameter(Mandatory = $true)][string]$DshHome, [AllowNull()][string]$TxnId)
    Set-AutoUpgradeStateValues -DshHome $DshHome -Values ([ordered]@{ activeTransaction = $TxnId }) | Out-Null
}

function Save-TdRecord {
    param([Parameter(Mandatory = $true)]$Record)
    Write-TextAtomic -Path ([string]$Record.recordPath) -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
    return Read-TransactionRecord -Path ([string]$Record.recordPath)
}

function Set-TdProfileContent {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Manifest,
        [Parameter(Mandatory = $true)][string]$Patch
    )
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Value $Manifest -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Path 'cordis.patch.yml') -Value $Patch -Encoding utf8
}

function New-TdCloseFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Phase = 'failed',
        [switch]$ForeignLive,
        [switch]$PreserveCandidate
    )
    $fixtureHome = Join-Path $tmp $Name
    $data = Join-Path $fixtureHome 'auto-upgrade'
    $live = Join-Path $fixtureHome 'profiles\demo'
    $candidate = Join-Path $data 'shadow\close-outcome\home\profiles\demo'
    Set-TdProfileContent -Path $live -Manifest '{"name":"demo","version":"1.1.0"}' -Patch 'base'
    if ($ForeignLive) {
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"2.0.0"}' -Encoding utf8
    }
    Set-TdProfileContent -Path $candidate -Manifest '{"name":"demo","version":"0.1.0"}' -Patch 'base'
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-01T00:00:00.000+00:00' -TxnId 'close-outcome'
    if (-not $PreserveCandidate) {
        Remove-Item -LiteralPath $candidate -Recurse -Force -ErrorAction SilentlyContinue
    }
    $record.phase = $Phase
    $record = Save-TdRecord -Record $record
    Set-TdState -DshHome $fixtureHome -TxnId 'close-outcome'
    return [ordered]@{
        home = $fixtureHome
        old = $record
        new = $null
        entry = (Join-Path $fixtureHome 'AUTO-UPGRADE-START-HERE.md')
        probe = (Join-Path $fixtureHome 'probe-boot-record.json')
    }
}

function Get-TdLastStepName {
    param($Record)
    $steps = @(Get-TdMember -Value $Record -Name 'steps')
    if ($steps.Count -eq 0) { return $null }
    return [string](Get-TdMember -Value $steps[-1] -Name 'step')
}

function Get-TdAttestationCount {
    param($Record)
    return @(@(Get-TdMember -Value $Record -Name 'attestations') | Where-Object { $null -ne $_ }).Count
}

function Remove-TdTerminalOutcome {
    param([Parameter(Mandatory = $true)][string]$RecordPath)
    $legacy = Get-JsonFile -Path $RecordPath
    if ($legacy -is [System.Collections.IDictionary]) {
        $legacy.Remove('terminalOutcome')
    } else {
        $legacy.PSObject.Properties.Remove('terminalOutcome')
    }
    Write-TextAtomic -Path $RecordPath -Text ((ConvertTo-CanonicalJson -Value $legacy) + "`n")
}

function Assert-TdClosedUnverified {
    param(
        [Parameter(Mandatory = $true)]$Fixture,
        [Parameter(Mandatory = $true)]$Run,
        [Parameter(Mandatory = $true)][string]$LiveBefore,
        [Parameter(Mandatory = $true)][string]$Name
    )
    $json = Convert-TdJson -Run $Run -Name $Name
    Assert-Equal 0 $Run.code "$Name/retry succeeds"
    Assert-True ([bool](Get-TdMember -Value $json -Name 'ok')) "$Name/ok"
    Assert-Equal 'closed-unverified' (Get-TdMember -Value $json -Name 'status') "$Name/closed-unverified survives retry"
    Assert-Equal 'unknown' (Get-TdMember -Value $json -Name 'liveHealth') "$Name/live health is never inferred"
    $record = Read-TransactionRecord -Path ([string]$Fixture.old.recordPath)
    Assert-Equal 'aborted' ([string]$record.phase) "$Name/record remains aborted"
    Assert-Equal 'close-failed' (Get-TdLastStepName -Record $record) "$Name/durable close-failed step remains the legacy fallback"
    $entry = Get-Content -LiteralPath ([string]$Fixture.entry) -Raw
    Assert-Match $entry 'ATTENTION' "$Name/entry remains ATTENTION"
    Assert-True ($entry -notmatch 'IDLE|健康 IDLE|生产未动') "$Name/entry never claims healthy IDLE or untouched production"
    $state = Get-AutoUpgradeState -DshHome ([string]$Fixture.home)
    Assert-Equal 'close-failed-unverified' ([string](Get-TdMember -Value $state -Name 'attention')) "$Name/state remains close-failed ATTENTION"
    Assert-Equal $null (Get-TdMember -Value $state -Name 'activeTransaction') "$Name/stale self-owner is cleared only after an authorized repair"
    Assert-True (-not (Test-Path -LiteralPath ([string]$Fixture.probe))) "$Name/no probe or boot-record marker is created"
    Assert-Equal $LiveBefore (Get-TdTreeDigest -Path ([string]$Fixture.old.livePath)) "$Name/foreign live bytes are unchanged"
    Assert-Equal 0 (Get-TdAttestationCount -Record $record) "$Name/no health attestation is manufactured"
}

function New-TdGate {
    param([Parameter(Mandatory = $true)][string]$Executable)
    return [pscustomobject]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
        note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
        durationMs = 1; error = $null; stdoutTail = $null; stderrTail = $null
        hostExecutable = $Executable
    }
}

function New-TdOwnerFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('rolled-back', 'committed')][string]$OldPhase = 'rolled-back',
        [ValidateSet('staged', 'verified')][string]$NewPhase = 'staged',
        [switch]$FreshBaseEvidence
    )
    $fixtureHome = Join-Path $tmp $Name
    $data = Join-Path $fixtureHome 'auto-upgrade'
    $live = Join-Path $fixtureHome 'profiles\demo'
    $oldCandidate = Join-Path $data 'shadow\T-OLD\home\profiles\demo'
    $newCandidate = Join-Path $data 'shadow\T-NEW\home\profiles\demo'
    Set-TdProfileContent -Path $live -Manifest '{"name":"demo","version":"1.1.0"}' -Patch 'base'
    Set-TdProfileContent -Path $oldCandidate -Manifest '{"name":"demo","version":"0.1.0"}' -Patch 'candidate'
    Set-TdProfileContent -Path $newCandidate -Manifest '{"name":"demo","version":"0.2.0"}' -Patch 'candidate'
    $old = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $oldCandidate `
        -Now '2026-11-01T00:00:00.000+00:00' -TxnId 'T-OLD'
    $old = Set-AutoUpgradeCandidateFingerprint -Record $old
    $old.phase = $OldPhase
    $old = Save-TdRecord -Record $old
    $new = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $newCandidate `
        -Now '2026-11-01T00:01:00.000+00:00' -TxnId 'T-NEW'
    $new = Set-AutoUpgradeCandidateFingerprint -Record $new
    $new.phase = $NewPhase
    $new = Save-TdRecord -Record $new
    Remove-Item -LiteralPath $oldCandidate -Recurse -Force -ErrorAction SilentlyContinue

    if ($FreshBaseEvidence) {
        if ($OldPhase -ne 'rolled-back') { throw 'fresh live-base evidence requires a rolled-back fixture' }
        $descriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $fixtureHome -DshCommand $stub
        $reference = Write-AutoUpgradePostcheckAttestation -Record $old -DshHome $fixtureHome `
            -Gate (New-TdGate -Executable ([string]$descriptor.executable)) -HostDescriptor $descriptor `
            -Scene 'live-base' -AttemptId 'pc-terminal-decision'
        $old = Add-AutoUpgradeAttestationReference -Record $old -Reference $reference `
            -JournalPath (Join-Path $data 'journal.jsonl')
        $old = Save-TdRecord -Record $old
        $health = Test-AutoUpgradeLiveBaseHealth -Record $old -HostDescriptor $descriptor
        if (-not $health.ok) { throw "invalid fresh-evidence fixture '$Name': $($health.problems -join '; ')" }
    }

    $entry = Join-Path $fixtureHome 'AUTO-UPGRADE-START-HERE.md'
    Set-TdState -DshHome $fixtureHome -TxnId 'T-OLD'
    Set-AutoUpgradeEntryFile -DshHome $fixtureHome -TxnId 'T-OLD' -Phase $OldPhase `
        -Summary 'old terminal owner fixture' -ProductionState 'fixture' -RecoveryCommand 'Restore-AutoUpgrade.ps1' `
        -Evidence 'terminal owner fixture' -Now '2026-11-01T00:02:00.000+00:00' | Out-Null
    # Terminal entry completion naturally clears activeTransaction; recreate the stale pointer deliberately.
    Set-TdState -DshHome $fixtureHome -TxnId 'T-OLD'
    return [ordered]@{
        home = $fixtureHome; old = $old; new = $new; entry = $entry
        probe = (Join-Path $fixtureHome 'probe-boot-record.json')
    }
}

function New-TdClosedWithNewerFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('staged', 'verified')][string]$NewPhase
    )
    $fixture = New-TdCloseFixture -Name $Name -ForeignLive
    $closeRun = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$fixture.probe) -Arguments @(
        '-DshHome', $fixture.home, '-TxnId', 'close-outcome', '-DshCommand', $stub, '-CloseFailed')
    if ($closeRun.code -ne 0) { throw "could not create closed fixture '$Name': $($closeRun.text)" }

    $data = Join-Path $fixture.home 'auto-upgrade'
    $newCandidate = Join-Path $data 'shadow\T-NEW\home\profiles\demo'
    Set-TdProfileContent -Path $newCandidate -Manifest '{"name":"demo","version":"0.2.0"}' -Patch 'candidate'
    $new = New-AutoUpgradeTransaction -DataDir $data -Profile demo `
        -LivePath ([string]$fixture.old.livePath) -CandidatePath $newCandidate `
        -Now '2026-11-01T00:01:00.000+00:00' -TxnId 'T-NEW'
    $new = Set-AutoUpgradeCandidateFingerprint -Record $new
    $new.phase = $NewPhase
    $new = Save-TdRecord -Record $new
    $fixture.new = $new

    Set-TdState -DshHome $fixture.home -TxnId 'close-outcome'
    Set-AutoUpgradeEntryFile -DshHome $fixture.home -TxnId 'close-outcome' -Phase 'aborted' `
        -Summary 'ATTENTION closed-unverified stale owner fixture' -ProductionState 'unknown' `
        -RecoveryCommand 'Restore-AutoUpgrade.ps1' -Evidence 'durable close-failed step' `
        -Now '2026-11-01T00:02:00.000+00:00' | Out-Null
    Set-AutoUpgradeStateValues -DshHome $fixture.home -Values ([ordered]@{
            phase = 'ATTENTION'; attention = 'close-failed-unverified'; activeTransaction = 'close-outcome'
        }) | Out-Null
    return $fixture
}

function Invoke-TdReadiness {
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TxnId,
        [Parameter(Mandatory = $true)][string]$Action,
        [bool]$Preview = $false,
        [bool]$ApplyAuthorized = $false
    )
    $recordPath = Join-Path $DshHome "auto-upgrade\tx\$TxnId.json"
    $record = Read-TransactionRecord -Path $recordPath
    $descriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $DshHome -DshCommand $stub
    return Get-AutoUpgradeReadiness -DshHome $DshHome -Record $record -Action $Action `
        -HostDescriptor $descriptor -Preview:$Preview -ApplyAuthorized:$ApplyAuthorized
}

function New-TdShapeFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('promoted', 'rolled-back', 'committed')][string]$Phase
    )
    $fixtureHome = Join-Path $tmp $Name
    $data = Join-Path $fixtureHome 'auto-upgrade'
    $live = Join-Path $fixtureHome 'profiles\demo'
    $candidate = Join-Path $data 'shadow\shape\home\profiles\demo'
    Set-TdProfileContent -Path $candidate -Manifest '{"name":"demo","version":"0.1.0"}' -Patch 'candidate'
    if ($Phase -eq 'promoted') {
        Set-TdProfileContent -Path $live -Manifest '{"name":"demo","version":"0.1.0"}' -Patch 'candidate'
        $quarantine = Join-Path $data 'quarantine\shape\original'
        Set-TdProfileContent -Path $quarantine -Manifest '{"name":"demo","version":"1.0.0"}' -Patch 'base'
    } else {
        Set-TdProfileContent -Path $live -Manifest '{"name":"demo","version":"1.0.0"}' -Patch 'base'
    }
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-01T00:00:00.000+00:00' -TxnId 'shape'
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $record.phase = $Phase
    $record = Save-TdRecord -Record $record
    Set-TdState -DshHome $fixtureHome -TxnId 'shape'
    return [ordered]@{
        home = $fixtureHome; old = $record; new = $null
        entry = (Join-Path $fixtureHome 'AUTO-UPGRADE-START-HERE.md')
        probe = (Join-Path $fixtureHome 'probe-boot-record.json')
    }
}

try {
    # 1. A successful CloseFailed persists its outcome with the aborted record.
    $closeSuccess = New-TdCloseFixture -Name 'close-success' -ForeignLive
    $closeLiveBefore = Get-TdTreeDigest -Path ([string]$closeSuccess.old.livePath)
    $closeSuccessRun = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$closeSuccess.probe) -Arguments @(
        '-DshHome', $closeSuccess.home, '-TxnId', 'close-outcome', '-DshCommand', $stub, '-CloseFailed')
    Assert-TdClosedUnverified -Fixture $closeSuccess -Run $closeSuccessRun -LiveBefore $closeLiveBefore -Name 'close-success'
    $closeSuccessRecord = Read-TransactionRecord -Path ([string]$closeSuccess.old.recordPath)
    Assert-Equal 'closed-unverified' (Get-TdMember -Value $closeSuccessRecord -Name 'terminalOutcome') `
        'close-success/Save-Record persists terminalOutcome atomically with phase=aborted'

    # An entry failure happens after the durable close-failed record. Exercise both retry entry points
    # with terminalOutcome deliberately removed so only the durable step can identify the outcome.
    foreach ($retryKind in @('CloseFailed', 'Restore')) {
        $caseName = "close-entry-retry-$retryKind"
        $fixture = New-TdCloseFixture -Name $caseName -ForeignLive
        Set-AutoUpgradeEntryFile -DshHome $fixture.home -TxnId 'close-outcome' -Phase 'failed' `
            -Summary 'pre-existing entry' -ProductionState 'unknown' -RecoveryCommand 'Restore-AutoUpgrade.ps1' `
            -Evidence 'pre-existing entry fixture' -Now '2026-11-01T00:02:00.000+00:00' | Out-Null
        $entryBefore = Get-TdHash -Path ([string]$fixture.entry)
        $liveBefore = Get-TdTreeDigest -Path ([string]$fixture.old.livePath)
        $entryLock = Open-TdReadLock -Path ([string]$fixture.entry)
        try {
            $firstRun = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$fixture.probe) -Arguments @(
                '-DshHome', $fixture.home, '-TxnId', 'close-outcome', '-DshCommand', $stub, '-CloseFailed')
        } finally {
            $entryLock.Dispose()
        }
        Assert-Equal 1 $firstRun.code "$caseName/entry replacement failure is unexpected I/O"
        $durable = Read-TransactionRecord -Path ([string]$fixture.old.recordPath)
        Assert-Equal 'aborted' ([string]$durable.phase) "$caseName/aborted record was durable before the entry failure"
        Assert-Equal 'close-failed' (Get-TdLastStepName -Record $durable) "$caseName/close-failed step was durable before the entry failure"
        Assert-Equal 'closed-unverified' (Get-TdMember -Value $durable -Name 'terminalOutcome') `
            "$caseName/terminalOutcome was durable before the entry failure"
        Assert-Equal $entryBefore (Get-TdHash -Path ([string]$fixture.entry)) "$caseName/locked entry was not replaced"
        Assert-Equal $liveBefore (Get-TdTreeDigest -Path ([string]$fixture.old.livePath)) "$caseName/first failure leaves foreign live unchanged"
        Assert-True (-not (Test-Path -LiteralPath ([string]$fixture.probe))) "$caseName/first failure does not probe"

        Remove-TdTerminalOutcome -RecordPath ([string]$fixture.old.recordPath)
        $retryArguments = @('-DshHome', $fixture.home, '-TxnId', 'close-outcome', '-DshCommand', $stub)
        if ($retryKind -eq 'CloseFailed') { $retryArguments += '-CloseFailed' }
        $retryRun = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$fixture.probe) -Arguments $retryArguments
        Assert-TdClosedUnverified -Fixture $fixture -Run $retryRun -LiveBefore $liveBefore -Name "$caseName/legacy-fallback"
    }

    # A durable closed-unverified outcome never authorizes an old entry/state repair over a newer
    # nonterminal, regardless of whether the retry uses ordinary Restore or explicit CloseFailed.
    foreach ($newPhase in @('staged', 'verified')) {
        foreach ($retryKind in @('Restore', 'CloseFailed')) {
            $name = "closed-with-newer-$retryKind-$newPhase"
            $fixture = New-TdClosedWithNewerFixture -Name $name -NewPhase $newPhase
            $before = Get-TdSiteSnapshot -Fixture $fixture
            $arguments = @('-DshHome', $fixture.home, '-TxnId', 'close-outcome', '-DshCommand', $stub)
            if ($retryKind -eq 'CloseFailed') { $arguments += '-CloseFailed' }
            $run = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$fixture.probe) -Arguments $arguments
            $json = Convert-TdJson -Run $run -Name $name
            Assert-Equal 3 $run.code "$name/owner conflict exit"
            Assert-True (-not [bool](Get-TdMember -Value $json -Name 'ok')) "$name/ok=false"
            Assert-Equal 'transaction-authority' (Get-TdMember -Value $json -Name 'status') "$name/transaction-authority status"
            Assert-Equal 'OWNER_CONFLICT' (Get-TdMember -Value $json -Name 'reasonCode') "$name/OWNER_CONFLICT"
            Assert-TdSiteUnchanged -Before $before -After (Get-TdSiteSnapshot -Fixture $fixture) -Name $name
            Assert-True (-not (Test-Path -LiteralPath ([string]$fixture.probe))) "$name/no probe"
        }
    }

    # 2. A record destination can remain readable while its atomic replacement fails.
    $recordFault = New-TdCloseFixture -Name 'close-record-save-failure' -ForeignLive
    $recordBefore = Get-TdHash -Path ([string]$recordFault.old.recordPath)
    $recordLiveBefore = Get-TdTreeDigest -Path ([string]$recordFault.old.livePath)
    $recordLock = Open-TdReadLock -Path ([string]$recordFault.old.recordPath)
    try {
        $recordFaultRun = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$recordFault.probe) -Arguments @(
            '-DshHome', $recordFault.home, '-TxnId', 'close-outcome', '-DshCommand', $stub, '-CloseFailed')
    } finally {
        $recordLock.Dispose()
    }
    $recordFaultJson = Convert-TdJson -Run $recordFaultRun -Name 'record-save-failure'
    Assert-Equal 1 $recordFaultRun.code 'record-save-failure/unexpected persistence I/O is exit 1, not a domain refusal'
    Assert-True (-not [bool](Get-TdMember -Value $recordFaultJson -Name 'ok')) 'record-save-failure/ok=false'
    Assert-Equal $recordBefore (Get-TdHash -Path ([string]$recordFault.old.recordPath)) 'record-save-failure/readable original record is unchanged'
    Assert-Equal 'failed' ([string](Read-TransactionRecord -Path ([string]$recordFault.old.recordPath)).phase) `
        'record-save-failure/no in-memory phase change escaped persistence'
    Assert-Equal $recordLiveBefore (Get-TdTreeDigest -Path ([string]$recordFault.old.livePath)) 'record-save-failure/foreign live is unchanged'
    Assert-True (-not (Test-Path -LiteralPath ([string]$recordFault.probe))) 'record-save-failure/no probe'

    $domainRun = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$recordFault.probe) -Arguments @(
        '-DshHome', $recordFault.home, '-TxnId', 'close-outcome', '-DshCommand', $stub)
    $domainJson = Convert-TdJson -Run $domainRun -Name 'record-save-domain-control'
    Assert-Equal 2 $domainRun.code 'record-save-domain-control/manual recovery remains a domain exit 2'
    Assert-Equal 'manual-recovery' (Get-TdMember -Value $domainJson -Name 'status') 'record-save-domain-control/manual-recovery status'
    Assert-Equal $recordBefore (Get-TdHash -Path ([string]$recordFault.old.recordPath)) 'record-save-domain-control/record remains unchanged'
    Assert-Equal $recordLiveBefore (Get-TdTreeDigest -Path ([string]$recordFault.old.livePath)) 'record-save-domain-control/live remains unchanged'

    # 3. Fresh evidence keeps these cases away from the existing health-repair guard. The stale
    # self-owner itself is enough to plan entry/state writes, so a newer nonterminal must deny them.
    foreach ($newPhase in @('staged', 'verified')) {
        foreach ($restoreMode in @('execute', 'dry-run')) {
            $name = "stale-restore-$restoreMode-$newPhase"
            $fixture = New-TdOwnerFixture -Name $name -OldPhase 'rolled-back' -NewPhase $newPhase -FreshBaseEvidence
            $before = Get-TdSiteSnapshot -Fixture $fixture
            $arguments = @('-DshHome', $fixture.home, '-TxnId', 'T-OLD', '-DshCommand', $stub)
            if ($restoreMode -eq 'dry-run') { $arguments += '-DryRun' }
            $run = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$fixture.probe) -Arguments $arguments
            $json = Convert-TdJson -Run $run -Name $name
            Assert-Equal 3 $run.code "$name/owner conflict exit"
            Assert-True (-not [bool](Get-TdMember -Value $json -Name 'ok')) "$name/ok=false"
            Assert-Equal 'transaction-authority' (Get-TdMember -Value $json -Name 'status') "$name/transaction-authority status"
            Assert-Equal 'OWNER_CONFLICT' (Get-TdMember -Value $json -Name 'reasonCode') "$name/OWNER_CONFLICT"
            Assert-TdSiteUnchanged -Before $before -After (Get-TdSiteSnapshot -Fixture $fixture) -Name $name
            Assert-True (-not (Test-Path -LiteralPath ([string]$fixture.probe))) "$name/no probe"
        }

        $name = "stale-switch-commit-$newPhase"
        $fixture = New-TdOwnerFixture -Name $name -OldPhase 'committed' -NewPhase $newPhase
        $before = Get-TdSiteSnapshot -Fixture $fixture
        $run = Invoke-TdProcess -Script $switchScript -ProbeHome ([string]$fixture.probe) -Arguments @(
            '-DshHome', $fixture.home, '-TxnId', 'T-OLD', '-DshCommand', $stub, '-Commit')
        $json = Convert-TdJson -Run $run -Name $name
        Assert-Equal 3 $run.code "$name/owner conflict exit"
        Assert-True (-not [bool](Get-TdMember -Value $json -Name 'ok')) "$name/ok=false"
        Assert-Equal 'transaction-authority' (Get-TdMember -Value $json -Name 'status') "$name/transaction-authority status"
        Assert-Equal 'OWNER_CONFLICT' (Get-TdMember -Value $json -Name 'reasonCode') "$name/OWNER_CONFLICT"
        Assert-TdSiteUnchanged -Before $before -After (Get-TdSiteSnapshot -Fixture $fixture) -Name $name
        Assert-True (-not (Test-Path -LiteralPath ([string]$fixture.probe))) "$name/no probe"
    }

    # A foreign owner is not by itself a reason to reject a genuinely effect-free terminal noop.
    $foreignNoop = New-TdOwnerFixture -Name 'foreign-owner-pure-noop' -OldPhase 'rolled-back' -NewPhase 'staged' -FreshBaseEvidence
    Set-TdState -DshHome $foreignNoop.home -TxnId 'T-NEW'
    Set-AutoUpgradeEntryFile -DshHome $foreignNoop.home -TxnId 'T-NEW' -Phase 'staged' `
        -Summary 'new active owner' -ProductionState 'active' -RecoveryCommand 'Restore-AutoUpgrade.ps1' `
        -Evidence 'new active owner fixture' -Now '2026-11-01T00:03:00.000+00:00' | Out-Null
    Set-TdState -DshHome $foreignNoop.home -TxnId 'T-NEW'
    $foreignBefore = Get-TdSiteSnapshot -Fixture $foreignNoop
    $foreignRun = Invoke-TdProcess -Script $restoreScript -ProbeHome ([string]$foreignNoop.probe) -Arguments @(
        '-DshHome', $foreignNoop.home, '-TxnId', 'T-OLD', '-DshCommand', $stub)
    $foreignJson = Convert-TdJson -Run $foreignRun -Name 'foreign-owner-pure-noop'
    Assert-Equal 0 $foreignRun.code 'foreign-owner-pure-noop/success'
    Assert-True ([bool](Get-TdMember -Value $foreignJson -Name 'ok')) 'foreign-owner-pure-noop/ok'
    Assert-TdSiteUnchanged -Before $foreignBefore -After (Get-TdSiteSnapshot -Fixture $foreignNoop) -Name 'foreign-owner-pure-noop'
    Assert-True (-not (Test-Path -LiteralPath ([string]$foreignNoop.probe))) 'foreign-owner-pure-noop/no probe'

    # 4. Readiness and CLI consume the same owner decision for terminal recovery and committed retry.
    foreach ($newPhase in @('staged', 'verified')) {
        foreach ($action in @('RECOVER', 'COMMIT')) {
            $name = "readiness-owner-$action-$newPhase"
            $oldPhase = if ($action -eq 'RECOVER') { 'rolled-back' } else { 'committed' }
            $fixture = if ($action -eq 'RECOVER') {
                New-TdOwnerFixture -Name $name -OldPhase $oldPhase -NewPhase $newPhase -FreshBaseEvidence
            } else {
                New-TdOwnerFixture -Name $name -OldPhase $oldPhase -NewPhase $newPhase
            }
            $before = Get-TdSiteSnapshot -Fixture $fixture
            $decision = Invoke-TdReadiness -DshHome $fixture.home -TxnId 'T-OLD' -Action $action -ApplyAuthorized $true
            Assert-Equal 'deny' ([string]$decision.decision) "$name/deny"
            Assert-Equal 'OWNER_CONFLICT' ([string]$decision.reasonCode) "$name/OWNER_CONFLICT"
            Assert-TdSiteUnchanged -Before $before -After (Get-TdSiteSnapshot -Fixture $fixture) -Name $name
        }
    }

    # 5. Both Postcheck scenes are real probes. Preview or ApplyAuthorized authorizes the
    # action; preview=false/apply=false must not report decision=ready.
    foreach ($action in @('POSTCHECK_LIVE_CANDIDATE', 'POSTCHECK_LIVE_BASE')) {
        $phase = if ($action -eq 'POSTCHECK_LIVE_CANDIDATE') { 'promoted' } else { 'rolled-back' }
        $fixture = New-TdShapeFixture -Name "authorization-$action" -Phase $phase
        foreach ($preview in @($false, $true)) {
            foreach ($apply in @($false, $true)) {
                $name = "$action/preview=$preview/apply=$apply"
                $decision = Invoke-TdReadiness -DshHome $fixture.home -TxnId 'shape' -Action $action `
                    -Preview $preview -ApplyAuthorized $apply
                if (-not $preview -and -not $apply) {
                    Assert-Equal 'deny' ([string]$decision.decision) "$name/deny"
                            Assert-Equal 'APPLY_AUTHORIZATION_MISSING' ([string]$decision.reasonCode) "$name/apply is mandatory"
                } else {
                    Assert-Equal 'ready' ([string]$decision.decision) "$name/authorized"
                    Assert-Equal 'OK' ([string]$decision.reasonCode) "$name/OK"
                }
            }
        }
    }

    # 6. A candidate retained by restore-original is inert evidence when live is the original
    # base and no quarantine/discarded tree remains. It is not by itself a phase conflict.
    $retained = New-TdShapeFixture -Name 'shape-retained-candidate' -Phase 'rolled-back'
    $retainedPlan = Get-AutoUpgradeRecoveryPlan -Record $retained.old
    Assert-Equal 'noop' ([string]$retainedPlan.action) 'retained-candidate/planner noop'
    foreach ($apply in @($false, $true)) {
        $decision = Invoke-TdReadiness -DshHome $retained.home -TxnId 'shape' -Action 'POSTCHECK_LIVE_BASE' `
            -Preview (-not $apply) -ApplyAuthorized $apply
        Assert-Equal 'ready' ([string]$decision.decision) "retained-candidate/apply=$apply ready decision"
        Assert-Equal 'OK' ([string]$decision.reasonCode) "retained-candidate/apply=$apply OK"
    }

    $withQuarantine = New-TdShapeFixture -Name 'shape-retained-with-quarantine' -Phase 'rolled-back'
    New-Item -ItemType Directory -Force -Path ([string]$withQuarantine.old.quarantinePath) | Out-Null
    $quarantinePlan = Get-AutoUpgradeRecoveryPlan -Record $withQuarantine.old
    Assert-Equal 'manual' ([string]$quarantinePlan.action) 'retained-candidate/quarantine makes planner manual'
    $quarantineDecision = Invoke-TdReadiness -DshHome $withQuarantine.home -TxnId 'shape' -Action 'POSTCHECK_LIVE_BASE' -Preview $true
    Assert-Equal 'deny' ([string]$quarantineDecision.decision) 'retained-candidate/quarantine deny'
    Assert-Equal 'PHASE_CONFLICT' ([string]$quarantineDecision.reasonCode) 'retained-candidate/quarantine PHASE_CONFLICT'

    $foreignLive = New-TdShapeFixture -Name 'shape-retained-foreign-live' -Phase 'rolled-back'
    Set-TdProfileContent -Path ([string]$foreignLive.old.livePath) -Manifest '{"name":"demo","version":"9.0.0"}' -Patch 'foreign'
    $foreignDecision = Invoke-TdReadiness -DshHome $foreignLive.home -TxnId 'shape' -Action 'POSTCHECK_LIVE_BASE' -Preview $true
    Assert-Equal 'deny' ([string]$foreignDecision.decision) 'retained-candidate/foreign live deny'
    Assert-Equal 'IDENTITY_MISMATCH' ([string]$foreignDecision.reasonCode) 'retained-candidate/foreign live IDENTITY_MISMATCH'

    $candidateLive = New-TdShapeFixture -Name 'shape-retained-candidate-live' -Phase 'rolled-back'
    Set-TdProfileContent -Path ([string]$candidateLive.old.livePath) -Manifest '{"name":"demo","version":"0.1.0"}' -Patch 'candidate'
    $candidateDecision = Invoke-TdReadiness -DshHome $candidateLive.home -TxnId 'shape' -Action 'POSTCHECK_LIVE_BASE' -Preview $true
    Assert-Equal 'deny' ([string]$candidateDecision.decision) 'retained-candidate/candidate live deny'
    Assert-Equal 'IDENTITY_MISMATCH' ([string]$candidateDecision.reasonCode) 'retained-candidate/candidate live IDENTITY_MISMATCH'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$(if ($script:Failures.Count -eq 0) { 'PASS' } else { 'FAIL' }) terminal-decision: $script:Assertions assertions"
if ($script:Failures.Count -gt 0) {
    $script:Failures | ForEach-Object { Write-Host "`n[FAIL] $_" }
    exit 1
}
