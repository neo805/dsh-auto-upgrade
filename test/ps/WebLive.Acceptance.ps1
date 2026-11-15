# T6-R4: opt-in real Web acceptance. This file is intentionally NOT named *.Tests.ps1.
# It never targets ambient Desktop/Web and never creates a committed fixture bypass.
# N1/N6 contract: the caller first stages the real candidate and runs unified Verify,
# including a completed tool-ab-v1/v5 pre-change A/B report. This script consumes only
# that verified/promoted Transaction and its existing TxnId; it does not prepare or
# copy a FixtureProfile. Missing/invalid preparation fails closed before Supervisor.
param(
    [switch]$RealWeb,
    [string]$AllowedRoot,
    [string]$TransactionRecordPath,
    [string]$Profile = 'webaccept',
    [ValidateRange(1, 1800)][int]$TimeoutSeconds = 1800,
    [switch]$CleanupRunRoot
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

if (-not $RealWeb) {
    Write-Host 'FAIL web-live acceptance: explicit -RealWeb is required; refusing to run or prompt against ambient Web' -ForegroundColor Red
    exit 2
}
if ($env:DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE -ne '1') {
    Write-Host 'FAIL web-live acceptance: -RealWeb requires DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE=1' -ForegroundColor Red
    exit 2
}
if ([string]::IsNullOrWhiteSpace($AllowedRoot) -or [string]::IsNullOrWhiteSpace($TransactionRecordPath)) {
    Write-Host 'FAIL web-live acceptance: isolated AllowedRoot and a verified TransactionRecordPath from N1/N6 are required' -ForegroundColor Red
    exit 2
}

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force -ErrorAction Stop
$allowed = (Resolve-Path -LiteralPath $AllowedRoot -ErrorAction Stop).Path.TrimEnd('\')
$recordPath = (Resolve-Path -LiteralPath $TransactionRecordPath -ErrorAction Stop).Path
$tempRoot = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')
if (-not $allowed.StartsWith($tempRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Host "FAIL web-live acceptance: AllowedRoot must be below TEMP, not $allowed" -ForegroundColor Red
    exit 2
}
$record = Read-TransactionRecord -Path $recordPath
$dataDir = Get-AutoUpgradeRecordDataRoot -Record $record
foreach ($path in @($recordPath, $dataDir, [string]$record.livePath, [string]$record.candidatePath, [string]$record.quarantinePath)) {
    $full = [System.IO.Path]::GetFullPath([string]$path)
    if (-not $full.StartsWith($allowed + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "FAIL web-live acceptance: transaction path escapes AllowedRoot: $full" -ForegroundColor Red
        exit 2
    }
}
if ($Profile -in @('desktop', 'web') -or $allowed -match '\\\.dsh(?:\\|$)' -or [string]$record.profile -in @('desktop', 'web')) {
    Write-Host 'FAIL web-live acceptance: production/Desktop profile names and ambient .dsh roots are forbidden' -ForegroundColor Red
    exit 2
}
if ([string]$record.profile -ne $Profile) {
    Write-Host "FAIL web-live acceptance: Profile must match transaction profile '$($record.profile)'" -ForegroundColor Red
    exit 2
}
if ([string]$record.targetKind -ne 'core') {
    Write-Host "FAIL web-live acceptance: live activation requires a core transaction, not targetKind='$($record.targetKind)'" -ForegroundColor Red
    exit 2
}
if ([string]$record.phase -notin @('verified', 'promoted') -or [string]$record.verificationLevel -ne 'verified' -or -not [bool]$record.readyToPromote) {
    Write-Host "FAIL web-live acceptance: transaction must be verified or promoted with verified readyToPromote evidence (phase=$($record.phase))" -ForegroundColor Red
    exit 2
}
if ([string]::IsNullOrWhiteSpace([string]$record.reportPath) -or -not (Test-Path -LiteralPath ([string]$record.reportPath) -PathType Leaf)) {
    Write-Host 'FAIL web-live acceptance: unified Verify report is missing; run the N1/N6 preparation first' -ForegroundColor Red
    exit 2
}
$report = Get-Content -LiteralPath ([string]$record.reportPath) -Raw | ConvertFrom-Json
$toolProbe = $report.toolProbe
$toolProbeHash = if ($null -ne $toolProbe) { Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $toolProbe) -Length 64 } else { '' }
if (-not [bool]$report.readyToPromote -or [string]$report.verificationLevel -ne 'verified' -or
    $null -eq $toolProbe -or [string]$toolProbe.kind -ne 'tool-ab-v1' -or [int]$toolProbe.suiteVersion -ne 5 -or
    -not [bool]$toolProbe.completed -or -not [bool]$toolProbe.summary.passed -or [bool]$toolProbe.summary.veto -or
    $null -eq $toolProbe.sceneA -or $null -eq $toolProbe.sceneB -or @($toolProbe.probes).Count -lt 1 -or
    [string]::IsNullOrWhiteSpace([string]$report.toolProbeHash) -or [string]$report.toolProbeHash -cne $toolProbeHash) {
    Write-Host 'FAIL web-live acceptance: verified report must contain hash-bound, completed, passing tool-ab-v1/v5 toolProbe evidence' -ForegroundColor Red
    exit 2
}
$candidateManifest = if (Test-Path -LiteralPath ([string]$record.candidatePath) -PathType Container) {
    Join-Path ([string]$record.candidatePath) 'package.json'
} elseif ([string]$record.phase -eq 'promoted' -and (Test-Path -LiteralPath ([string]$record.livePath) -PathType Container)) {
    Join-Path ([string]$record.livePath) 'package.json'
} else {
    $null
}
if ([string]::IsNullOrWhiteSpace([string]$candidateManifest) -or -not (Test-Path -LiteralPath $candidateManifest -PathType Leaf)) {
    Write-Host 'FAIL web-live acceptance: cannot bind candidate version from transaction candidate/live path' -ForegroundColor Red
    exit 2
}
$candidateVersion = [string](Get-Content -LiteralPath $candidateManifest -Raw | ConvertFrom-Json).version
if ([string]::IsNullOrWhiteSpace($candidateVersion)) {
    Write-Host 'FAIL web-live acceptance: transaction candidate package.json has no version' -ForegroundColor Red
    exit 2
}

$supervisor = Join-Path $root 'scripts\Invoke-AutoUpgradeSupervisor.ps1'
if (-not (Test-Path $supervisor)) {
    Write-Host 'FAIL web-live acceptance: supervisor CLI is not implemented' -ForegroundColor Red
    exit 1
}
$runRoot = [string]$dataDir
$dshHome = Split-Path -Parent $runRoot
$txn = [string]$record.txnId
$jobPath = Join-Path $runRoot "queue\$txn\job.json"

function Stop-AcceptanceOwnedSupervisor {
    param([int[]]$OwnedPid, [string]$SupervisorPath, [string]$TxnId, [string]$QueueRoot, [datetime]$StartedAfter)
    foreach ($ownedId in @($OwnedPid | Sort-Object -Unique)) {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId=$ownedId" -ErrorAction SilentlyContinue
        if ($null -eq $process) { continue }
        $command = [string]$process.CommandLine
        $created = if ($null -ne $process.CreationDate) { ([datetime]$process.CreationDate).ToUniversalTime() } else { [datetime]::MaxValue }
        # Identity is PID + exact supervisor/txn/queue command line + creation after
        # this acceptance launch. Never select by port or profile.
        if ($created -ge $StartedAfter.ToUniversalTime().AddSeconds(-2) -and
            $command -match '(?i)Invoke-AutoUpgradeSupervisor\.ps1' -and
            $command.Contains($TxnId) -and $command.Contains($QueueRoot)) {
            $null = Start-Process -FilePath 'taskkill.exe' -ArgumentList @('/PID', [string]$ownedId, '/T', '/F') -NoNewWindow -Wait -PassThru
        }
    }
}

$oldHome = $env:DSH_HOME
$oldProfile = $env:DSH_PROFILE
try {
    $env:DSH_HOME = $dshHome
    $env:DSH_PROFILE = $Profile
    $launchStarted = Get-Date
    $deadline = $launchStarted.AddSeconds($TimeoutSeconds)
    # Supervisor consumes only the existing verified transaction identity. N4 resolves
    # record/payload from durable storage; no CandidatePackageRoot or FixtureProfile.
    # Own the launcher process so even a blocked launcher cannot bypass TimeoutSeconds.
    $stdoutPath = Join-Path $runRoot 'acceptance-supervisor.stdout.log'
    $stderrPath = Join-Path $runRoot 'acceptance-supervisor.stderr.log'
    $launcher = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @(
        '-NoProfile', '-File', $supervisor, '-Start', '-Once', '-Confirm', '-Kind', 'live',
        '-QueueRoot', $runRoot, '-TxnId', $txn, '-Profile', $Profile
    ) -PassThru -NoNewWindow -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    $ownedPids = [System.Collections.Generic.List[int]]::new()
    $ownedPids.Add([int]$launcher.Id)
    while (-not $launcher.HasExited -and (Get-Date) -lt $deadline) {
        if (Test-Path $jobPath) {
            try {
                $runningJob = Get-Content -Raw $jobPath | ConvertFrom-Json
                if ([int]$runningJob.workerPid -gt 0) { $ownedPids.Add([int]$runningJob.workerPid) }
            } catch { }
        }
        Start-Sleep -Milliseconds 250
        $launcher.Refresh()
    }
    if (-not $launcher.HasExited) {
        Stop-AcceptanceOwnedSupervisor -OwnedPid $ownedPids.ToArray() -SupervisorPath $supervisor -TxnId $txn -QueueRoot $runRoot -StartedAfter $launchStarted
        throw "supervisor launcher exceeded the hard $TimeoutSeconds-second acceptance budget"
    }
    if ($launcher.ExitCode -ne 0) { throw "supervisor exited $($launcher.ExitCode)" }
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $jobPath) {
            try {
                $job = Get-Content -Raw $jobPath | ConvertFrom-Json
                if ([int]$job.workerPid -gt 0) { $ownedPids.Add([int]$job.workerPid) }
                if ($job.terminal) { break }
            } catch { }
        }
        Start-Sleep -Milliseconds 500
    }
    if ($null -eq $job -or -not [bool]$job.terminal) {
        Stop-AcceptanceOwnedSupervisor -OwnedPid $ownedPids.ToArray() -SupervisorPath $supervisor -TxnId $txn -QueueRoot $runRoot -StartedAfter $launchStarted
        throw "supervisor job exceeded the hard $TimeoutSeconds-second acceptance budget"
    }
    Assert-True (Test-Path $jobPath) 'T6-R4: real supervisor writes a durable job for the verified transaction'
    $job = Get-Content -Raw $jobPath | ConvertFrom-Json
    Assert-True ([bool]$job.terminal) 'T6-R4: real rollout reaches a terminal state before the budget'
    Assert-True ([string]$job.state -in @('committed', 'committed-degraded')) 'T6-R4: only committed or committed-degraded can pass; attention/rolled-back/failed are red'
    Assert-True ($job.lastStep -and $job.nextAction) 'T6-R4: recovery checkpoint is persisted'
    Assert-True ($null -ne $job.committedEnabledBundles) 'T6-R4: enabled set is persisted'
    Assert-True ($null -ne $job.failedBundles) 'T6-R4: failed set is persisted'

    $committed = @($job.committedEnabledBundles | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    $failed = @($job.failedBundles | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    $overlap = @($committed | Where-Object { $_ -in $failed })
    Assert-Equal 0 $overlap.Count 'T6-R4: committed and failed enabled sets do not overlap'
    if ([string]$job.state -eq 'committed-degraded') {
        Assert-True ($failed.Count -gt 0) 'T6-R4: degraded success names isolated plugins'
    } elseif ([string]$job.state -eq 'committed') {
        Assert-Equal 0 $failed.Count 'T6-R4: plain committed cannot hide failed plugins'
    }

    Assert-Equal $candidateVersion ([string]$job.candidateVersion) 'T6-R4: durable candidateVersion matches the verified transaction candidate'
    Assert-True ($null -ne $job.finalHost) 'T6-R4: finalHost evidence is persisted'
    if ($null -ne $job.finalHost) {
        Assert-Equal $candidateVersion ([string]$job.finalHost.version) 'T6-R4: surviving final host serves the promoted candidate version'
        Assert-True ([int]$job.finalHost.processId -gt 0) 'T6-R4: finalHost identifies its rollout-owned processId'
        if ([int]$job.finalHost.processId -gt 0) {
            Assert-True ($null -ne (Get-Process -Id ([int]$job.finalHost.processId) -ErrorAction SilentlyContinue)) 'T6-R4: final owned host PID remains alive after terminal commit'
        }
        Assert-True ($null -ne $job.finalHost.rpc -and [bool]$job.finalHost.rpc.ok) 'T6-R4: finalHost has successful RPC inventory evidence'
        if ($null -ne $job.finalHost.rpc -and [bool]$job.finalHost.rpc.ok) {
            # committedEnabledBundles is the target rollout set, not platform keep-list.
            # Compare only modules named by committed/failed; unrelated always-on platform
            # modules must not make a valid real-Web run fail.
            $targetNames = @($committed + $failed | Sort-Object -Unique)
            $rpcActive = @($job.finalHost.rpc.entries | Where-Object {
                [bool]$_.enabled -and [string]$_.fiberPhase -eq 'active' -and [string]$_.moduleName -in $targetNames
            } | ForEach-Object { [string]$_.moduleName } | Sort-Object -Unique)
            Assert-Equal ($committed -join ',') ($rpcActive -join ',') 'T6-R4: final RPC active target set exactly matches committedEnabledBundles; platform keep-list is excluded'
        }
    }

    if ($script:Failures.Count -gt 0) {
        Write-Host "FAIL web-live acceptance: $($script:Failures.Count) assertion(s) failed; evidence preserved at $runRoot" -ForegroundColor Red
        $script:Failures | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        exit 1
    }
    Write-Host "PASS web-live acceptance: $($job.state), txn=$txn, candidate=$candidateVersion, evidence=$runRoot, budget=$TimeoutSeconds seconds"
} catch {
    if ($null -ne $ownedPids -and $ownedPids.Count -gt 0) {
        Stop-AcceptanceOwnedSupervisor -OwnedPid $ownedPids.ToArray() -SupervisorPath $supervisor -TxnId $txn -QueueRoot $runRoot -StartedAfter $launchStarted
    }
    throw
} finally {
    $env:DSH_HOME = $oldHome
    $env:DSH_PROFILE = $oldProfile
    # Evidence and the final owned host survive by default. Cleanup is explicit and
    # never kills by port/profile; the supervisor owns its recorded host PID.
    if ($CleanupRunRoot) {
        Remove-Item -LiteralPath $runRoot -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Write-Host "web-live acceptance evidence preserved: $runRoot"
    }
}
