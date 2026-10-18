#requires -Version 7.0
<#
.SYNOPSIS
    Build a candidate profile and verify it without touching production.

.DESCRIPTION
    Copies the live profile's manifest files into an isolated candidate home, installs
    the requested spec there (so node_modules belongs to the candidate, not to a copy),
    then runs the bundle-layer gate and the isolated boot gate. On success the
    transaction reaches `verified` and is ready for Invoke-AutoUpgradeSwitch.ps1.

    Production is never modified: nothing leaves `$DSH_HOME/auto-upgrade/` except the
    root entry file.

.PARAMETER Plugin
    Package name to stage, e.g. `dsh-lit-search`.

.PARAMETER Spec
    Version or source spec to install, e.g. `0.1.4`, `file:C:/x/y.tgz`, `github:a/b#sha`.

.PARAMETER SkipInstall
    Rehearsal mode: use `-CandidatePath` as-is instead of running the plugin install.

.PARAMETER DshCommand
    Override the `dsh` executable (tests pass a stub).
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$Profile = 'web',
    [string]$Plugin,
    [string]$Spec,
    [switch]$SkipInstall,
    [string]$CandidatePath,
    [switch]$NoBoot,
    [string]$DshCommand,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1')

$started = Get-Date
$now = $started.ToString('o')
$stamp = $started.ToString('yyyyMMdd-HHmmss')
$resolvedHome = Resolve-DshHome -Override $DshHome
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$liveProfile = Join-Path $resolvedHome (Join-Path 'profiles' $Profile)
$journalPath = Join-Path $dataDir 'journal.jsonl'
$reportsDir = Join-Path $dataDir 'reports'
New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null

if (-not (Test-Path -LiteralPath (Join-Path $liveProfile 'package.json'))) {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = 'VERIFY'; error = "profile '$Profile' not found at live home" }) -Depth 4)
    exit 1
}
if (-not $SkipInstall -and ([string]::IsNullOrWhiteSpace($Plugin) -or [string]::IsNullOrWhiteSpace($Spec))) {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = 'VERIFY'; error = 'Plugin and Spec are required unless -SkipInstall is used' }) -Depth 4)
    exit 1
}

$lock = Enter-AutoUpgradeLock -Path (Join-Path $dataDir 'locks\upgrade.lock')
if ($null -eq $lock) {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $true; phase = 'VERIFY'; skipped = 'locked' }) -Depth 4)
    exit 0
}

try {
    Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $Profile -Op 'verify.start' -Ok $true

    # Snapshot before anything else, so a bad candidate always has a rollback point.
    $snapshot = New-ProfileSnapshot -DshHome $resolvedHome -Profile $Profile -SnapshotRoot (Join-Path $dataDir 'snapshots') -Now $now -DshVersion (Get-DshVersion -DshHome $resolvedHome).version

    $txnId = "$Profile-" + $started.ToString('yyyyMMddHHmmss') + '-' + (Get-ShortHash -Text "$Profile|$Plugin|$Spec|$now" -Length 6)
    $candidateHome = Join-Path $dataDir "shadow\$txnId\home"
    $candidateProfile = Join-Path $candidateHome (Join-Path 'profiles' $Profile)
    $txn = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Profile -LivePath $liveProfile -CandidatePath $candidateProfile -Now $now -TxnId $txnId

    if ($SkipInstall) {
        if ([string]::IsNullOrWhiteSpace($CandidatePath) -or -not (Test-Path -LiteralPath $CandidatePath)) {
            throw '-SkipInstall requires an existing -CandidatePath'
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $candidateProfile) | Out-Null
        Copy-Item -LiteralPath $CandidatePath -Destination $candidateProfile -Recurse -Force
    } else {
        # Candidate profile starts as a copy of the live manifest files only.
        New-Item -ItemType Directory -Force -Path $candidateProfile | Out-Null
        foreach ($name in @('package.json', 'cordis.patch.yml', 'cordis.yml', 'pnpm-workspace.yaml', 'pnpm-lock.yaml', 'settings.yaml', 'compatibility.json')) {
            $src = Join-Path $liveProfile $name
            if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $candidateProfile $name) -Force }
        }
        $dshExe = if ($DshCommand) { $DshCommand } else { (Get-Command dsh -ErrorAction Stop).Source }
        $previousHome = $env:DSH_HOME
        try {
            $env:DSH_HOME = $candidateHome
            $installOutput = & $dshExe plugin --profile $Profile add "$Plugin@$Spec" 2>&1 | Out-String
            $installCode = $LASTEXITCODE
        } finally {
            $env:DSH_HOME = $previousHome
        }
        if ($installCode -ne 0) {
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-failed' -Ok $false -Detail @{ code = $installCode }
            throw "candidate install failed (exit $installCode): $(($installOutput -split "`n" | Select-Object -Last 3) -join ' ')"
        }
    }

    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journalPath

    $dumpGate = Invoke-DumpGate -DshCommand $DshCommand -Profile $Profile -DshHome $candidateHome
    $bootGate = $null
    if (-not $NoBoot -and $dumpGate.ok) {
        $bootGate = Invoke-BootGate -DshCommand $DshCommand -Profile $Profile -DshHome $candidateHome
    }

    $ok = $dumpGate.ok -and ($NoBoot -or ($null -ne $bootGate -and $bootGate.ok))
    if ($ok) {
        $txn = Set-AutoUpgradePhase -Record $txn -Phase 'verified' -JournalPath $journalPath
    } else {
        $txn.phase = 'failed'
        $txn.error = if (-not $dumpGate.ok) { "dump gate: $($dumpGate.error)" } else { "boot gate: $($bootGate.error)" }
        Write-TextAtomic -Path $txn.recordPath -Text ((ConvertTo-CanonicalJson -Value $txn) + "`n")
        Add-JournalEntry -Path $journalPath -Phase 'failed' -Target $txnId -Op 'verify.failed' -Ok $false -Detail @{ error = $txn.error }
    }

    $report = [ordered]@{
        schemaVersion = 1
        generatedAt   = $now
        mode          = 'verify'
        txnId         = $txnId
        profile       = $Profile
        plugin        = $Plugin
        spec          = $Spec
        ok            = $ok
        snapshot      = [ordered]@{ id = $snapshot.id; path = $snapshot.path }
        candidate     = $candidateProfile
        gates         = [ordered]@{
            dump = [ordered]@{ ok = $dumpGate.ok; exit = $dumpGate.exitCode; warnings = $dumpGate.warnings; error = $dumpGate.error; note = $dumpGate.note }
            boot = if ($bootGate) { [ordered]@{ ok = $bootGate.ok; status = $bootGate.status; marker = $bootGate.marker; url = $bootGate.url; error = $bootGate.error } } else { $null }
        }
        evidence      = '$DSH_HOME/auto-upgrade'
    }
    $jsonPath = Join-Path $reportsDir "$stamp-verify.json"
    $mdPath = Join-Path $reportsDir "$stamp-verify.md"
    Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")

    $md = @"
# 候选验证 · $Profile · $Plugin@$Spec

- 事务：``$txnId``
- 结论：$(if ($ok) { '通过，可切换' } else { '未通过，生产未动' })
- 快照：``$($snapshot.id)``

## 闸门
- dump-default：exit=$($dumpGate.exitCode)，warnings=$($dumpGate.warnings)$(if ($dumpGate.error) { "，error=$($dumpGate.error)" })
$(if ($bootGate) { "- boot：$(if ($bootGate.ok) { 'ok' } else { 'failed' })，HTTP $($bootGate.status)，marker=$($bootGate.marker)" })

## 下一步
$(if ($ok) { "pwsh -File `$DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -TxnId $txnId -Confirm" } else { '修复后重跑 verify；生产面未改动。' })
"@
    Write-TextAtomic -Path $mdPath -Text $md

    $summary = [ordered]@{
        ok        = $ok
        phase     = $txn.phase
        txnId     = $txnId
        profile   = $Profile
        report    = $mdPath
        snapshot  = $snapshot.id
        gate      = [ordered]@{ dump = $dumpGate.ok; boot = if ($bootGate) { $bootGate.ok } else { $null } }
    }
    $json = ConvertTo-Json -Compress -InputObject $summary -Depth 6
    if ($OutputPath) { Write-TextAtomic -Path $OutputPath -Text ($json + "`n") }
    Write-Output $json
    exit $(if ($ok) { 0 } else { 2 })
} catch {
    Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $Profile -Op 'verify.error' -Ok $false -Detail @{ error = $_.Exception.Message }
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = 'VERIFY'; error = $_.Exception.Message }) -Depth 4)
    exit 1
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
