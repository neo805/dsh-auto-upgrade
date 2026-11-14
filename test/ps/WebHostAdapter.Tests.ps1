# T6-R4: the real Web adapter must not mistake its own supervisor for a host,
# and its commit/rollback pair must preserve the live patch bytes.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.WebHostAdapter.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host 'FAIL web-host-adapter: AutoUpgrade.WebHostAdapter.psm1 is missing' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

$config = @'
- id: base-entry
  name: '@deepseek-ai/dsh-base'
- id: alpha-entry
  name: 'alpha-plugin'
- id: beta-entry
  name: 'beta-plugin'
- id: web-entry
  name: '@deepseek-ai/dsh-web-app'
'@
$bundles = @('@deepseek-ai/dsh-base', 'alpha-plugin', 'beta-plugin', '@deepseek-ai/dsh-web-app')
$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-web-adapter-' + [guid]::NewGuid().ToString('N'))
$profile = Join-Path $temp 'source'
New-Item -ItemType Directory -Force -Path $profile | Out-Null
try {
    [System.IO.File]::WriteAllText((Join-Path $profile 'cordis.patch.yml'), "[]`n", [System.Text.UTF8Encoding]::new($false))
    $fake = @(
        [pscustomobject]@{ ProcessId = 101; CommandLine = 'pwsh.exe -File C:\repo\Invoke-AutoUpgradeSupervisor.ps1 -Profile webaccept -TxnId x' },
        [pscustomobject]@{ ProcessId = 102; CommandLine = 'node.exe C:\dsh\lib\bin.js --profile webaccept --port 3080 --no-open' },
        [pscustomobject]@{ ProcessId = 103; CommandLine = 'node.exe C:\dsh\lib\bin.js --profile web --port 3081 --no-open' }
    )
    $detected = @(Get-WebHostAdapterProcesses -Profile webaccept -Processes $fake)
    Assert-Equal 1 $detected.Count 'R4: only a real dsh host matches the profile'
    Assert-Equal 102 $detected[0].ProcessId 'R4: supervisor/controller commands are excluded'

    $adapter = New-AutoUpgradeWebHostAdapter -DshCommand 'dsh.cmd' -DshHome $temp -Profile webaccept `
        -ProfilePath $profile -ConfigText $config -Bundles $bundles -TimeoutSeconds 10
    $commit = & $adapter.CommitEnabledSet @{ enabledBundles = @('alpha-plugin') }
    Assert-True ([bool]$commit.ok) 'R4: commit reports success'
    $patch = Get-Content -LiteralPath (Join-Path $temp 'profiles\webaccept\cordis.patch.yml') -Raw
    Assert-True ($patch.Contains("- id: 'beta-entry'")) 'R4: unverified bundle is disabled in live profile'
    Assert-True (-not ($patch -split "`r?`n" | Where-Object { $_.Trim() -eq '[]' })) 'R4: committed patch is a valid sequence'

    $null = & $adapter.RollbackCore @{ phase = 'test' }
    $restored = Get-Content -LiteralPath (Join-Path $temp 'profiles\webaccept\cordis.patch.yml') -Raw
    Assert-Equal "[]`n" $restored 'R4: rollback restores the exact previous bytes'
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL web-host-adapter: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS web-host-adapter: $($script:Assertions) assertions"
