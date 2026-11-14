# T6-R1/R4: detached worker survives the launcher; no Desktop or ambient host is touched.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$cli = Join-Path $PSScriptRoot '..\..\scripts\Invoke-AutoUpgradeSupervisor.ps1'
if (-not (Test-Path $cli)) {
    Write-Host 'FAIL [T6-R1/process] Invoke-AutoUpgradeSupervisor.ps1 is missing' -ForegroundColor Red
    exit 1
}
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-supervisor-process-' + [guid]::NewGuid().ToString('n'))
$autoRoot = Join-Path $tmp 'auto-upgrade'
$queue = Join-Path $autoRoot 'queue'
$dshHome = Join-Path $tmp 'home'
$txn = 'process-' + [guid]::NewGuid().ToString('n')
$workerPid = 0
try {
    New-Item -ItemType Directory -Force -Path $autoRoot, $dshHome | Out-Null
    $args = @(
        '-NoProfile', '-File', $cli,
        '-Start', '-Once', '-Confirm',
        '-QueueRoot', $autoRoot, '-TxnId', $txn, '-Profile', 'webaccept',
        '-DshHome', $dshHome, '-WorkerId', 'fixture-launcher',
        '-Kind', 'noop', '-FixtureMode', 'heartbeat'
    )
    # The launcher is a separate process. -Start must return after detaching the worker.
    $launcher = Start-Process -FilePath 'pwsh' -ArgumentList $args -PassThru -Wait -WindowStyle Hidden
    Assert-Equal 0 $launcher.ExitCode 'T6-R1: supervisor launcher exits successfully'
    $jobPath = Join-Path $queue "$txn\job.json"
    Assert-True (Test-Path $jobPath) 'T6-R1: detached worker creates its durable job'
    $job = Get-Content -Raw $jobPath | ConvertFrom-Json
    $workerPid = [int]$job.workerPid
    Assert-True ($workerPid -gt 0) 'T6-R1: job records the worker PID'
    # WMI can lag process creation under a loaded serial suite. Wait for the
    # detached worker to become visible before asserting liveness.
    $processDeadline = (Get-Date).AddSeconds(10)
    $process = $null
    while ((Get-Date) -lt $processDeadline) {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId=$workerPid" -ErrorAction SilentlyContinue
        if ($null -ne $process) { break }
        Start-Sleep -Milliseconds 100
    }
    Assert-True ($null -ne $process) 'T6-R1: worker remains alive after launcher exit'
    if ($process) {
        Assert-Match $process.CommandLine 'Invoke-AutoUpgradeSupervisor|AutoUpgrade.Supervisor' 'T6-R1: live PID is the supervisor, not an arbitrary process'
        Assert-Match $process.CommandLine $txn 'T6-R1: worker command line is bound to the transaction'
    }
    $firstHeartbeat = [datetime]$job.heartbeat
    $firstRevision = [int]$job.revision
    $deadline = (Get-Date).AddSeconds(15)
    $advanced = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
        $current = Get-Content -Raw $jobPath | ConvertFrom-Json
        if (([datetime]$current.heartbeat -gt $firstHeartbeat) -and ([int]$current.revision -ge $firstRevision)) {
            $advanced = $true
            break
        }
    }
    Assert-True $advanced 'T6-R1: heartbeat advances without the model or old host process'
    Assert-True ($current.terminal -ne $true -or $current.state -eq 'noop-complete') 'T6-R1: fixture worker has an explicit state'
} finally {
    if ($workerPid -gt 0) {
        $owned = Get-CimInstance Win32_Process -Filter "ProcessId=$workerPid" -ErrorAction SilentlyContinue
        if ($owned -and $owned.CommandLine -match [regex]::Escape($txn)) {
            Stop-Process -Id $workerPid -Force -ErrorAction SilentlyContinue
        }
    }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL supervisor-process: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS supervisor-process: $($script:Assertions) assertions"
