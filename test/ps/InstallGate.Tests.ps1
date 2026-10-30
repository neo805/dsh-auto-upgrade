# Candidate install result contracts: incomplete capture or cleanup must never reach verified/rehearsed.
# Run: pwsh -File test/ps/InstallGate.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$sourceScripts = Join-Path $root 'scripts'
$verifyScript = Join-Path $sourceScripts 'Invoke-AutoUpgradeVerify.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$fakePnpm = Join-Path $PSScriptRoot '..\fixtures\fake-pnpm-success.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-installgate-' + [guid]::NewGuid().ToString('n'))

function New-InstallHome {
    param([string]$Name)
    $homeDir = Join-Path $tmp $Name
    $profile = Join-Path $homeDir 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $profile | Out-Null
    Set-Content -LiteralPath (Join-Path $profile 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $profile 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    return $homeDir
}

function Get-InstallRecord {
    param([string]$HomeDir, $Json)
    return (Get-Content -LiteralPath (Join-Path $HomeDir "auto-upgrade\tx\$($Json.txnId).json") -Raw | ConvertFrom-Json)
}

try {
    # ------------------------------------------------------------ capture failure wins over exit 0
    $captureHome = New-InstallHome -Name 'capture-home'
    $env:FAKE_PNPM_OVERLONG_LINE = '1'
    try {
        $captureRun = Invoke-Script @($verifyScript, '-DshHome', $captureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-PnpmCommand', $fakePnpm, '-DshCommand', $stub, '-NoBoot')
    } finally {
        Remove-Item Env:FAKE_PNPM_OVERLONG_LINE -ErrorAction SilentlyContinue
    }
    $captureJson = $captureRun.json | ConvertFrom-Json
    Assert-Equal 2 $captureRun.code 'install-capture: overlong output exits as a failed candidate'
    Assert-Equal $false ([bool]$captureJson.ok) 'install-capture: result is not ok'
    Assert-Equal 'failed' ([string]$captureJson.phase) 'install-capture: transaction is failed'
    Assert-Match ([string]$captureJson.error) 'capture|install' 'install-capture: capture failure is named'
    $captureRecord = Get-InstallRecord -HomeDir $captureHome -Json $captureJson
    Assert-Equal 'failed' ([string]$captureRecord.phase) 'install-capture: persisted phase is failed'
    Assert-True (-not [bool]$captureRecord.readyToPromote) 'install-capture: candidate is not promotable'

    # ------------------------------------------------------------ cleanup timeout is also an install failure
    $injected = Join-Path $tmp 'injected-cleanup'
    Copy-Item -LiteralPath $sourceScripts -Destination $injected -Recurse
    $injectedVerify = Join-Path $injected 'Invoke-AutoUpgradeVerify.ps1'
    $verifyText = [System.IO.File]::ReadAllText($injectedVerify)
    $anchor = '        $installOutput = ([string]$installRun.stdout + "`n" + [string]$installRun.stderr).Trim()'
    if (-not $verifyText.Contains($anchor)) { throw 'cleanup injection anchor not found' }
    $verifyText = $verifyText.Replace($anchor, "        `$installRun.cleanupTimedOut = `$true`n$anchor")
    [System.IO.File]::WriteAllText($injectedVerify, $verifyText)
    $cleanupHome = New-InstallHome -Name 'cleanup-home'
    $cleanupRun = Invoke-Script @($injectedVerify, '-DshHome', $cleanupHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-PnpmCommand', $fakePnpm, '-DshCommand', $stub, '-NoBoot')
    $cleanupJson = $cleanupRun.json | ConvertFrom-Json
    Assert-Equal 2 $cleanupRun.code 'install-cleanup: unclean pipe teardown exits as a failed candidate'
    Assert-Equal 'failed' ([string]$cleanupJson.phase) 'install-cleanup: transaction is failed'
    Assert-Match ([string]$cleanupJson.error) 'cleanup|install' 'install-cleanup: teardown failure is named'
    $cleanupRecord = Get-InstallRecord -HomeDir $cleanupHome -Json $cleanupJson
    Assert-Equal 'failed' ([string]$cleanupRecord.phase) 'install-cleanup: persisted phase is failed'
    Assert-True (-not [bool]$cleanupRecord.readyToPromote) 'install-cleanup: candidate is not promotable'
} finally {
    Remove-Item Env:FAKE_PNPM_OVERLONG_LINE -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL install-gate: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS install-gate: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
