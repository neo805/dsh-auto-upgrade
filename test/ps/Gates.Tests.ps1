# Gate tests (dump-default + boot) against a deterministic stub dsh.
# Run: pwsh -File test/ps/Gates.Tests.ps1

$ErrorActionPreference = 'Stop'
$script:Failures = [System.Collections.Generic.List[string]]::new()
$script:Assertions = 0

function Assert-Equal { param($Expected, $Actual, [string]$Name)
    $script:Assertions++
    $e = if ($null -eq $Expected) { '<null>' } else { [string]$Expected }
    $a = if ($null -eq $Actual) { '<null>' } else { [string]$Actual }
    if ($e -cne $a) { $script:Failures.Add("$Name`n  expected: $e`n  actual  : $a") } }
function Assert-True { param([bool]$Condition, [string]$Name)
    $script:Assertions++
    if (-not $Condition) { $script:Failures.Add($Name) } }
function Assert-Match { param([string]$Text, [string]$Pattern, [string]$Name)
    $script:Assertions++
    if ("$Text" -notmatch $Pattern) { $script:Failures.Add("$Name`n  pattern: $Pattern`n  text: $Text") } }

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Gates.psm1'
if (-not (Test-Path $modulePath)) { Write-Host "FAIL: gates module not found" -ForegroundColor Red; exit 1 }
Import-Module $modulePath -Force

$stub = Join-Path $PSScriptRoot '..\fixtures\fake-dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-gate-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

function With-Env {
    param([hashtable]$Set, [scriptblock]$Body)
    $saved = @{}
    foreach ($k in $Set.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, [string]$Set[$k]) }
    try { & $Body } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    }
}

try {
    # ------------------------------------------------------------ dump gate
    $ok = Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp
    Assert-True $ok.ok 'dump: ok on exit 0'
    Assert-Equal 0 $ok.exitCode 'dump: exit recorded'
    Assert-Equal 0 $ok.warnings 'dump: no warnings'

    $warn = With-Env @{ FAKE_DUMP_WARN = '1' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-Equal 1 $warn.warnings 'dump: warning counted'
    Assert-True $warn.ok 'dump: warnings do not fail the gate'

    $bad = With-Env @{ FAKE_DUMP_EXIT = '3' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-True (-not $bad.ok) 'dump: exit 3 fails'
    Assert-Match $bad.error 'exited with 3' 'dump: error names the code'

    $slow = With-Env @{ FAKE_DUMP_MODE = 'hang' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 1500 }
    Assert-True (-not $slow.ok) 'dump: hang fails'
    Assert-Match $slow.error 'timed out' 'dump: timeout reported'

    # ------------------------------------------------------------ boot gate
    $boot = Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000
    Assert-True $boot.ok "boot: ok ($($boot.error))"
    Assert-Equal 200 $boot.status 'boot: probe status'
    Assert-True $boot.marker 'boot: marker found'
    Assert-Match $boot.url '^http://127\.0\.0\.1:\d+$' 'boot: url parsed'

    $hung = With-Env @{ FAKE_BOOT_MODE = 'hang' } { Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 1500 }
    Assert-True (-not $hung.ok) 'boot: hang fails'
    Assert-Match $hung.error 'did not print' 'boot: timeout reported'
    Assert-True ($hung.durationMs -lt 20000) "boot: timeout respected ($($hung.durationMs) ms)"

    # ------------------------------------------------------------ npm shim resolution
    # On this machine `Get-Command dsh` resolves to dsh.ps1. Start-Process cannot launch a
    # .ps1 ("not a valid Win32 application"), so the gate must prefer the sibling dsh.cmd.
    $shimDir = Join-Path $tmp 'shim'
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
    Set-Content -Path (Join-Path $shimDir 'dsh.ps1') -Value 'exit 9' -Encoding utf8
    $stubPs1 = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\fake-dsh.ps1')).Path
    Set-Content -Path (Join-Path $shimDir 'dsh.cmd') -Value "@echo off`r`npwsh -NoProfile -File `"$stubPs1`" %*" -Encoding ascii
    $savedPath = $env:PATH
    $env:PATH = "$shimDir;$savedPath"
    try {
        $viaPath = Invoke-DumpGate -Profile demo -DshHome $tmp
        Assert-True $viaPath.ok 'shim: gate falls back to dsh.cmd beside dsh.ps1'
        Assert-Equal 0 $viaPath.exitCode 'shim: stub exit code'
    } finally {
        $env:PATH = $savedPath
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL gates: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS gates: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
