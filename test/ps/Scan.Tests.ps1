# Scan integration tests: shared dump gate, explicit home, and timeout.
# Run: pwsh -File test/ps/Scan.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

function Invoke-Scan {
    param([string[]]$Arguments)
    $output = & pwsh -NoProfile -File @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ code = $LASTEXITCODE; text = $output; json = ($output.Trim() -split "`n" | Select-Object -Last 1) } }

function Resolve-ScanReportPath {
    param($Summary, [string]$HomeDir, [string]$Extension)
    $leaf = [System.IO.Path]::GetFileName([string]$Summary.report)
    $name = [System.IO.Path]::ChangeExtension($leaf, $Extension)
    return (Join-Path $HomeDir "auto-upgrade\reports\$name")
}

$root = Join-Path $PSScriptRoot '..\..'
$scan = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-scan-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$profileDir = Join-Path $fixtureHome 'profiles\demo'
$recordedHome = Join-Path $tmp 'dump-home.txt'
New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
$manifest = '{"name":"demo","dependencies":{"bad-range":"1.0.0","undeclared":"1.0.0","missing-peer":"1.0.0","custom-tag":"stable","range-plugin":">=1.0.0 <2.0.0 || >=3.0.0","git-plugin":"git+https://example.invalid/repo.git#v1.0.0","file-plugin":"file:./local-plugin","secret-spec":"git+https://example.invalid/private.git?sessionToken=dummy-scan-session"}}'
Set-Content -Path (Join-Path $profileDir 'package.json') -Value $manifest -Encoding utf8
Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
foreach ($pkg in @('bad-range', 'undeclared', 'missing-peer', 'custom-tag', 'range-plugin', 'git-plugin', 'file-plugin')) {
    $pkgDir = Join-Path $profileDir "node_modules\$pkg"
    New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
    $packageJson = if ($pkg -eq 'bad-range') {
        '{"name":"bad-range","version":"1.0.0","engines":{"dsh":"not-a-range"}}'
    } elseif ($pkg -eq 'missing-peer') {
        '{"name":"missing-peer","version":"1.0.0","peerDependencies":{"@deepseek-ai/dsh-does-not-exist":"*"}}'
    } elseif ($pkg -eq 'range-plugin') {
        '{"name":"range-plugin","version":"1.5.0"}'
    } else {
        @{ name = $pkg; version = '1.0.0' } | ConvertTo-Json -Compress
    }
    Set-Content -Path (Join-Path $pkgDir 'package.json') -Value $packageJson -Encoding utf8
}
Import-Module $coreModule -Force

$savedRecord = $env:FAKE_DUMP_RECORD_HOME
$savedMode = $env:FAKE_DUMP_MODE
try {
    $env:FAKE_DUMP_RECORD_HOME = $recordedHome
    Remove-Item Env:FAKE_DUMP_MODE -ErrorAction SilentlyContinue

    $successOutput = Join-Path $tmp 'scan-success.json'
    $run = Invoke-Scan @($scan, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '5000', '-OutputPath', $successOutput)
    Assert-Equal 0 $run.code 'scan: exit 0'
    Assert-True ((Get-Content -LiteralPath $successOutput -Raw) -notmatch [regex]::Escape($fixtureHome)) 'scan-cli: OutputPath contains no absolute home path'
    $json = $run.json | ConvertFrom-Json
    Assert-True $json.ok 'scan: ok'
    $reportJsonPath = Resolve-ScanReportPath -Summary $json -HomeDir $fixtureHome -Extension '.json'
    $report = Get-Content -LiteralPath $reportJsonPath -Raw | ConvertFrom-Json
    Assert-True ($run.text -notmatch [regex]::Escape($fixtureHome)) 'scan-cli: stdout contains no absolute home path'
    Assert-Match $run.text '\$DSH_HOME' 'scan-cli: stdout uses the home placeholder'
    Assert-True ($run.text -notmatch 'dummy-scan-session') 'scan-cli: extended credential keys are redacted from stdout'
    Assert-True ((Get-Content -LiteralPath $reportJsonPath -Raw) -notmatch 'dummy-scan-session') 'scan-report: extended credential keys are redacted from JSON'
    Assert-Equal 0 $report.profiles.demo.gate.exitCode 'scan: dump exit recorded'
    Assert-True $report.gatesOk 'scan: gate health is reported separately from completion'
    Assert-True ($report.PSObject.Properties.Name -contains 'retentionDeleted') 'scan-report: retentionDeleted is persisted'
    Assert-True ($report.PSObject.Properties.Name -contains 'retentionSkipped') 'scan-report: retentionSkipped is persisted'
    Assert-True ($report.PSObject.Properties.Name -contains 'collectionDurationMs') 'scan-report: collection duration is separately recorded'
    Assert-True ([int]$report.durationMs -ge [int]$report.collectionDurationMs) 'scan-report: final duration includes post-collection work'
    Assert-Equal ([int]$report.durationMs) ([int]$json.durationMs) 'scan-report: summary and persisted report share the final duration'
    $scanEndEntry = @(Get-Content -LiteralPath (Join-Path $fixtureHome 'auto-upgrade\journal.jsonl') |
            ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.op -eq 'scan.end' })[-1]
    Assert-Equal ([int]$report.durationMs) ([int]$scanEndEntry.detail.durationMs) 'scan-report: journal shares the final duration'
    $deps = @($report.profiles.demo.dependencies)
    $badRange = $deps | Where-Object { $_.name -eq 'bad-range' }
    $undeclared = $deps | Where-Object { $_.name -eq 'undeclared' }
    $missingPeer = $deps | Where-Object { $_.name -eq 'missing-peer' }
    $customTag = $deps | Where-Object { $_.name -eq 'custom-tag' }
    Assert-Equal 'npm' $customTag.kind 'scan: a valid custom dist-tag is classified as npm'
    Assert-Equal 'no-declaration' $customTag.unknownKind 'scan: custom tag package without a declaration stays hold'
    Assert-Equal 'invalid-range' $badRange.unknownKind 'scan: malformed range is classified as invalid-range'
    Assert-Equal 'pending' $badRange.decision 'scan: malformed range needs evidence'
    Assert-Equal 'no-declaration' $undeclared.unknownKind 'scan: missing declaration is classified separately'
    Assert-Equal 'pending' $undeclared.decision 'N10: undeclared stays pending for human review instead of masquerading as no update'
    Assert-True ($null -eq $undeclared.updateAvailable) 'N10: undeclared update availability is unknown, not false'
    $unchecked = $deps | Where-Object { $_.name -eq 'range-plugin' }
    Assert-True ($null -eq $unchecked.updateAvailable) 'N10: an offline npm update check is null, not a proven absence of updates'
    Assert-True ($null -eq $unchecked.pickedTag) 'N10: no tag is claimed when the registry was not queried'
    Assert-Equal 'npm-latest' $unchecked.selectionPolicy 'N10: the intended npm selection policy remains auditable while unchecked'
    foreach ($sourceName in @('git-plugin', 'file-plugin')) {
        $sourceDependency = $deps | Where-Object { $_.name -eq $sourceName }
        Assert-True ($null -eq $sourceDependency.updateAvailable) "N10: $sourceName has no registry update verdict"
        Assert-True ($null -eq $sourceDependency.pickedTag) "N10: $sourceName cannot claim an npm pickedTag"
        Assert-Equal 'source-baseline' $sourceDependency.selectionPolicy "N10: $sourceName names source identity, not npm-latest"
    }
    Assert-Equal 'peer-unresolved' $missingPeer.unknownKind 'scan: missing peer is classified as peer-unresolved'
    Assert-Equal 'pending' $missingPeer.decision 'scan: unresolved peer needs evidence'
    Assert-True (@($report.pending | Where-Object { $_.reasonKind -eq 'invalid-range' }).Count -eq 1) 'scan: invalid range enters pending'
    Assert-True (@($report.pending | Where-Object { $_.reasonKind -eq 'peer-unresolved' }).Count -eq 1) 'scan: unresolved peer enters pending'
    Assert-True (@($report.pending | Where-Object { $_.item -like '*undeclared' }).Count -eq 1) 'N10: undeclared alone is queued for human review'
    Assert-True (Test-Path -LiteralPath $recordedHome) 'scan: dump gate recorded DSH_HOME'
    $observedHome = if (Test-Path -LiteralPath $recordedHome) { (Get-Content -LiteralPath $recordedHome -Raw).Trim() } else { $null }
    Assert-Equal ([System.IO.Path]::GetFullPath($fixtureHome)) ([System.IO.Path]::GetFullPath($observedHome)) 'scan: dump gate uses explicit home'
    $statePath = Join-Path $fixtureHome 'auto-upgrade\state.json'
    $stateRaw = Get-Content -LiteralPath $statePath -Raw
    Assert-True ($stateRaw -notmatch [regex]::Escape($fixtureHome)) 'scan-state: no absolute home path is persisted'
    $stateJson = $stateRaw | ConvertFrom-Json
    Assert-Match $stateJson.lastReport '^\$DSH_HOME/auto-upgrade/reports/' 'scan-state: lastReport uses the home placeholder'

    $snapRun = Invoke-Scan @($scan, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-DshCommand', $stub, '-DumpTimeoutMs', '5000')
    Assert-Equal 0 $snapRun.code 'scan-redaction: snapshot scan succeeds'
    $snapSummary = $snapRun.json | ConvertFrom-Json
    $snapReportPath = Resolve-ScanReportPath -Summary $snapSummary -HomeDir $fixtureHome -Extension '.json'
    $snapRaw = Get-Content -LiteralPath $snapReportPath -Raw
    Assert-True ($snapRaw -notmatch [regex]::Escape($fixtureHome)) 'scan-redaction: JSON report contains no absolute home'
    Assert-Match $snapRaw '\$DSH_HOME' 'scan-redaction: JSON report uses the home placeholder'
    $snapMdPath = Resolve-ScanReportPath -Summary $snapSummary -HomeDir $fixtureHome -Extension '.md'
    $snapMd = Get-Content -LiteralPath $snapMdPath -Raw
    Assert-True ($snapMd -notmatch [regex]::Escape($fixtureHome)) 'scan-redaction: Markdown report contains no absolute home'
    Assert-True ($snapMd -notmatch 'dummy-scan-session') 'scan-markdown: extended credential keys are redacted from Markdown'
    Assert-Match $snapMd '\[invalid-range\]' 'scan-markdown: ordered pending carries its reasonKind'
    Assert-True ($snapMd.Contains('\|\|')) 'scan-markdown: a legal || range is escaped inside the table'
    Assert-True (-not $snapMd.Contains('||')) 'scan-markdown: no raw || remains to split the table'
    $latestBaseline = Get-ChildItem -LiteralPath (Join-Path $fixtureHome 'auto-upgrade\baseline') -Filter 'demo-*.json' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    Assert-True ($null -ne $latestBaseline) 'scan-redaction: baseline exists'
    Assert-True ((Get-Content -LiteralPath $latestBaseline.FullName -Raw) -notmatch [regex]::Escape($fixtureHome)) 'scan-redaction: baseline contains no absolute home'
    Assert-True ((Get-Content -LiteralPath $latestBaseline.FullName -Raw) -notmatch 'dummy-scan-session') 'scan-redaction: baseline redacts extended credential keys'

    $env:FAKE_DUMP_MODE = 'hang'
    $started = Get-Date
    $slow = Invoke-Scan @($scan, '-DshHome', $fixtureHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '1200')
    $elapsed = ((Get-Date) - $started).TotalSeconds
    Assert-Equal 0 $slow.code 'scan: timeout still produces a report'
    $slowSummary = $slow.json | ConvertFrom-Json
    $slowReportPath = Resolve-ScanReportPath -Summary $slowSummary -HomeDir $fixtureHome -Extension '.json'
    $slowJson = Get-Content -LiteralPath $slowReportPath -Raw | ConvertFrom-Json
    Assert-True ($null -eq $slowJson.profiles.demo.gate.exitCode) 'scan: timeout has no exit code'
    Assert-True $slowJson.profiles.demo.gate.timedOut 'scan: timeout flag recorded'
    Assert-Match $slowJson.profiles.demo.gate.note 'timed out' 'scan: timeout reported'
    Assert-True ($slowJson.profiles.demo.gate.durationMs -gt 0) 'scan: gate duration is preserved'
    Assert-True ($elapsed -lt 10) "scan: timeout respected ($([math]::Round($elapsed, 1)) s)"

    # A profile name is a single path segment, never a path traversal primitive.
    $traversalHome = Join-Path $tmp 'traversal-home'
    $traversalProfile = Join-Path $traversalHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $traversalProfile | Out-Null
    Set-Content -Path (Join-Path $traversalProfile 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    $traversal = Invoke-Scan @($scan, '-DshHome', $traversalHome, '-Profiles', '..\outside', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 1 $traversal.code 'scan-boundary: traversal profile is rejected'
    Assert-Match $traversal.text 'invalid profile name' 'scan-boundary: rejection is explicit'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $traversalHome 'auto-upgrade'))) 'scan-boundary: no artifact root is created'

    # Every structured exit must also update an explicit OutputPath.
    $badProfile = Join-Path $tmp 'bad-home\profiles\bad'
    New-Item -ItemType Directory -Force -Path $badProfile | Out-Null
    Set-Content -Path (Join-Path $badProfile 'package.json') -Value '{not-json' -Encoding utf8
    $failureOutput = Join-Path $tmp 'scan-failure.json'
    $failureRun = Invoke-Scan @($scan, '-DshHome', (Join-Path $tmp 'bad-home'), '-Profiles', 'bad', '-NoSnapshot', '-DshCommand', $stub, '-OutputPath', $failureOutput)
    Assert-Equal 1 $failureRun.code 'scan-output: malformed manifest fails'
    Assert-True (Test-Path -LiteralPath $failureOutput) 'scan-output: failure writes OutputPath'
    $failureJson = Get-Content -LiteralPath $failureOutput -Raw | ConvertFrom-Json
    Assert-True (-not $failureJson.ok) 'scan-output: failure file contains the new error'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$failureJson.error)) 'scan-output: failure file is structured'

    $corruptHome = Join-Path $tmp 'corrupt-home'
    $corruptProfile = Join-Path $corruptHome 'profiles\demo'
    $corruptTx = Join-Path $corruptHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $corruptProfile, $corruptTx | Out-Null
    Set-Content -Path (Join-Path $corruptProfile 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -Path (Join-Path $corruptTx 'T-corrupt.json') -Value '{bad-json' -Encoding utf8
    $corruptEntry = Join-Path $corruptHome 'AUTO-UPGRADE-START-HERE.md'
    Set-Content -Path $corruptEntry -Value 'preserve-existing-recovery' -Encoding utf8
    $corruptRun = Invoke-Scan @($scan, '-DshHome', $corruptHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $corruptRun.code 'scan-corrupt: scan completes with needs-human status'
    $corruptSummary = $corruptRun.json | ConvertFrom-Json
    Assert-Equal 'ATTENTION' $corruptSummary.phase 'scan-corrupt: phase is attention'
    Assert-Equal 'corrupt-transaction-record' $corruptSummary.attention 'scan-corrupt: corruption is classified'
    Assert-Equal 1 @($corruptSummary.corruptTransactions).Count 'scan-corrupt: corrupt file is listed'
    Assert-Equal 'preserve-existing-recovery' (Get-Content -LiteralPath $corruptEntry -Raw).Trim() 'scan-corrupt: existing recovery entry is preserved'
    $corruptState = Get-Content -LiteralPath (Join-Path $corruptHome 'auto-upgrade\state.json') -Raw | ConvertFrom-Json
    Assert-Equal 'ATTENTION' $corruptState.phase 'scan-corrupt: state is not reset to IDLE'
    $corruptReportPath = Resolve-ScanReportPath -Summary $corruptSummary -HomeDir $corruptHome -Extension '.json'
    $corruptReport = Get-Content -LiteralPath $corruptReportPath -Raw | ConvertFrom-Json
    Assert-True (@($corruptReport.pending | Where-Object { $_.reasonKind -eq 'corrupt-transaction-record' }).Count -eq 1) 'scan-corrupt: pending queue names the corrupt record'
    Remove-Item -LiteralPath (Join-Path $corruptTx 'T-corrupt.json') -Force
    $recoveredRun = Invoke-Scan @($scan, '-DshHome', $corruptHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $recoveredRun.code 'scan-recovered: a clean rescan succeeds'
    $recoveredState = Get-Content -LiteralPath (Join-Path $corruptHome 'auto-upgrade\state.json') -Raw | ConvertFrom-Json
    Assert-Equal 'IDLE' $recoveredState.phase 'scan-recovered: phase returns to idle'
    Assert-Equal $null $recoveredState.attention 'scan-recovered: stale attention marker is cleared'

    # Corrupt records and multiple active records share one attention descriptor across
    # JSON, state and a newly created entry file.
    $comboHome = Join-Path $tmp 'combo-home'
    $comboProfile = Join-Path $comboHome 'profiles\demo'
    $comboTx = Join-Path $comboHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $comboProfile, $comboTx | Out-Null
    Set-Content -Path (Join-Path $comboProfile 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -Path (Join-Path $comboTx 'T-corrupt.json') -Value '{bad-json' -Encoding utf8
    foreach ($activeId in @('T-active-1', 'T-active-2')) {
        $activeRecord = [ordered]@{ schemaVersion = 5; txnId = $activeId; profile = 'demo'; phase = 'staged'; createdAt = '2026-10-27T10:00:00+08:00' }
        Set-Content -Path (Join-Path $comboTx "$activeId.json") -Value ((ConvertTo-Json -InputObject $activeRecord -Compress) + "`n") -Encoding utf8
    }
    $comboRun = Invoke-Scan @($scan, '-DshHome', $comboHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $comboRun.code 'scan-combo: scan still completes'
    $comboSummary = $comboRun.json | ConvertFrom-Json
    Assert-Equal 'corrupt-transaction-record' $comboSummary.attention 'scan-combo: CLI uses the corrupt primary kind'
    $comboState = Get-Content -LiteralPath (Join-Path $comboHome 'auto-upgrade\state.json') -Raw | ConvertFrom-Json
    Assert-Equal 'corrupt-transaction-record' $comboState.attention 'scan-combo: state uses the same primary kind'
    $comboEntryText = Get-Content -LiteralPath (Join-Path $comboHome 'AUTO-UPGRADE-START-HERE.md') -Raw
    Assert-Match $comboEntryText 'ATTENTION.*(损坏|corrupt)' 'scan-combo: entry title uses the primary kind'
    Assert-Match $comboEntryText '(多个|multiple)' 'scan-combo: entry summary also acknowledges multiple active records'
    $comboReportPath = Resolve-ScanReportPath -Summary $comboSummary -HomeDir $comboHome -Extension '.json'
    $comboReport = Get-Content -LiteralPath $comboReportPath -Raw | ConvertFrom-Json
    Assert-Equal 1 @($comboReport.pending | Where-Object { $_.reasonKind -eq 'corrupt-transaction-record' }).Count 'scan-combo: corrupt pending is retained'
    Assert-Equal 1 @($comboReport.pending | Where-Object { $_.reasonKind -eq 'multiple-active-transactions' }).Count 'scan-combo: multiple-active pending is retained'

    $emptyHome = Join-Path $tmp 'empty-home'
    New-Item -ItemType Directory -Force -Path (Join-Path $emptyHome 'profiles') | Out-Null
    $emptyRun = Invoke-Scan @($scan, '-DshHome', $emptyHome, '-Profiles', 'missing', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 3 $emptyRun.code 'scan-empty: no scannable profile needs a human'
    $emptyJson = $emptyRun.json | ConvertFrom-Json
    Assert-Equal 'no-profiles' $emptyJson.status 'scan-empty: status is explicit'
    Assert-True (-not $emptyJson.ok) 'scan-empty: ok is false'
    $emptyJournalLine = (Get-Content -LiteralPath (Join-Path $emptyHome 'auto-upgrade\journal.jsonl') | Select-Object -Last 1)
    $emptyJournal = $emptyJournalLine | ConvertFrom-Json
    Assert-True (-not [bool]$emptyJournal.ok) 'scan-empty: scan.end records the real outcome'

    # A failure after report publication must report the real phase and the published evidence.
    $lateHome = Join-Path $tmp 'late-home'
    $lateProfile = Join-Path $lateHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $lateProfile, (Join-Path $lateHome 'auto-upgrade\state.json'), (Join-Path $lateHome 'auto-upgrade\state.json.tmp') | Out-Null
    Set-Content -Path (Join-Path $lateProfile 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    $lateRun = Invoke-Scan @($scan, '-DshHome', $lateHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 1 $lateRun.code 'scan-late: post-publication state failure returns a structured error'
    $lateJson = $lateRun.json | ConvertFrom-Json
    Assert-Equal 'SCANNED' $lateJson.phase 'scan-late: actual published phase is preserved'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$lateJson.report)) 'scan-late: published report path is returned'
    $lateReportPath = Resolve-ScanReportPath -Summary $lateJson -HomeDir $lateHome -Extension '.json'
    Assert-True (Test-Path -LiteralPath $lateReportPath) 'scan-late: report file remains on disk'
    $lateReport = Get-Content -LiteralPath $lateReportPath -Raw | ConvertFrom-Json
    Assert-True ($lateReport.PSObject.Properties.Name -contains 'retentionDeleted') 'scan-late: report carries retentionDeleted'
    Assert-True ($lateReport.PSObject.Properties.Name -contains 'retentionSkipped') 'scan-late: report carries retentionSkipped'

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
