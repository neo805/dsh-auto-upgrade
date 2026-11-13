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
    Assert-True ($snap.id -match '^web\.\d{17}-[0-9a-f]{8}$') 'snapshot: id uses UTC milliseconds'
    Assert-True (Test-Path (Join-Path $snap.path 'manifest.json')) 'snapshot: manifest written'
    $snapRepeat = New-ProfileSnapshot -DshHome $fixtureHome -Profile web -SnapshotRoot $snapshotRoot -Now '2026-10-18T21:00:00+08:00' -DshVersion '0.2.1-rc.2'
    Assert-True ($snapRepeat.id -ne $snap.id) 'snapshot: identical instant and content do not overwrite prior evidence'
    Assert-True (Test-Path -LiteralPath (Join-Path $snap.path 'manifest.json')) 'snapshot: first colliding snapshot remains intact'
    Assert-True (Test-Path -LiteralPath (Join-Path $snapRepeat.path 'manifest.json')) 'snapshot: collision creates a second snapshot'
    Assert-Equal $snapRepeat.id ([string](Get-Content -LiteralPath (Join-Path $snapRepeat.path 'manifest.json') -Raw | ConvertFrom-Json).snapshotId) 'snapshot: collision manifest names its own directory'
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

    # ------------------------------------------------------------ failed snapshots never publish a half directory
    $injectedSnapshotRoot = Join-Path $tmp 'snapshot-injected'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\..\scripts') -Destination $injectedSnapshotRoot -Recurse
    $injectedArtifacts = Join-Path $injectedSnapshotRoot 'lib\AutoUpgrade.Artifacts.psm1'
    $artifactText = [System.IO.File]::ReadAllText($injectedArtifacts)
    $copyPattern = 'Copy-Item -LiteralPath \$file\.FullName -Destination'
    if ($artifactText -notmatch $copyPattern) { throw 'snapshot copy injection anchor not found' }
    $artifactText = [regex]::Replace($artifactText, $copyPattern, {
            param($match)
            "if (`$env:AU_TEST_SNAPSHOT_COPY_FAIL -eq `$file.Name) { throw 'injected snapshot copy failure' }`n            " + $match.Value
        })
    $manifestPattern = 'Write-TextAtomic -Path \(Join-Path \$[A-Za-z]+ ''manifest\.json''\)'
    if ($artifactText -notmatch $manifestPattern) { throw 'snapshot manifest injection anchor not found' }
    $artifactText = [regex]::Replace($artifactText, $manifestPattern, {
            param($match)
            "if (`$env:AU_TEST_SNAPSHOT_MANIFEST_FAIL) { throw 'injected snapshot manifest failure' }`n            " + $match.Value
        })
    [System.IO.File]::WriteAllText($injectedArtifacts, $artifactText)
    Import-Module $injectedArtifacts -Force
    $snapshotBaseline = @(Get-ChildItem -LiteralPath $snapshotRoot -Directory).Count
    $copyFailure = $null
    $env:AU_TEST_SNAPSHOT_COPY_FAIL = 'package.json'
    try {
        $null = New-ProfileSnapshot -DshHome $fixtureHome -Profile web -SnapshotRoot $snapshotRoot -Now '2026-10-18T21:00:00+08:00' -DshVersion '0.2.1-rc.2'
    } catch { $copyFailure = $_.Exception.Message } finally {
        Remove-Item Env:AU_TEST_SNAPSHOT_COPY_FAIL -ErrorAction SilentlyContinue
    }
    Assert-Match $copyFailure 'copy failure' 'snapshot-staging: copy failure is surfaced'
    Assert-Equal $snapshotBaseline @(Get-ChildItem -LiteralPath $snapshotRoot -Directory).Count 'snapshot-staging: copy failure leaves no final or staging directory'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath $snapshotRoot -Directory | Where-Object { $_.Name -like '.staging-*' }).Count 'snapshot-staging: copy failure removes staging'

    $manifestFailure = $null
    $env:AU_TEST_SNAPSHOT_MANIFEST_FAIL = '1'
    try {
        $null = New-ProfileSnapshot -DshHome $fixtureHome -Profile web -SnapshotRoot $snapshotRoot -Now '2026-10-18T21:00:00+08:00' -DshVersion '0.2.1-rc.2'
    } catch { $manifestFailure = $_.Exception.Message } finally {
        Remove-Item Env:AU_TEST_SNAPSHOT_MANIFEST_FAIL -ErrorAction SilentlyContinue
    }
    Assert-Match $manifestFailure 'manifest failure' 'snapshot-staging: manifest failure is surfaced'
    Assert-Equal $snapshotBaseline @(Get-ChildItem -LiteralPath $snapshotRoot -Directory).Count 'snapshot-staging: manifest failure leaves no final or staging directory'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath $snapshotRoot -Directory | Where-Object { $_.Name -like '.staging-*' }).Count 'snapshot-staging: manifest failure removes staging'
    Import-Module $modulePath -Force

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
        $eventAt = $baseTime.AddMinutes(-$i)
        $stem = $eventAt.ToString('yyyyMMdd-HHmmss-fff') + '-scan'
        $reportDocument = [ordered]@{ schemaVersion = 1; profile = 'demo'; generatedAt = $eventAt.ToString('o') }
        Set-Content -LiteralPath (Join-Path $reportRoot "$stem.json") -Value ((ConvertTo-Json -InputObject $reportDocument -Compress) + "`n") -Encoding utf8
        Set-Content -LiteralPath (Join-Path $reportRoot "$stem.md") -Value '# report' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $baselineRoot "demo-$($eventAt.ToString('yyyyMMdd-HHmmss-fff')).json") -Value ((ConvertTo-Json -InputObject $reportDocument -Compress) + "`n") -Encoding utf8
    }
    $legacyReport = [ordered]@{ schemaVersion = 1; profile = 'demo'; generatedAt = '2020-01-01T00:00:00+08:00' }
    Set-Content -LiteralPath (Join-Path $reportRoot '20200101-000000-scan.json') -Value ((ConvertTo-Json -InputObject $legacyReport -Compress) + "`n") -Encoding utf8
    Set-Content -LiteralPath (Join-Path $reportRoot '20200101-000000-scan.md') -Value '# legacy' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $baselineRoot 'demo-20200101-000000.json') -Value ((ConvertTo-Json -InputObject $legacyReport -Compress) + "`n") -Encoding utf8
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

    # "Newest" is an instant comparison, not a lexical comparison of different offsets.
    $dstHome = Join-Path $tmp 'retention-dst-home'
    $dstSnapshots = Join-Path $dstHome 'auto-upgrade\snapshots'
    New-Item -ItemType Directory -Force -Path $dstSnapshots | Out-Null
    $dstOlder = Join-Path $dstSnapshots 'demo.20261101013000-aaaaaaaa'
    $dstNewer = Join-Path $dstSnapshots 'demo.20261101011500-bbbbbbbb'
    New-Item -ItemType Directory -Force -Path $dstOlder, $dstNewer | Out-Null
    Set-Content -LiteralPath (Join-Path $dstOlder 'manifest.json') -Value ((ConvertTo-Json -InputObject ([ordered]@{
                    schemaVersion = 1; profile = 'demo'; createdAt = '2026-11-01T01:30:00-07:00'; files = @()
                }) -Compress) + "`n") -Encoding utf8
    Set-Content -LiteralPath (Join-Path $dstNewer 'manifest.json') -Value ((ConvertTo-Json -InputObject ([ordered]@{
                    schemaVersion = 1; profile = 'demo'; createdAt = '2026-11-01T01:15:00-08:00'; files = @()
                }) -Compress) + "`n") -Encoding utf8
    $dstRetention = Invoke-AutoUpgradeRetention -DshHome $dstHome -JournalPath (Join-Path $dstHome 'auto-upgrade\journal.jsonl') -SnapshotLimit 1
    Assert-True $dstRetention.ok 'retention-dst: cleanup succeeds'
    Assert-True (Test-Path -LiteralPath $dstNewer) 'retention-dst: the later UTC instant is retained'
    Assert-True (-not (Test-Path -LiteralPath $dstOlder)) 'retention-dst: an earlier local-clock string is removed'

    # Reports and baselines use their embedded generatedAt, not the local filename.
    $eventHome = Join-Path $tmp 'retention-event-home'
    $eventReports = Join-Path $eventHome 'auto-upgrade\reports'
    $eventBaselines = Join-Path $eventHome 'auto-upgrade\baseline'
    New-Item -ItemType Directory -Force -Path $eventReports, $eventBaselines | Out-Null
    $reportOlder = '2026-11-01T01:30:00-07:00'
    $reportNewer = '2026-11-01T01:15:00-08:00'
    foreach ($reportCase in @(
            @{ Name = '20261101-013000-000'; At = $reportOlder },
            @{ Name = '20261101-011500-000'; At = $reportNewer }
        )) {
        $doc = [ordered]@{ schemaVersion = 1; profile = 'demo'; generatedAt = $reportCase.At }
        Set-Content -LiteralPath (Join-Path $eventReports "$($reportCase.Name)-scan.json") -Value ((ConvertTo-Json -InputObject $doc -Compress) + "`n") -Encoding utf8
        Set-Content -LiteralPath (Join-Path $eventReports "$($reportCase.Name)-scan.md") -Value '# event' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $eventBaselines "demo-$($reportCase.Name).json") -Value ((ConvertTo-Json -InputObject $doc -Compress) + "`n") -Encoding utf8
    }
    $eventRetention = Invoke-AutoUpgradeRetention -DshHome $eventHome -JournalPath (Join-Path $eventHome 'auto-upgrade\journal.jsonl') -ReportLimit 1 -BaselineLimit 1
    Assert-True (Test-Path -LiteralPath (Join-Path $eventReports '20261101-011500-000-scan.json')) 'retention-event: report with the later UTC generatedAt is retained'
    Assert-True (Test-Path -LiteralPath (Join-Path $eventReports '20261101-011500-000-scan.md')) 'retention-event: retained report keeps its Markdown pair'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $eventReports '20261101-013000-000-scan.json'))) 'retention-event: earlier UTC report is removed despite its newer filename'
    Assert-True (Test-Path -LiteralPath (Join-Path $eventBaselines 'demo-20261101-011500-000.json')) 'retention-event: baseline with the later UTC generatedAt is retained'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $eventBaselines 'demo-20261101-013000-000.json'))) 'retention-event: earlier UTC baseline is removed despite its newer filename'

    # An invalid timestamp must never be interpreted as the oldest deletable evidence.
    $malformedHome = Join-Path $tmp 'retention-malformed-home'
    $malformedSnapshots = Join-Path $malformedHome 'auto-upgrade\snapshots'
    $malformedReports = Join-Path $malformedHome 'auto-upgrade\reports'
    New-Item -ItemType Directory -Force -Path $malformedSnapshots, $malformedReports | Out-Null
    foreach ($snap in @(
            @{ Dir = 'demo.20260101000000-aaaaaaaa'; At = '2026-01-01T00:00:00+08:00' },
            @{ Dir = 'demo.20260102000000-bbbbbbbb'; At = '2026-01-02T00:00:00+08:00' },
            @{ Dir = 'demo.20260103000000-cccccccc'; At = 'not-a-time' }
        )) {
        $snapPath = Join-Path $malformedSnapshots $snap.Dir
        New-Item -ItemType Directory -Force -Path $snapPath | Out-Null
        $manifest = [ordered]@{ schemaVersion = 1; profile = 'demo'; createdAt = $snap.At; files = @() }
        Set-Content -LiteralPath (Join-Path $snapPath 'manifest.json') -Value ((ConvertTo-Json -InputObject $manifest -Compress) + "`n") -Encoding utf8
    }
    $halfSnapshot = Join-Path $malformedSnapshots 'demo.20260104000000-dddddddd'
    New-Item -ItemType Directory -Force -Path (Join-Path $halfSnapshot 'files') | Out-Null
    $malformedPair = [ordered]@{ schemaVersion = 1; profile = 'demo'; generatedAt = 'not-a-time' }
    Set-Content -LiteralPath (Join-Path $malformedReports '20260101-000000-scan.json') -Value ((ConvertTo-Json -InputObject $malformedPair -Compress) + "`n") -Encoding utf8
    Set-Content -LiteralPath (Join-Path $malformedReports '20260101-000000-scan.md') -Value '# malformed' -Encoding utf8

    # A parseable timestamp is not enough to authorize deletion. Exercise two
    # snapshots per malformed shape so the old limit-based deletion is visible.
    $shapeCases = @(
        @{ Name = 'blank-profile'; Profile = '   '; FilesMode = 'empty' },
        @{ Name = 'missing-files'; Profile = 'missing-files'; FilesMode = 'missing' },
        @{ Name = 'scalar-files'; Profile = 'scalar-files'; FilesMode = 'scalar' }
    )
    $shapePaths = [System.Collections.Generic.List[string]]::new()
    foreach ($shape in $shapeCases) {
        foreach ($day in @('05', '06')) {
            $shapePath = Join-Path $malformedSnapshots "$($shape.Name).202601$($day)000000-$($day)$($day)$($day)$($day)"
            New-Item -ItemType Directory -Force -Path $shapePath | Out-Null
            $manifest = [ordered]@{
                schemaVersion = 1
                profile = $shape.Profile
                createdAt = "2026-01-$($day)T00:00:00+08:00"
            }
            if ($shape.FilesMode -eq 'empty') { $manifest.files = @() }
            if ($shape.FilesMode -eq 'scalar') { $manifest.files = 'not-an-array' }
            Set-Content -LiteralPath (Join-Path $shapePath 'manifest.json') -Value ((ConvertTo-Json -InputObject $manifest -Compress) + "`n") -Encoding utf8
            $shapePaths.Add($shapePath)
        }
    }
    $malformedRetention = Invoke-AutoUpgradeRetention -DshHome $malformedHome -JournalPath (Join-Path $malformedHome 'auto-upgrade\journal.jsonl') -SnapshotLimit 1 -ReportLimit 1
    Assert-True (Test-Path -LiteralPath (Join-Path $malformedSnapshots 'demo.20260103000000-cccccccc')) 'retention-malformed: snapshot with invalid createdAt is preserved'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $malformedSnapshots 'demo.20260101000000-aaaaaaaa'))) 'retention-malformed: valid older snapshot is still bounded'
    Assert-True (Test-Path -LiteralPath (Join-Path $malformedReports '20260101-000000-scan.json')) 'retention-malformed: report with invalid generatedAt is preserved'
    Assert-True (Test-Path -LiteralPath $halfSnapshot) 'retention-malformed: manifest-less snapshot is preserved for inspection'
    foreach ($shapePath in $shapePaths) {
        Assert-True (Test-Path -LiteralPath $shapePath) "retention-malformed: invalid manifest shape is preserved: $(Split-Path -Leaf $shapePath)"
    }
    Assert-True ([int]$malformedRetention.malformedSkipped -ge 9) 'retention-malformed: every invalid snapshot/report shape is counted, not deleted'

    # New artifact ids use UTC milliseconds and allocate a deterministic collision suffix.
    $idHome = Join-Path $tmp 'artifact-id-home'
    New-Item -ItemType Directory -Force -Path $idHome | Out-Null
    $idTemplates = @(
        (Join-Path $idHome '{id}-scan.json')
        (Join-Path $idHome '{id}-scan.md')
    )
    $firstId = New-AutoUpgradeArtifactId -Now '2026-11-01T01:30:00-07:00' -PathTemplates $idTemplates
    Assert-Equal '20261101-083000-000' $firstId 'artifact-id: id uses the UTC instant'
    Set-Content -LiteralPath (Join-Path $idHome "$firstId-scan.json") -Value '{}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $idHome "$firstId-scan.md") -Value '# id' -Encoding utf8
    $secondId = New-AutoUpgradeArtifactId -Now '2026-11-01T01:30:00-07:00' -PathTemplates $idTemplates
    Assert-Equal "$firstId-01" $secondId 'artifact-id: collision allocates a deterministic suffix'
    $suffixBaseline = Join-Path $eventBaselines "demo-$secondId.json"
    $suffixDoc = [ordered]@{ schemaVersion = 1; profile = 'demo'; generatedAt = '2026-11-01T10:00:00+00:00' }
    Set-Content -LiteralPath $suffixBaseline -Value ((ConvertTo-Json -InputObject $suffixDoc -Compress) + "`n") -Encoding utf8
    $null = Invoke-AutoUpgradeRetention -DshHome $eventHome -JournalPath (Join-Path $eventHome 'auto-upgrade\journal.jsonl') -BaselineLimit 1
    Assert-True (Test-Path -LiteralPath $suffixBaseline) 'artifact-id: suffixed baseline name remains retention-addressable'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $eventBaselines 'demo-20261101-011500-000.json'))) 'artifact-id: suffixed baseline participates in UTC ordering'

    # A failed deletion must be journalled as a failure, not as a success before the attempt.
    $failureHome = Join-Path $tmp 'retention-failure-home'
    $failureData = Join-Path $failureHome 'auto-upgrade'
    $failureSnapshots = Join-Path $failureData 'snapshots'
    New-Item -ItemType Directory -Force -Path $failureSnapshots | Out-Null
    $failureTimes = @('2026-01-01T00:00:00+08:00', '2026-01-02T00:00:00+08:00', '2026-01-03T00:00:00+08:00', '2026-01-04T00:00:00+08:00', '2026-01-05T00:00:00+08:00', '2026-01-06T00:00:00+08:00')
    $lockedSnapshot = $null
    for ($i = 0; $i -lt $failureTimes.Count; $i++) {
        $created = $failureTimes[$i]
        $dir = Join-Path $failureSnapshots ("demo.$([datetimeoffset]::Parse($created).ToString('yyyyMMddHHmmss'))-abcdef12")
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'manifest.json') -Value ((ConvertTo-Json -InputObject ([ordered]@{ schemaVersion = 1; profile = 'demo'; createdAt = $created; files = @() }) -Compress) + "`n") -Encoding utf8
        if ($i -eq 0) { $lockedSnapshot = $dir }
    }
    $blocker = Join-Path $lockedSnapshot 'locked.bin'
    Set-Content -LiteralPath $blocker -Value 'locked' -Encoding utf8
    $blockHandle = [System.IO.File]::Open($blocker, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try {
        $failureJournal = Join-Path $failureData 'journal.jsonl'
        $failureRetention = Invoke-AutoUpgradeRetention -DshHome $failureHome -JournalPath $failureJournal -SnapshotLimit 5
    } finally {
        $blockHandle.Dispose()
    }
    Assert-True (-not $failureRetention.ok) 'retention-failure: locked snapshot reports an error'
    Assert-True (@($failureRetention.errors).Count -gt 0) 'retention-failure: failed deletion is listed'
    $failureEntries = @(Get-Content -LiteralPath $failureJournal | ForEach-Object { $_ | ConvertFrom-Json })
    $failedDelete = @($failureEntries | Where-Object { $_.op -eq 'retention.delete' -and -not [bool]$_.ok })
    Assert-True ($failedDelete.Count -ge 1) 'retention-failure: journal records the failed deletion result'

    # If the journal itself cannot be written, deleted paths must be surfaced, not cleared silently.
    $journalFailHome = Join-Path $tmp 'retention-journal-fail-home'
    $journalFailData = Join-Path $journalFailHome 'auto-upgrade'
    $journalFailSnapshots = Join-Path $journalFailData 'snapshots'
    New-Item -ItemType Directory -Force -Path $journalFailSnapshots | Out-Null
    for ($i = 0; $i -lt 6; $i++) {
        $created = ([datetimeoffset]'2026-02-01T00:00:00+08:00').AddMinutes(-$i)
        $dir = Join-Path $journalFailSnapshots ("demo.$($created.ToString('yyyyMMddHHmmss'))-abcdef12")
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'manifest.json') -Value ((ConvertTo-Json -InputObject ([ordered]@{ schemaVersion = 1; profile = 'demo'; createdAt = $created.ToString('o'); files = @() }) -Compress) + "`n") -Encoding utf8
    }
    $journalDirectory = Join-Path $journalFailData 'journal.jsonl'
    New-Item -ItemType Directory -Force -Path $journalDirectory | Out-Null
    $journalFail = Invoke-AutoUpgradeRetention -DshHome $journalFailHome -JournalPath $journalDirectory -SnapshotLimit 5
    Assert-True (-not $journalFail.ok) 'retention-journal: unwritable journal fails the operation'
    Assert-True ([int]$journalFail.unjournaled -ge 1) 'retention-journal: deleted-but-unrecorded count is returned'
    Assert-Match (@($journalFail.errors) -join ';') 'journal|unjournaled' 'retention-journal: unrecorded deletions are named'

    # A single-sided report must not consume a retention slot or evict a complete pair.
    $pairHome = Join-Path $tmp 'retention-pair-home'
    $pairReports = Join-Path $pairHome 'auto-upgrade\reports'
    New-Item -ItemType Directory -Force -Path $pairReports | Out-Null
    Set-Content -LiteralPath (Join-Path $pairReports '20260101-000000-scan.json') -Value '{}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $pairReports '20250101-000000-scan.json') -Value ((ConvertTo-Json -InputObject ([ordered]@{ schemaVersion = 1; profile = 'demo'; generatedAt = '2025-01-01T00:00:00+08:00' }) -Compress) + "`n") -Encoding utf8
    Set-Content -LiteralPath (Join-Path $pairReports '20250101-000000-scan.md') -Value '# old' -Encoding utf8
    $pairRetention = Invoke-AutoUpgradeRetention -DshHome $pairHome -JournalPath (Join-Path $pairHome 'auto-upgrade\journal.jsonl') -ReportLimit 1
    Assert-True (Test-Path -LiteralPath (Join-Path $pairReports '20250101-000000-scan.json')) 'retention-pair: complete older pair survives an orphan slot'
    Assert-True (Test-Path -LiteralPath (Join-Path $pairReports '20250101-000000-scan.md')) 'retention-pair: complete older markdown survives'
    Assert-True (Test-Path -LiteralPath (Join-Path $pairReports '20260101-000000-scan.json')) 'retention-pair: orphan is left untouched'

    # Revert reports are verification reports and must share the same bound.
    $revertHome = Join-Path $tmp 'retention-revert-home'
    $revertReports = Join-Path $revertHome 'auto-upgrade\reports'
    New-Item -ItemType Directory -Force -Path $revertReports | Out-Null
    foreach ($stem in @('20260101-000000-revert', '20250101-000000-revert')) {
        $at = if ($stem.StartsWith('2026')) { '2026-01-01T00:00:00+08:00' } else { '2025-01-01T00:00:00+08:00' }
        $doc = [ordered]@{ schemaVersion = 1; profile = 'demo'; generatedAt = $at }
        Set-Content -LiteralPath (Join-Path $revertReports "$stem.json") -Value ((ConvertTo-Json -InputObject $doc -Compress) + "`n") -Encoding utf8
        Set-Content -LiteralPath (Join-Path $revertReports "$stem.md") -Value '# revert' -Encoding utf8
    }
    $null = Invoke-AutoUpgradeRetention -DshHome $revertHome -JournalPath (Join-Path $revertHome 'auto-upgrade\journal.jsonl') -ReportLimit 1
    Assert-True (Test-Path -LiteralPath (Join-Path $revertReports '20260101-000000-revert.json')) 'retention-revert: newest revert report is kept'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $revertReports '20250101-000000-revert.json'))) 'retention-revert: older revert JSON is bounded'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $revertReports '20250101-000000-revert.md'))) 'retention-revert: older revert Markdown is bounded'

    # ------------------------------------------------------------ complete profile-state materialization
    $stateSource = Join-Path $tmp 'state-source'
    $null = New-Item -ItemType Directory -Force -Path $stateSource
    Set-Content -LiteralPath (Join-Path $stateSource 'package.json') -Value '{"name":"demo"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $stateSource 'compatibility.json') -Value '{"ok":true}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $stateSource 'concourse-ledger.jsonl') -Value '{"event":"kept"}' -Encoding utf8
    $managerDir = Join-Path $stateSource '.plugin-manager'
    $null = New-Item -ItemType Directory -Force -Path $managerDir
    Set-Content -LiteralPath (Join-Path $managerDir 'state.json') -Value '{"hidden":true}' -Encoding utf8
    $emptyDir = Join-Path $stateSource 'empty-state-dir'
    $null = New-Item -ItemType Directory -Force -Path $emptyDir
    $nestedNodeModules = Join-Path $stateSource 'plugin\node_modules\nested-pkg'
    $null = New-Item -ItemType Directory -Force -Path $nestedNodeModules
    Set-Content -LiteralPath (Join-Path $nestedNodeModules 'index.js') -Value 'nested' -Encoding utf8
    $topNodeModules = Join-Path $stateSource 'node_modules'
    $null = New-Item -ItemType Directory -Force -Path $topNodeModules
    Set-Content -LiteralPath (Join-Path $topNodeModules 'reinstall-me.txt') -Value 'top-level dependency tree' -Encoding utf8

    $stateDest = Join-Path $tmp 'state-dest'
    $null = Copy-AutoUpgradeProfileState -SourceProfile $stateSource -DestinationProfile $stateDest
    Assert-True (Test-Path -LiteralPath (Join-Path $stateDest 'compatibility.json')) 'profile-copy: manifest-adjacent state is copied'
    Assert-True (Test-Path -LiteralPath (Join-Path $stateDest 'concourse-ledger.jsonl')) 'profile-copy: runtime ledger is copied'
    Assert-True (Test-Path -LiteralPath (Join-Path $stateDest '.plugin-manager\state.json')) 'profile-copy: hidden state is copied'
    Assert-True (Test-Path -LiteralPath (Join-Path $stateDest 'empty-state-dir') -PathType Container) 'profile-copy: empty directories are preserved'
    Assert-True (Test-Path -LiteralPath (Join-Path $stateDest 'plugin\node_modules\nested-pkg\index.js')) 'profile-copy: nested node_modules belongs to state'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $stateDest 'node_modules'))) 'profile-copy: top-level node_modules is rebuilt, never copied'

    # Impact-domain profiles reuse the live dependency tree through a junction; their
    # own nested node_modules must not be copied or resolved by the generic copier.
    $impactDest = Join-Path $tmp 'state-dest-impact'
    $null = Copy-AutoUpgradeProfileState -SourceProfile $stateSource -DestinationProfile $impactDest -SkipAllNodeModules
    Assert-True (Test-Path -LiteralPath (Join-Path $impactDest 'compatibility.json')) 'profile-copy: impact state is copied'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $impactDest 'plugin\node_modules'))) 'profile-copy: impact mode skips nested node_modules'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $impactDest 'node_modules'))) 'profile-copy: impact mode leaves the dependency junction for the caller'

    $mountDest = Join-Path $tmp 'state-dest-mount'
    $null = Copy-AutoUpgradeProfileState -SourceProfile $stateSource -DestinationProfile $mountDest -SkipAllNodeModules
    $mounted = Mount-AutoUpgradeProfileDependencies -SourceProfile $stateSource -DestinationProfile $mountDest
    Assert-True $mounted 'profile-mount: live dependency tree is mounted'
    $mountItem = Get-Item -LiteralPath (Join-Path $mountDest 'node_modules') -Force
    Assert-Equal 'Junction' ([string]$mountItem.LinkType) 'profile-mount: root node_modules is a junction'
    Assert-True (Test-Path -LiteralPath (Join-Path $mountDest 'node_modules\reinstall-me.txt')) 'profile-mount: mounted dependency tree is readable'

    $outside = Join-Path $tmp 'outside-state'
    $null = New-Item -ItemType Directory -Force -Path $outside
    Set-Content -LiteralPath (Join-Path $outside 'secret.txt') -Value 'must not follow' -Encoding utf8
    $junction = Join-Path $stateSource 'escape-link'
    $null = New-Item -ItemType Junction -Path $junction -Target $outside
    $junctionDest = Join-Path $tmp 'state-dest-junction'
    $junctionError = $null
    try {
        $null = Copy-AutoUpgradeProfileState -SourceProfile $stateSource -DestinationProfile $junctionDest
    } catch { $junctionError = $_.Exception.Message }
    Assert-Match $junctionError 'reparse' 'profile-copy: a junction fails closed'
    Assert-True (-not (Test-Path -LiteralPath $junctionDest)) 'profile-copy: failed staging never publishes a destination'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $junctionDest 'secret.txt'))) 'profile-copy: junction target content is never followed'
    Remove-Item -LiteralPath $junction -Force

    # ------------------------------------------------------------ silent verification overlay
    $overlayPath = Join-Path $tmp 'silent-overlay.yml'
    $overlay = New-AutoUpgradeSilentOverlay -Path $overlayPath -EntryIds @('dsh-notification', 'schedule')
    Assert-Equal $overlayPath ([string]$overlay) 'overlay: path returned unchanged'
    $overlayText = Get-Content -LiteralPath $overlayPath -Raw
    Assert-Match $overlayText '(?m)^- id: dsh-notification\r?\n  disabled: true$' 'overlay: notification row is disabled natively'
    Assert-Match $overlayText '(?m)^- id: schedule\r?\n  disabled: true$' 'overlay: schedule row is disabled natively'
    $overlayError = $null
    try { $null = New-AutoUpgradeSilentOverlay -Path $overlayPath -EntryIds @('bad; id') } catch { $overlayError = $_.Exception.Message }
    Assert-Match $overlayError 'invalid' 'overlay: unsafe entry id is refused'
    Assert-Match (Get-Content -LiteralPath $overlayPath -Raw) 'dsh-notification' 'overlay: rejected rewrite leaves the prior overlay intact'

    # ------------------------------------------------------------ recovery command quoting
    $commandHome = Join-Path $tmp 'home with space'
    $commandScripts = Join-Path $commandHome 'auto-upgrade\scripts'
    New-Item -ItemType Directory -Force -Path $commandScripts | Out-Null
    $capturePath = Join-Path $tmp 'captured arguments.json'
    $captureScript = Join-Path $commandScripts 'Capture-Args.ps1'
    Set-Content -LiteralPath $captureScript -Encoding utf8 -Value @'
param(
    [Parameter(Mandatory = $true)][string]$Output,
    [Parameter(ValueFromRemainingArguments = $true)]$Rest
)
[ordered]@{ Output = $Output; Rest = @($Rest) } | ConvertTo-Json -Depth 4 -Compress |
    Set-Content -LiteralPath $Output -Encoding utf8
'@
    $specialValue = "profile with space;`$HOME;'quoted'"
    $command = Format-AutoUpgradeCommand -Script 'Capture-Args.ps1' `
        -Arguments @('-Output', $capturePath, '-Profiles', $specialValue)
    Assert-Match $command '"\$env:DSH_HOME' 'command: script path is quoted so a spaced home stays one path'
    $savedCommandHome = $env:DSH_HOME
    try {
        $env:DSH_HOME = $commandHome
        Invoke-Expression $command | Out-Null
    } finally {
        $env:DSH_HOME = $savedCommandHome
    }
    if (-not (Test-Path -LiteralPath $capturePath -PathType Leaf)) {
        Assert-True $false 'command: generated command executed the target script'
    } else {
        $capturedArgs = Get-Content -LiteralPath $capturePath -Raw | ConvertFrom-Json
        Assert-Equal $capturePath ([string]$capturedArgs.Output) 'command: spaced output argument is bound exactly'
        Assert-Equal '-Profiles' ([string]$capturedArgs.Rest[0]) 'command: switch syntax remains usable'
        Assert-Equal $specialValue ([string]$capturedArgs.Rest[1]) 'command: spaces, dollar signs, semicolons and quotes round-trip literally'
    }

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
        -Summary "error at $fixtureHome\profiles\web password=entry-dummy-secret" `
        -ProductionState 'untouched file:C:\Users\Sample\private.tgz' `
        -RecoveryCommand 'pwsh -File restore.ps1' -Evidence '- journal' -Now '2026-10-18T21:00:00+08:00'
    $sensitiveEntry = Get-Content $entryPath -Raw
    Assert-True ($sensitiveEntry -notmatch [regex]::Escape($fixtureHome)) 'entry-redaction: custom DSH_HOME is replaced'
    Assert-True ($sensitiveEntry -notmatch 'Sample') 'entry-redaction: foreign user directory is replaced'
    Assert-True ($sensitiveEntry -notmatch 'entry-dummy-secret') 'entry-redaction: credentials are replaced'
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
