#Requires -Version 7.4
# N8 runner contract: configurable per-file timeout, isolated streams, tree kill,
# non-zero aggregation, and continuation. The outer process has its own hard deadline.
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$sourceRunner = Join-Path $PSScriptRoot 'Run-All.ps1'
$work = Join-Path ([System.IO.Path]::GetTempPath()) "au-runner-next-$([guid]::NewGuid().ToString('n'))"
$miniRoot = Join-Path $work 'mini'
$captureRoot = Join-Path $work 'captures'
$null = New-Item -ItemType Directory -Force -Path $miniRoot, $captureRoot
$utf8 = [System.Text.UTF8Encoding]::new($false)
$pwshPath = (Get-Command pwsh).Source

function Invoke-RunnerWithOuterDeadline {
    param(
        [Parameter(Mandatory = $true)][string]$RunnerPath,
        [Parameter(Mandatory = $true)][string]$StdoutPath,
        [Parameter(Mandatory = $true)][string]$StderrPath,
        [Parameter(Mandatory = $true)][int]$DeadlineMs
    )
    $argumentLine = (@(
        '-NoProfile',
        '-File',
        (ConvertTo-ProcessArgument $RunnerPath)
    ) -join ' ')
    $process = Start-Process -FilePath $pwshPath -ArgumentList $argumentLine `
        -RedirectStandardOutput $StdoutPath -RedirectStandardError $StderrPath `
        -PassThru -NoNewWindow
    $finished = $process.WaitForExit($DeadlineMs)
    $timedOut = -not $finished
    if ($timedOut) {
        try { $process.Kill($true) } catch { }
        # This wait is also bounded: a broken runner must never hang the outer test.
        $null = $process.WaitForExit(5000)
    }
    $exitCode = if ($process.HasExited) { $process.ExitCode } else { $null }
    return [pscustomobject]@{
        Process  = $process
        TimedOut = $timedOut
        ExitCode = $exitCode
        Stdout   = if (Test-Path -LiteralPath $StdoutPath) { [System.IO.File]::ReadAllText($StdoutPath) } else { '' }
        Stderr   = if (Test-Path -LiteralPath $StderrPath) { [System.IO.File]::ReadAllText($StderrPath) } else { '' }
    }
}

function Stop-ProcessTreeFromFile {
    param([string]$PidPath)
    if (-not (Test-Path -LiteralPath $PidPath)) { return }
    $pidText = [System.IO.File]::ReadAllText($PidPath).Trim()
    $fixturePid = 0
    if (-not [int]::TryParse($pidText, [ref]$fixturePid)) { return }
    try {
        $process = Get-Process -Id $fixturePid -ErrorAction Stop
        if (-not $process.HasExited) { $process.Kill($true) }
    } catch { }
}

function Test-ProcessTreeFromFileGone {
    param([string]$PidPath)
    if (-not (Test-Path -LiteralPath $PidPath)) { return $false }
    $fixturePid = 0
    if (-not [int]::TryParse([System.IO.File]::ReadAllText($PidPath).Trim(), [ref]$fixturePid)) { return $false }
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    do {
        $process = Get-Process -Id $fixturePid -ErrorAction SilentlyContinue
        if ($null -eq $process) { return $true }
        try { if ($process.HasExited) { return $true } } catch { return $true }
        Start-Sleep -Milliseconds 50
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}

function Get-IndependentCapture {
    param(
        [Parameter(Mandatory = $true)][string]$CaptureDirectory,
        [Parameter(Mandatory = $true)][string]$TestName,
        [Parameter(Mandatory = $true)][ValidateSet('stdout', 'stderr')][string]$Stream
    )
    if (-not (Test-Path -LiteralPath $CaptureDirectory)) { return $null }
    $escaped = [regex]::Escape($TestName)
    $files = @(Get-ChildItem -LiteralPath $CaptureDirectory -Recurse -File | Where-Object {
        $_.Name -match $escaped -and $_.Name -match "(?i)$Stream"
    })
    Assert-Equal 1 $files.Count "runner-capture: $TestName has exactly one independent $Stream artifact"
    if ($files.Count -ne 1) { return $null }
    return [System.IO.File]::ReadAllText($files[0].FullName)
}

$oldTimeout = $env:AUTO_UPGRADE_TEST_TIMEOUT_SECONDS
$oldCapture = $env:AUTO_UPGRADE_TEST_CAPTURE_DIR
$oldFixture = $env:RUNNER_NEXT_FIXTURE_DIR
$run = $null
$hangParentPid = Join-Path $work 'hang-parent.pid'
$hangChildPid = Join-Path $work 'hang-child.pid'
try {
    $miniRunner = Join-Path $miniRoot 'Run-All.ps1'
    Copy-Item -LiteralPath $sourceRunner -Destination $miniRunner

    $hangChild = Join-Path $work 'Hang-Child.ps1'
    [System.IO.File]::WriteAllText($hangChild, @'
param([Parameter(Mandatory = $true)][string]$PidFile)
[System.IO.File]::WriteAllText($PidFile, [string]$PID)
[Console]::Out.WriteLine('HANG-DESCENDANT-READY')
[Console]::Out.Flush()
while ($true) { Start-Sleep -Seconds 30 }
'@, $utf8)

    $hangFixture = Join-Path $miniRoot '01-Hang.Tests.ps1'
    [System.IO.File]::WriteAllText($hangFixture, @'
[Console]::Out.WriteLine('HANG-FIXTURE-STDOUT')
[Console]::Error.WriteLine('HANG-FIXTURE-STDERR')
[Console]::Out.Flush()
[Console]::Error.Flush()
[System.IO.File]::WriteAllText((Join-Path $env:RUNNER_NEXT_FIXTURE_DIR 'hang-parent.pid'), [string]$PID)
& pwsh -NoProfile -File (Join-Path $env:RUNNER_NEXT_FIXTURE_DIR 'Hang-Child.ps1') `
    -PidFile (Join-Path $env:RUNNER_NEXT_FIXTURE_DIR 'hang-child.pid')
exit $LASTEXITCODE
'@, $utf8)

    $passFixture = Join-Path $miniRoot '02-Pass.Tests.ps1'
    [System.IO.File]::WriteAllText($passFixture, @'
[Console]::Out.WriteLine('PASS-FIXTURE-STDOUT')
[Console]::Error.WriteLine('PASS-FIXTURE-STDERR')
[System.IO.File]::WriteAllText((Join-Path $env:RUNNER_NEXT_FIXTURE_DIR 'pass-continued.txt'), 'continued')
exit 0
'@, $utf8)

    # Environment configuration works with the unmodified legacy runner too: it simply
    # ignores these values, reaches the outer deadline, and produces a valid red result.
    $env:AUTO_UPGRADE_TEST_TIMEOUT_SECONDS = '3'
    $env:AUTO_UPGRADE_TEST_CAPTURE_DIR = $captureRoot
    $env:RUNNER_NEXT_FIXTURE_DIR = $work
    $runnerStdout = Join-Path $work 'runner.stdout.txt'
    $runnerStderr = Join-Path $work 'runner.stderr.txt'
    $run = Invoke-RunnerWithOuterDeadline -RunnerPath $miniRunner `
        -StdoutPath $runnerStdout -StderrPath $runnerStderr -DeadlineMs 15000

    Assert-True (-not $run.TimedOut) 'runner-deadline: the mini runner finishes before the outer hard deadline instead of hanging on 01-Hang.Tests.ps1'
    Assert-True ((-not $run.TimedOut) -and $null -ne $run.ExitCode -and $run.ExitCode -ne 0) 'runner-summary: a timed-out test file makes the aggregate exit non-zero'
    $summary = "$($run.Stdout)`n$($run.Stderr)"
    Assert-Match $summary '(?i)time(?:d[ -]?out|out)' 'runner-summary: aggregate output identifies the timeout'
    Assert-Match $summary '(?i)FAIL' 'runner-summary: aggregate output reports failure'
    Assert-File (Join-Path $work 'pass-continued.txt') 'continued' 'runner-continuation: 02-Pass.Tests.ps1 still runs after 01-Hang.Tests.ps1 times out'

    Assert-True (Test-Path -LiteralPath $hangChildPid) 'runner-fixture: the hanging fixture started a real descendant process'
    Assert-True (Test-ProcessTreeFromFileGone -PidPath $hangChildPid) 'runner-tree: timeout kills the hanging descendant, not only the immediate pwsh process'
    Assert-True (Test-ProcessTreeFromFileGone -PidPath $hangParentPid) 'runner-tree: the timed-out test process itself is gone'

    $hangStdout = Get-IndependentCapture -CaptureDirectory $captureRoot -TestName '01-Hang.Tests' -Stream stdout
    $hangStderr = Get-IndependentCapture -CaptureDirectory $captureRoot -TestName '01-Hang.Tests' -Stream stderr
    $passStdout = Get-IndependentCapture -CaptureDirectory $captureRoot -TestName '02-Pass.Tests' -Stream stdout
    $passStderr = Get-IndependentCapture -CaptureDirectory $captureRoot -TestName '02-Pass.Tests' -Stream stderr
    Assert-Match ([string]$hangStdout) 'HANG-FIXTURE-STDOUT' 'runner-stdout: hanging test stdout is retained independently'
    Assert-True ([string]$hangStdout -notmatch 'HANG-FIXTURE-STDERR') 'runner-stdout: stderr is not merged into the hanging test stdout artifact'
    Assert-Match ([string]$hangStderr) 'HANG-FIXTURE-STDERR' 'runner-stderr: hanging test stderr is retained independently'
    Assert-True ([string]$hangStderr -notmatch 'HANG-FIXTURE-STDOUT') 'runner-stderr: stdout is not merged into the hanging test stderr artifact'
    Assert-Match ([string]$passStdout) 'PASS-FIXTURE-STDOUT' 'runner-stdout: the later passing test has its own stdout capture'
    Assert-Match ([string]$passStderr) 'PASS-FIXTURE-STDERR' 'runner-stderr: the later passing test has its own stderr capture'
} catch {
    $script:Failures.Add("runner fixture aborted: $($_.Exception.Message)`n$($_.ScriptStackTrace)")
} finally {
    Stop-ProcessTreeFromFile -PidPath $hangChildPid
    Stop-ProcessTreeFromFile -PidPath $hangParentPid
    if ($null -ne $run -and $null -ne $run.Process) {
        try { if (-not $run.Process.HasExited) { $run.Process.Kill($true) } } catch { }
        $run.Process.Dispose()
    }
    $env:AUTO_UPGRADE_TEST_TIMEOUT_SECONDS = $oldTimeout
    $env:AUTO_UPGRADE_TEST_CAPTURE_DIR = $oldCapture
    $env:RUNNER_NEXT_FIXTURE_DIR = $oldFixture
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL runner-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS runner-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
