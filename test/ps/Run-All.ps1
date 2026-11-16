# Run every PowerShell test file and aggregate the result.
# Run: pwsh -File test/ps/Run-All.ps1

$ErrorActionPreference = 'Stop'
$files = Get-ChildItem -Path $PSScriptRoot -Filter '*.Tests.ps1' | Sort-Object Name
if ($files.Count -eq 0) {
    Write-Host 'FAIL: no *.Tests.ps1 found' -ForegroundColor Red
    exit 1
}

$timeoutSeconds = 1800
if ($env:AUTO_UPGRADE_TEST_TIMEOUT_SECONDS -and
    [int]::TryParse($env:AUTO_UPGRADE_TEST_TIMEOUT_SECONDS, [ref]$timeoutSeconds) -and
    $timeoutSeconds -gt 0) {
    # Keep the parsed value; invalid or non-positive settings fall back to 1800.
} else {
    $timeoutSeconds = 1800
}
$timeoutMs = $timeoutSeconds * 1000

$captureRoot = $env:AUTO_UPGRADE_TEST_CAPTURE_DIR
if ([string]::IsNullOrWhiteSpace($captureRoot)) {
    $captureRoot = Join-Path ([System.IO.Path]::GetTempPath()) (
        "dsh-auto-upgrade-tests-$([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfff'))-$PID")
}
$null = New-Item -ItemType Directory -Force -Path $captureRoot
$pwshPath = (Get-Command pwsh).Source
$failed = 0
foreach ($file in $files) {
    Write-Host "=== $($file.Name) ==="
    $testName = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
    $stdoutPath = Join-Path $captureRoot "$testName.stdout.txt"
    $stderrPath = Join-Path $captureRoot "$testName.stderr.txt"
    $process = $null
    try {
        $process = Start-Process -FilePath $pwshPath `
            -ArgumentList "-NoProfile -File `"$($file.FullName)`"" `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath `
            -PassThru -NoNewWindow
        if (-not $process.WaitForExit($timeoutMs)) {
            try { $process.Kill($true) } catch { }
            $null = $process.WaitForExit(5000)
            $failed++
            Write-Host "  -> TIMEOUT after ${timeoutSeconds}s" -ForegroundColor Red
        } elseif ($process.ExitCode -ne 0) {
            $failed++
            Write-Host "  -> failed (exit $($process.ExitCode))" -ForegroundColor Red
        }
    } catch {
        $failed++
        Write-Host "  -> failed to launch: $($_.Exception.Message)" -ForegroundColor Red
    } finally {
        if ($null -ne $process) { $process.Dispose() }
    }
}

if ($failed -gt 0) {
    Write-Host "FAIL: $failed test file(s) failed or timed out" -ForegroundColor Red
    Write-Host "captures: $captureRoot"
    exit 1
}
Write-Host "PASS: $($files.Count) test file(s)" -ForegroundColor Green
exit 0
