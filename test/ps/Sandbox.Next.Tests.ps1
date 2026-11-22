# N9 daemon health: every required bundle needs a live, identity-bound current instance.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Sandbox.psm1') -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-sandbox-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$current = Get-Process -Id $PID
$startTime = $current.StartTime.ToUniversalTime().ToString('o')
$executable = $current.Path

function Write-Instance {
    param([string]$Bundle, [string]$Name, [hashtable]$Record)
    $dir = Join-Path (Join-Path $tmp $Bundle) 'instances'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -LiteralPath (Join-Path $dir "$Name.json") -Encoding utf8 -Value ($Record | ConvertTo-Json -Depth 8 -Compress)
}

try {
    $valid = @{
        instanceId = 'valid'; pid = $PID; port = 0
        processStartTimeUtc = $startTime; executable = $executable
    }
    Write-Instance -Bundle 'billion-context' -Name 'valid' -Record $valid
    $healthy = Get-AutoUpgradeSandboxDaemonHealth -StateRoot $tmp -BundleNames @('billion-context')
    Assert-True ([bool]$healthy.ok) "daemon-identity-positive: matching pid/start/executable passes ($($healthy.reason))"

    # A live PID alone is insufficient: a reused PID with another creation time must not
    # be accepted as the daemon that originally wrote the registry record.
    Write-Instance -Bundle 'billion-context' -Name 'valid' -Record (@{
        instanceId = 'stale'; pid = $PID; port = 0
        processStartTimeUtc = '2000-01-01T00:00:00.0000000Z'; executable = $executable
    })
    $reused = Get-AutoUpgradeSandboxDaemonHealth -StateRoot $tmp -BundleNames @('billion-context')
    Assert-True (-not [bool]$reused.ok) 'daemon-pid-reuse: equal PID with a different start time is rejected'
    Assert-Equal 'DAEMON_IDENTITY_MISMATCH' ([string]$reused.reasonCode) 'daemon-pid-reuse: stable reason code'

    # One healthy bundle must not hide another required bundle with no current instance.
    Write-Instance -Bundle 'billion-context' -Name 'valid' -Record $valid
    $partial = Get-AutoUpgradeSandboxDaemonHealth -StateRoot $tmp -BundleNames @('billion-context', 'dingtalk')
    Assert-True (-not [bool]$partial.ok) 'daemon-all-required: healthy A cannot mask missing B'
    Assert-Match ([string]$partial.reason) 'dingtalk' 'daemon-all-required: the missing required bundle is named'
    Assert-Equal 'DAEMON_NOT_HEALTHY' ([string]$partial.reasonCode) 'daemon-all-required: stable aggregate failure reason'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL sandbox-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS sandbox-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
