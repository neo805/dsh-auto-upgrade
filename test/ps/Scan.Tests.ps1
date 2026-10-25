# Scan integration tests: shared dump gate, explicit home, and timeout.
# Run: pwsh -File test/ps/Scan.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

function Invoke-Scan {
    param([string[]]$Arguments)
    $output = & pwsh -NoProfile -File @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ code = $LASTEXITCODE; text = $output; json = ($output.Trim() -split "`n" | Select-Object -Last 1) } }

$root = Join-Path $PSScriptRoot '..\..'
$scan = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-scan-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$profileDir = Join-Path $fixtureHome 'profiles\demo'
$recordedHome = Join-Path $tmp 'dump-home.txt'
New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
$manifest = '{"name":"demo","dependencies":{"bad-range":"1.0.0","undeclared":"1.0.0","missing-peer":"1.0.0"}}'
Set-Content -Path (Join-Path $profileDir 'package.json') -Value $manifest -Encoding utf8
Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
foreach ($pkg in @('bad-range', 'undeclared', 'missing-peer')) {
    $pkgDir = Join-Path $profileDir "node_modules\$pkg"
    New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
    $packageJson = if ($pkg -eq 'bad-range') {
        '{"name":"bad-range","version":"1.0.0","engines":{"dsh":"not-a-range"}}'
    } elseif ($pkg -eq 'missing-peer') {
        '{"name":"missing-peer","version":"1.0.0","peerDependencies":{"@deepseek-ai/dsh-does-not-exist":"*"}}'
    } else {
        '{"name":"undeclared","version":"1.0.0"}'
    }
    Set-Content -Path (Join-Path $pkgDir 'package.json') -Value $packageJson -Encoding utf8
}
Import-Module $coreModule -Force

$savedRecord = $env:FAKE_DUMP_RECORD_HOME
$savedMode = $env:FAKE_DUMP_MODE
try {
    $env:FAKE_DUMP_RECORD_HOME = $recordedHome
    Remove-Item Env:FAKE_DUMP_MODE -ErrorAction SilentlyContinue

    $run = Invoke-Scan @($scan, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '5000')
    Assert-Equal 0 $run.code 'scan: exit 0'
    $json = $run.json | ConvertFrom-Json
    Assert-True $json.ok 'scan: ok'
    $reportJsonPath = [System.IO.Path]::ChangeExtension($json.report, '.json')
    $report = Get-Content -LiteralPath $reportJsonPath -Raw | ConvertFrom-Json
    Assert-Equal 0 $report.profiles.demo.gate.exitCode 'scan: dump exit recorded'
    Assert-True $report.gatesOk 'scan: gate health is reported separately from completion'
    $deps = @($report.profiles.demo.dependencies)
    $badRange = $deps | Where-Object { $_.name -eq 'bad-range' }
    $undeclared = $deps | Where-Object { $_.name -eq 'undeclared' }
    $missingPeer = $deps | Where-Object { $_.name -eq 'missing-peer' }
    Assert-Equal 'invalid-range' $badRange.unknownKind 'scan: malformed range is classified as invalid-range'
    Assert-Equal 'pending' $badRange.decision 'scan: malformed range needs evidence'
    Assert-Equal 'no-declaration' $undeclared.unknownKind 'scan: missing declaration is classified separately'
    Assert-Equal 'hold' $undeclared.decision 'scan: undeclared stays hold'
    Assert-Equal 'peer-unresolved' $missingPeer.unknownKind 'scan: missing peer is classified as peer-unresolved'
    Assert-Equal 'pending' $missingPeer.decision 'scan: unresolved peer needs evidence'
    Assert-True (@($report.pending | Where-Object { $_.reasonKind -eq 'invalid-range' }).Count -eq 1) 'scan: invalid range enters pending'
    Assert-True (@($report.pending | Where-Object { $_.reasonKind -eq 'peer-unresolved' }).Count -eq 1) 'scan: unresolved peer enters pending'
    Assert-True (@($report.pending | Where-Object { $_.item -like '*undeclared' }).Count -eq 0) 'scan: undeclared alone is not queued'
    Assert-True (Test-Path -LiteralPath $recordedHome) 'scan: dump gate recorded DSH_HOME'
    $observedHome = if (Test-Path -LiteralPath $recordedHome) { (Get-Content -LiteralPath $recordedHome -Raw).Trim() } else { $null }
    Assert-Equal ([System.IO.Path]::GetFullPath($fixtureHome)) ([System.IO.Path]::GetFullPath($observedHome)) 'scan: dump gate uses explicit home'

    $env:FAKE_DUMP_MODE = 'hang'
    $started = Get-Date
    $slow = Invoke-Scan @($scan, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '1200')
    $elapsed = ((Get-Date) - $started).TotalSeconds
    Assert-Equal 0 $slow.code 'scan: timeout still produces a report'
    $slowSummary = $slow.json | ConvertFrom-Json
    $slowReportPath = [System.IO.Path]::ChangeExtension($slowSummary.report, '.json')
    $slowJson = Get-Content -LiteralPath $slowReportPath -Raw | ConvertFrom-Json
    Assert-True ($null -eq $slowJson.profiles.demo.gate.exitCode) 'scan: timeout has no exit code'
    Assert-True $slowJson.profiles.demo.gate.timedOut 'scan: timeout flag recorded'
    Assert-Match $slowJson.profiles.demo.gate.note 'timed out' 'scan: timeout reported'
    Assert-True ($slowJson.profiles.demo.gate.durationMs -gt 0) 'scan: gate duration is preserved'
    Assert-True ($elapsed -lt 10) "scan: timeout respected ($([math]::Round($elapsed, 1)) s)"

    $lockPath = Join-Path $fixtureHome 'auto-upgrade\locks\upgrade.lock'
    $lock = Enter-AutoUpgradeLock -Path $lockPath
    try {
        $blocked = Invoke-Scan @($scan, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
        $blockedj = $blocked.json | ConvertFrom-Json
        Assert-Equal 3 $blocked.code 'scan: busy lock uses the needs-human exit code'
        Assert-True (-not $blockedj.ok) 'scan: busy lock is not ok=true'
        Assert-Equal 'locked' $blockedj.status 'scan: busy lock is structured'
    } finally {
        Exit-AutoUpgradeLock -Lock $lock
    }
} finally {
    $env:FAKE_DUMP_RECORD_HOME = $savedRecord
    $env:FAKE_DUMP_MODE = $savedMode
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL scan: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS scan: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
