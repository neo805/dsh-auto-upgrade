# Run every PowerShell test file and aggregate the result.
# Run: pwsh -File test/ps/Run-All.ps1

$ErrorActionPreference = 'Stop'
$files = Get-ChildItem -Path $PSScriptRoot -Filter '*.Tests.ps1' | Sort-Object Name
if ($files.Count -eq 0) {
    Write-Host 'FAIL: no *.Tests.ps1 found' -ForegroundColor Red
    exit 1
}

$failed = 0
foreach ($file in $files) {
    Write-Host "=== $($file.Name) ==="
    & pwsh -NoProfile -File $file.FullName
    if ($LASTEXITCODE -ne 0) {
        $failed++
        Write-Host "  -> failed" -ForegroundColor Red
    }
}

if ($failed -gt 0) {
    Write-Host "FAIL: $failed test file(s) failed" -ForegroundColor Red
    exit 1
}
Write-Host "PASS: $($files.Count) test file(s)" -ForegroundColor Green
exit 0
