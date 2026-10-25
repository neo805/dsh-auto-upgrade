# Artifact tests: snapshot, integrity, report, entry file (dependency-free harness).
# Run: pwsh -File test/ps/Artifacts.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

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
Set-Content -Path (Join-Path $profileDir 'pnpm-lock.yaml') -Value ('x' * (1MB + 1)) -Encoding ascii

try {
    # ------------------------------------------------------------ snapshot
    $snap = New-ProfileSnapshot -DshHome $fixtureHome -Profile web -SnapshotRoot $snapshotRoot -Now '2026-10-18T21:00:00+08:00' -DshVersion '0.2.1-rc.2'
    Assert-Match $snap.id '^web\.\d{14}-[0-9a-f]{8}$' 'snapshot: id shape'
    Assert-True (Test-Path (Join-Path $snap.path 'manifest.json')) 'snapshot: manifest written'
    Assert-True (Test-Path (Join-Path (Join-Path $snap.path 'files') 'package.json')) 'snapshot: file copied'
    Assert-Equal 3 $snap.fileCount 'snapshot: file count includes hash-only files'
    Assert-Equal 2 $snap.storedFileCount 'snapshot: stored file count excludes large files'

    $manifest = Get-Content (Join-Path $snap.path 'manifest.json') -Raw | ConvertFrom-Json
    Assert-Equal 'web' $manifest.profile 'snapshot: manifest profile'
    Assert-Equal 3 @($manifest.files).Count 'snapshot: manifest entries include hash-only files'
    Assert-True (@($manifest.files | Where-Object { $_.path -eq 'package.json' -and $_.hash -match '^[0-9a-f]{64}$' }).Count -eq 1) 'snapshot: file hash recorded'
    $largeEntry = $manifest.files | Where-Object { $_.path -eq 'pnpm-lock.yaml' }
    Assert-True ($null -ne $largeEntry) 'snapshot: large file manifest entry retained'
    Assert-True (-not $largeEntry.stored) 'snapshot: large file marked hash-only'
    Assert-Match $largeEntry.hash '^[0-9a-f]{64}$' 'snapshot: large file hash retained'
    Assert-True (-not (Test-Path (Join-Path (Join-Path $snap.path 'files') 'pnpm-lock.yaml'))) 'snapshot: large file body not copied'

    $ok = Test-SnapshotIntegrity -SnapshotDir $snap.path
    Assert-True $ok.ok 'snapshot: integrity ok'
    Assert-Equal 2 $ok.checked 'snapshot: integrity checked stored files'
    Assert-Equal 1 $ok.hashOnly 'snapshot: integrity reports hash-only files'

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
                gate         = [ordered]@{ exitCode = 0; timedOut = $false; durationMs = 12; warnings = 0; note = $null }
                snapshot     = [ordered]@{ id = $snap.id; path = $snap.path; files = 2 }
                dependencies = @(
                    [ordered]@{ name = 'p-a'; kind = 'npm'; installed = '1.0.0'; spec = '1.0.0'; gate = 'ok'; unknownKind = $null; decision = 'hold' }
                    [ordered]@{ name = 'p-b'; kind = 'git'; installed = '0.1.0'; spec = 'github:x/y#abc'; gate = 'unknown'; unknownKind = 'no-declaration'; decision = 'hold' }
                    [ordered]@{ name = 'p-c'; kind = 'npm'; installed = '2.0.0'; spec = '2.0.0'; gate = 'unknown'; unknownKind = 'invalid-range'; decision = 'pending' }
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
    Assert-Match $report '兼容性未知、需要证据：1 项（invalid-range=1）' 'report: unknown evidence need is separated'
    Assert-True ($report -notmatch [regex]::Escape($fixtureHome)) 'report: absolute home path must not leak'
    Assert-Match $report '\$DSH_HOME/auto-upgrade' 'report: placeholder used'

    $sensitive = [pscustomobject]@{
        generatedAt  = '2026-10-18T21:00:00+08:00'
        dsh          = [pscustomobject]@{ version = '0.2.1-rc.2'; source = 'disk' }
        tooling      = [pscustomobject]@{ git = $false; online = $false }
        evidenceRoot = '$DSH_HOME/auto-upgrade'
        durationMs   = 123
        pending      = @([pscustomobject]@{ item = 'demo'; why = 'token=abc123'; options = @('file:C:\Users\Sample\private.tgz') })
        profiles     = [ordered]@{
            web = [ordered]@{
                gate         = [ordered]@{ exitCode = 1; timedOut = $false; durationMs = 12; warnings = 0; note = "cookie=session-secret at $fixtureHome\profiles\web" }
                snapshot     = [ordered]@{ id = 'snap'; path = "$fixtureHome\auto-upgrade\snapshots\snap"; files = 2 }
                dependencies = @([ordered]@{ name = 'p'; kind = 'git'; installed = '1.0.0'; spec = 'https://user:demo-secret@example.invalid/private.git'; gate = 'ok'; unknownKind = $null; decision = 'hold' })
            }
        }
    }
    $sensitivePath = Join-Path $tmp 'report-sensitive.md'
    Write-ScanReport -Result $sensitive -Path $sensitivePath -DshHome $fixtureHome
    $sensitiveText = Get-Content $sensitivePath -Raw
    Assert-True ($sensitiveText -notmatch [regex]::Escape($fixtureHome)) 'redaction: custom DSH_HOME is replaced'
    Assert-True ($sensitiveText -notmatch 'Sample') 'redaction: foreign user directory is replaced'
    Assert-True ($sensitiveText -notmatch 'abc123|session-secret|demo-secret') 'redaction: credential values are replaced'
    Assert-Match $sensitiveText '\[REDACTED\]@example\.invalid' 'redaction: URL userinfo is replaced in reports'
    Assert-Match $sensitiveText '\[REDACTED\]' 'redaction: replacement marker is visible'

    # ------------------------------------------------------------ retention
    $retentionHome = Join-Path $tmp 'retention-home'
    $retentionData = Join-Path $retentionHome 'auto-upgrade'
    $snapshotRoot = Join-Path $retentionData 'snapshots'
    $reportRoot = Join-Path $retentionData 'reports'
    $baselineRoot = Join-Path $retentionData 'baseline'
    $attestationRoot = Join-Path $retentionData 'attestations'
    New-Item -ItemType Directory -Force -Path $snapshotRoot, $reportRoot, $baselineRoot, (Join-Path $attestationRoot 'orphan') | Out-Null
    Set-Content -LiteralPath (Join-Path $attestationRoot 'orphan\evidence.json') -Value '{}' -Encoding utf8
    $baseTime = [datetimeoffset]::Parse('2026-10-25T12:00:00+08:00')
    for ($i = 0; $i -lt 7; $i++) {
        $createdAt = $baseTime.AddMinutes(-$i).ToString('o')
        $dir = Join-Path $snapshotRoot "demo.$($baseTime.AddMinutes(-$i).ToString('yyyyMMddHHmmss'))-abcdef12"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'manifest.json') -Value ((ConvertTo-Json -InputObject ([ordered]@{ schemaVersion = 1; profile = 'demo'; createdAt = $createdAt; files = @() }) -Compress) + "`n") -Encoding utf8
    }
    for ($i = 0; $i -lt 32; $i++) {
        $stem = $baseTime.AddMinutes(-$i).ToString('yyyyMMdd-HHmmss-fff') + '-scan'
        Set-Content -LiteralPath (Join-Path $reportRoot "$stem.json") -Value '{}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $reportRoot "$stem.md") -Value '# report' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $baselineRoot "demo-$($baseTime.AddMinutes(-$i).ToString('yyyyMMdd-HHmmss-fff')).json") -Value '{}' -Encoding utf8
    }
    Set-Content -LiteralPath (Join-Path $reportRoot '20200101-000000-scan.json') -Value '{}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $reportRoot '20200101-000000-scan.md') -Value '# legacy' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $baselineRoot 'demo-20200101-000000.json') -Value '{}' -Encoding utf8
    $retentionJournal = Join-Path $retentionData 'journal.jsonl'
    $retention = Invoke-AutoUpgradeRetention -DshHome $retentionHome -JournalPath $retentionJournal
    Assert-True $retention.ok 'retention: cleanup succeeds'
    Assert-Equal 5 @(Get-ChildItem -LiteralPath $snapshotRoot -Directory).Count 'retention: five snapshots remain'
    Assert-Equal 60 @(Get-ChildItem -LiteralPath $reportRoot -File).Count 'retention: thirty report pairs remain'
    Assert-Equal 30 @(Get-ChildItem -LiteralPath $baselineRoot -File).Count 'retention: thirty baselines remain'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $reportRoot '20200101-000000-scan.json'))) 'retention: legacy report naming is bounded'
    Assert-Match (Get-Content -LiteralPath $retentionJournal -Raw) 'retention\.delete' 'retention: deletions are journalled'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $attestationRoot 'orphan'))) 'retention: orphan attestation is removed'

    $activeTx = Join-Path $retentionData 'tx'
    New-Item -ItemType Directory -Force -Path $activeTx, (Join-Path $attestationRoot 'blocked-orphan') | Out-Null
    Set-Content -LiteralPath (Join-Path $activeTx 'active.json') -Value '{"txnId":"active","phase":"staged"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $attestationRoot 'blocked-orphan\evidence.json') -Value '{}' -Encoding utf8
    $skip = Invoke-AutoUpgradeRetention -DshHome $retentionHome -JournalPath $retentionJournal
    Assert-Equal 'active-or-corrupt-transaction' $skip.skipped 'retention: active transaction blocks cleanup'
    Assert-True (@(Get-ChildItem -LiteralPath $reportRoot -File).Count -eq 60) 'retention: active transaction deletes nothing'
    Assert-True (Test-Path -LiteralPath (Join-Path $attestationRoot 'blocked-orphan')) 'retention: active transaction also blocks attestation cleanup'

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

    $null = Set-AutoUpgradeEntryFile -DshHome $fixtureHome -Phase 'FAILED' `
        -Summary "error at $fixtureHome\profiles\web token=top-secret" `
        -ProductionState 'untouched file:C:\Users\Sample\private.tgz' `
        -RecoveryCommand 'pwsh -File restore.ps1' -Evidence '- journal' -Now '2026-10-18T21:00:00+08:00'
    $sensitiveEntry = Get-Content $entryPath -Raw
    Assert-True ($sensitiveEntry -notmatch [regex]::Escape($fixtureHome)) 'entry-redaction: custom DSH_HOME is replaced'
    Assert-True ($sensitiveEntry -notmatch 'Sample') 'entry-redaction: foreign user directory is replaced'
    Assert-True ($sensitiveEntry -notmatch 'top-secret') 'entry-redaction: credentials are replaced'
    Assert-Match $sensitiveEntry '\[REDACTED\]' 'entry-redaction: replacement marker is visible'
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
