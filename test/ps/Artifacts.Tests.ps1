# Artifact tests: snapshot, integrity, report, entry file (dependency-free harness).
# Run: pwsh -File test/ps/Artifacts.Tests.ps1

$ErrorActionPreference = 'Stop'
$script:Failures = [System.Collections.Generic.List[string]]::new()
$script:Assertions = 0

function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    $script:Assertions++
    $e = if ($null -eq $Expected) { '<null>' } else { [string]$Expected }
    $a = if ($null -eq $Actual) { '<null>' } else { [string]$Actual }
    if ($e -cne $a) { $script:Failures.Add("$Name`n  expected: $e`n  actual  : $a") }
}
function Assert-True {
    param([bool]$Condition, [string]$Name)
    $script:Assertions++
    if (-not $Condition) { $script:Failures.Add($Name) }
}
function Assert-Match {
    param([string]$Text, [string]$Pattern, [string]$Name)
    $script:Assertions++
    if ($Text -notmatch $Pattern) { $script:Failures.Add("$Name`n  pattern: $Pattern`n  text   : $($Text.Substring(0, [Math]::Min(200, $Text.Length)))") }
}

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Artifacts.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host "FAIL: artifacts module not found at $modulePath" -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-art-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$profileDir = Join-Path $fixtureHome 'profiles\web'
$snapshotRoot = Join-Path $tmp 'snapshots'
New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
Set-Content -Path (Join-Path $profileDir 'package.json') -Value '{"name":"web-profile","dependencies":{}}' -Encoding utf8
Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value "- insert: []" -Encoding utf8

try {
    # ------------------------------------------------------------ snapshot
    $snap = New-ProfileSnapshot -DshHome $fixtureHome -Profile web -SnapshotRoot $snapshotRoot -Now '2026-10-18T21:00:00+08:00' -DshVersion '0.2.1-rc.2'
    Assert-Match $snap.id '^web\.\d{14}-[0-9a-f]{8}$' 'snapshot: id shape'
    Assert-True (Test-Path (Join-Path $snap.path 'manifest.json')) 'snapshot: manifest written'
    Assert-True (Test-Path (Join-Path (Join-Path $snap.path 'files') 'package.json')) 'snapshot: file copied'
    Assert-Equal 2 $snap.fileCount 'snapshot: file count'

    $manifest = Get-Content (Join-Path $snap.path 'manifest.json') -Raw | ConvertFrom-Json
    Assert-Equal 'web' $manifest.profile 'snapshot: manifest profile'
    Assert-Equal 2 @($manifest.files).Count 'snapshot: manifest entries'
    Assert-True (@($manifest.files | Where-Object { $_.path -eq 'package.json' -and $_.hash -match '^[0-9a-f]{64}$' }).Count -eq 1) 'snapshot: file hash recorded'

    $ok = Test-SnapshotIntegrity -SnapshotDir $snap.path
    Assert-True $ok.ok 'snapshot: integrity ok'
    Assert-Equal 2 $ok.checked 'snapshot: integrity checked count'

    # tamper with a stored file -> integrity must fail
    Add-Content -Path (Join-Path (Join-Path $snap.path 'files') 'package.json') -Value 'tampered' -Encoding utf8
    $bad = Test-SnapshotIntegrity -SnapshotDir $snap.path
    Assert-True (-not $bad.ok) 'snapshot: tamper detected'
    Assert-True ($bad.mismatches.Count -eq 1) 'snapshot: one mismatch reported'

    # ------------------------------------------------------------ report
    $result = [pscustomobject]@{
        generatedAt  = '2026-10-18T21:00:00+08:00'
        dsh          = [pscustomobject]@{ version = '0.2.1-rc.2'; source = 'disk' }
        tooling      = [pscustomobject]@{ git = $false; online = $false }
        evidenceRoot = '$DSH_HOME/auto-upgrade'
        durationMs   = 123
        pending      = @([pscustomobject]@{ item = 'demo'; why = 'unit'; options = @('a', 'b') })
        profiles     = [ordered]@{
            web = [ordered]@{
                gate         = [ordered]@{ dumpDefaultExit = 0; warnings = 0; note = $null }
                snapshot     = [ordered]@{ id = $snap.id; path = $snap.path; files = 2 }
                dependencies = @(
                    [ordered]@{ name = 'p-a'; kind = 'npm'; installed = '1.0.0'; spec = '1.0.0'; gate = 'ok'; decision = 'hold' }
                    [ordered]@{ name = 'p-b'; kind = 'git'; installed = '0.1.0'; spec = 'github:x/y#abc'; gate = 'unknown'; decision = 'hold' }
                )
            }
        }
    }
    $reportPath = Join-Path $tmp 'report.md'
    Write-ScanReport -Result $result -Path $reportPath
    $report = Get-Content $reportPath -Raw
    Assert-Match $report '## 1\. 插件状态' 'report: section 1'
    Assert-Match $report '## 2\. 功能变化' 'report: section 2'
    Assert-Match $report '## 3\. 待决事项' 'report: section 3'
    Assert-Match $report '未声明兼容范围：1 项' 'report: undeclared counted'
    Assert-True ($report -notmatch [regex]::Escape($fixtureHome)) 'report: absolute home path must not leak'
    Assert-Match $report '\$DSH_HOME/auto-upgrade' 'report: placeholder used'

    # ------------------------------------------------------------ entry file
    Set-AutoUpgradeEntryFile -DshHome $fixtureHome -Phase 'IDLE' -Summary 'sum' -ProductionState 'untouched' `
        -RecoveryCommand 'pwsh -File restore.ps1' -Evidence '- journal' -Now '2026-10-18T21:00:00+08:00'
    $entryPath = Join-Path $fixtureHome 'AUTO-UPGRADE-START-HERE.md'
    Assert-True (Test-Path $entryPath) 'entry: written'
    $entry = Get-Content $entryPath -Raw
    Assert-Match $entry '## 1\. 现在到哪一步了' 'entry: question 1'
    Assert-Match $entry '## 2\. 生产面状态' 'entry: question 2'
    Assert-Match $entry '## 3\. 一条恢复命令' 'entry: question 3'
    Assert-Match $entry '## 4\. 证据在哪' 'entry: question 4'
    Assert-True ($entry -notmatch [regex]::Escape($fixtureHome)) 'entry: absolute home path must not leak'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL artifacts: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS artifacts: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
