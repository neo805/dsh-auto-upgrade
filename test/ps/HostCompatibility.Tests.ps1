# Host compatibility contract tests: skip observations, degraded verification,
# registry fallback, prerelease policy, and sanitized startup-log evidence.
# Run: pwsh -File test/ps/HostCompatibility.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
. (Join-Path $PSScriptRoot 'ToolEvidenceFixture.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$gatesModule = Join-Path $root 'scripts\lib\AutoUpgrade.Gates.psm1'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('au-host-compat-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
Import-Module $coreModule -Force
Import-Module $gatesModule -Force

function With-Env {
    param([hashtable]$Set, [scriptblock]$Body)
    $saved = @{}
    foreach ($key in $Set.Keys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
    try {
        foreach ($key in $Set.Keys) { [Environment]::SetEnvironmentVariable($key, [string]$Set[$key]) }
        return & $Body
    } finally {
        foreach ($key in $Set.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    }
}

function Invoke-Probe {
    param([scriptblock]$Body)
    try {
        $value = & $Body
        return [pscustomobject]@{ Value = $value; Error = $null }
    } catch {
        return [pscustomobject]@{ Value = $null; Error = $_.Exception.Message }
    }
}

function Read-RunSummary {
    param($Run)
    if ($null -eq $Run -or [string]::IsNullOrWhiteSpace([string]$Run.json)) { return $null }
    try { return ($Run.json | ConvertFrom-Json) } catch { return $null }
}

function Resolve-ReportLeaf {
    param($Summary, [string]$HomeDir, [string]$Field = 'report')
    if ($null -eq $Summary) { return $null }
    $value = if ($Field -eq 'report' -and $Summary.PSObject.Properties.Name -contains 'reportJson') { $Summary.reportJson } else { $Summary.$Field }
    $leaf = [IO.Path]::GetFileName([string]$value)
    if ([string]::IsNullOrWhiteSpace($leaf)) { return $null }
    if ($Field -eq 'report' -and [IO.Path]::GetExtension($leaf) -ne '.json') { $leaf = [IO.Path]::ChangeExtension($leaf, '.json') }
    return (Join-Path $HomeDir "auto-upgrade\reports\$leaf")
}

function Read-JsonFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Find-Dependency {
    param($Report, [string]$Name)
    if ($null -eq $Report) { return $null }
    return @($Report.profiles.demo.dependencies | Where-Object { $_.name -eq $Name })[0]
}

function Get-ItemAt {
    param($Items, [int]$Index = 0)
    $array = @($Items | Where-Object { $null -ne $_ })
    if ($Index -lt 0 -or $Index -ge $array.Count) { return $null }
    return $array[$Index]
}

function Get-ItemCount {
    param($Items)
    return @($Items | Where-Object { $null -ne $_ }).Count
}

function Assert-Truthy {
    param($Value, [string]$Name)
    Assert-True ([bool]$Value) $Name
}

function New-VerifyFixture {
    param([string]$Name)
    $homeDir = Join-Path $tmp "$Name-home"
    $candidate = Join-Path $tmp "$Name-candidate"
    $profileDir = Join-Path $homeDir 'profiles\demo'
    $pluginDir = Join-Path $candidate 'node_modules\demo-plugin'
    New-Item -ItemType Directory -Force -Path $profileDir, $candidate, $pluginDir | Out-Null
    Set-Content -LiteralPath (Join-Path $profileDir 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $profileDir 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $pluginDir 'package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8
    return [pscustomobject]@{ Home = $homeDir; Candidate = $candidate }
}

function Invoke-VerifyFixture {
    param($Fixture)
    $live = Join-Path $Fixture.Home 'profiles\demo'
    $evidence = New-TestToolAbEvidence -DshHome $Fixture.Home -LivePath $live -CandidatePath $Fixture.Candidate `
        -Name ('compat-' + (Split-Path -Leaf $Fixture.Home))
    $arguments = @($verifyScript, '-DshHome', $Fixture.Home, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $Fixture.Candidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    return Invoke-ToolEvidenceScript -Arguments $arguments -ToolEvidence $evidence -Name ('compat-' + (Split-Path -Leaf $Fixture.Home) + '-verify')
}

function Assert-EvidenceDoesNotContain {
    param($Evidence, [string[]]$Needles, [string]$Prefix)
    $json = $Evidence | ConvertTo-Json -Depth 20 -Compress
    foreach ($needle in $Needles) {
        $jsonNeedle = $needle.Replace('\', '\\')
        Assert-True (-not $json.Contains($needle) -and -not $json.Contains($jsonNeedle)) "$Prefix`: evidence excludes sensitive/raw text"
    }
}

$skipSecret = 'HOST-SKIP-SECRET-713'
$skipSuffix = "requires another DSH; secret=$skipSecret; source=C:\Users\host-secret\bundle.json"
$startupSecret = 'HOST-STARTUP-SECRET-713'
$startupAbsolute = 'C:\Users\host-secret\startup-warning.log'

try {
    Write-Host '--- DumpGate: structured host skip evidence ---'
    $target = Invoke-Probe {
        With-Env @{ FAKE_DUMP_SKIP_BUNDLES = (ConvertTo-Json -InputObject @('demo-plugin') -Compress); FAKE_DUMP_SKIP_SUFFIX = $skipSuffix } {
            Invoke-DumpGate -DshHome $tmp -Profile demo -DshCommand $stub -TargetBundle demo-plugin
        }
    }
    Assert-True ($null -eq $target.Error) "dump-target: probe completes ($($target.Error))"
    $gate = $target.Value
    Assert-True (-not $gate.ok) 'dump-target: target skip is not ok'
    Assert-True (-not $gate.degraded) 'dump-target: target skip is not degraded'
    Assert-Equal 'TARGET_BUNDLE_SKIPPED' $gate.reasonCode 'dump-target: stable target reason code'
    Assert-Equal 'demo-plugin' $gate.targetBundle 'dump-target: target bundle is recorded'
    Assert-Equal 'skipped' $gate.targetStatus 'dump-target: target status is recorded'
    Assert-Equal 1 (Get-ItemCount $gate.skippedBundles) 'dump-target: one structured skip'
    Assert-Equal 'demo-plugin' (Get-ItemAt $gate.skippedBundles).name 'dump-target: skip name'
    Assert-Equal 'stderr' (Get-ItemAt $gate.skippedBundles).stream 'dump-target: skip stream'
    $targetEvidence = if ($null -ne $gate) { ConvertTo-GateEvidence $gate } else { $null }
    Assert-Equal 1 (Get-ItemCount $targetEvidence.skippedBundles) 'dump-target: evidence preserves structured skips'
    Assert-EvidenceDoesNotContain $targetEvidence @($skipSecret, $skipSuffix, 'C:\Users\host-secret') 'dump-target'

    $nonTarget = Invoke-Probe {
        With-Env @{ FAKE_DUMP_SKIP_BUNDLES = (ConvertTo-Json -InputObject @('other-plugin') -Compress); FAKE_DUMP_SKIP_STREAM = 'stdout'; FAKE_DUMP_SKIP_SUFFIX = $skipSuffix } {
            Invoke-DumpGate -DshHome $tmp -Profile demo -DshCommand $stub -TargetBundle demo-plugin
        }
    }
    Assert-True ($null -eq $nonTarget.Error) "dump-non-target: probe completes ($($nonTarget.Error))"
    $gate = $nonTarget.Value
    Assert-Truthy $gate.ok 'dump-non-target: non-target skip remains ok'
    Assert-Truthy $gate.degraded 'dump-non-target: non-target skip is degraded'
    Assert-Equal 'NON_TARGET_BUNDLE_SKIPPED' $gate.reasonCode 'dump-non-target: stable non-target reason code'
    Assert-Equal 'demo-plugin' $gate.targetBundle 'dump-non-target: requested target remains recorded'
    Assert-Equal 'not-skipped' $gate.targetStatus 'dump-non-target: target was not skipped'
    Assert-Equal 'other-plugin' (Get-ItemAt $gate.skippedBundles).name 'dump-non-target: skip name'
    Assert-Equal 'stdout' (Get-ItemAt $gate.skippedBundles).stream 'dump-non-target: stdout skip is observable'
    $nonTargetEvidence = if ($null -ne $gate) { ConvertTo-GateEvidence $gate } else { $null }
    Assert-Truthy $nonTargetEvidence.degraded 'dump-non-target: evidence persists degraded'
    Assert-EvidenceDoesNotContain $nonTargetEvidence @($skipSecret, $skipSuffix, 'C:\Users\host-secret') 'dump-non-target'

    $noSkip = Invoke-Probe { Invoke-DumpGate -DshHome $tmp -Profile demo -DshCommand $stub -TargetBundle demo-plugin }
    Assert-True ($null -eq $noSkip.Error) "dump-no-skip: probe completes ($($noSkip.Error))"
    $gate = $noSkip.Value
    Assert-Truthy $gate.ok 'dump-no-skip: normal dump remains ok'
    Assert-True (-not $gate.degraded) 'dump-no-skip: normal dump is not degraded'
    Assert-Equal $null $gate.reasonCode 'dump-no-skip: normal dump has no skip reason'
    Assert-Equal 'demo-plugin' $gate.targetBundle 'dump-no-skip: target is recorded without skip lines'
    Assert-Equal 'not-skipped' $gate.targetStatus 'dump-no-skip: no skip means not-skipped'
    Assert-Equal 0 (Get-ItemCount $gate.skippedBundles) 'dump-no-skip: skip collection is empty'

    $multi = Invoke-Probe {
        With-Env @{ FAKE_DUMP_SKIP_BUNDLES = (ConvertTo-Json -InputObject @('other-plugin', 'demo-plugin') -Compress); FAKE_DUMP_SKIP_LOOKALIKES = '1' } {
            Invoke-DumpGate -DshHome $tmp -Profile demo -DshCommand $stub -TargetBundle demo-plugin
        }
    }
    Assert-True ($null -eq $multi.Error) "dump-multi: probe completes ($($multi.Error))"
    $gate = $multi.Value
    Assert-True (-not $gate.ok) 'dump-multi: target among multiple skips fails'
    Assert-Equal 2 (Get-ItemCount $gate.skippedBundles) 'dump-multi: every exact skip line is recorded'
    Assert-Equal 'demo-plugin' (Get-ItemAt $gate.skippedBundles 1).name 'dump-multi: skip order is stable'
    Assert-True (@($gate.skippedBundles | Where-Object { $_.name -eq 'compatible-clear' }).Count -eq 0) 'dump-multi: lookalike lines do not create observations'

    Write-Host '--- Verify: target failure and non-target degraded terminal evidence ---'
    $targetFixture = New-VerifyFixture 'verify-target-skip'
    $targetMarker = Join-Path $tmp 'verify-target-boot.txt'
    $targetRun = With-Env @{ FAKE_DUMP_SKIP_BUNDLES = (ConvertTo-Json -InputObject @('demo-plugin') -Compress); FAKE_BOOT_RECORD_HOME = $targetMarker } {
        Invoke-VerifyFixture $targetFixture
    }
    $targetSummary = Read-RunSummary $targetRun
    $targetReport = Read-JsonFile (Resolve-ReportLeaf $targetSummary $targetFixture.Home 'reportJson')
    Assert-Equal 2 $targetRun.code 'verify-target: target skip exits 2'
    Assert-Equal 'failed' $targetSummary.phase 'verify-target: transaction phase is failed'
    Assert-True (-not $targetSummary.readyToPromote) 'verify-target: summary cannot promote'
    Assert-Equal 'failed' $targetReport.verificationLevel 'verify-target: report level is failed'
    Assert-True (-not $targetReport.readyToPromote) 'verify-target: report cannot promote'
    Assert-True (-not $targetReport.evidenceComplete) 'verify-target: evidence is incomplete'
    Assert-Equal 'TARGET_BUNDLE_SKIPPED' $targetReport.gates.dump.reasonCode 'verify-target: target reason survives report'
    Assert-Equal 'skipped' $targetReport.gates.boot.status 'verify-target: boot is skipped after target skip'
    Assert-True (-not (Test-Path -LiteralPath $targetMarker)) 'verify-target: host boot was never started'

    $degradedFixture = New-VerifyFixture 'verify-non-target-skip'
    $degradedMarker = Join-Path $tmp 'verify-degraded-boot.txt'
    $degradedRun = With-Env @{ FAKE_DUMP_SKIP_BUNDLES = (ConvertTo-Json -InputObject @('other-plugin') -Compress); FAKE_BOOT_RECORD_HOME = $degradedMarker } {
        Invoke-VerifyFixture $degradedFixture
    }
    $degradedSummary = Read-RunSummary $degradedRun
    $degradedReport = Read-JsonFile (Resolve-ReportLeaf $degradedSummary $degradedFixture.Home 'reportJson')
    Assert-Equal 0 $degradedRun.code 'verify-degraded: non-target skip completes verification'
    Assert-Equal 'degraded' $degradedSummary.verificationLevel 'verify-degraded: summary level is degraded'
    Assert-Equal 'degraded' $degradedReport.verificationLevel 'verify-degraded: report level is degraded'
    Assert-Truthy $degradedReport.evidenceComplete 'verify-degraded: degraded evidence is complete'
    Assert-True (-not $degradedReport.readyToPromote) 'verify-degraded: degraded evidence cannot promote'
    Assert-Truthy $degradedReport.gates.dump.degraded 'verify-degraded: dump degradation survives report'
    Assert-Truthy $degradedReport.gates.boot.ok 'verify-degraded: healthy boot is retained'
    Assert-True (Test-Path -LiteralPath $degradedMarker) 'verify-degraded: healthy boot actually ran'
    $dryRun = Invoke-Script @($switchScript, '-DshHome', $degradedFixture.Home, '-TxnId', [string]$degradedSummary.txnId, '-DryRun')
    Assert-Equal 2 $dryRun.code 'verify-degraded: Switch DryRun refuses degraded evidence'
    Assert-Match $dryRun.text 'rehearsed|degraded|not promotable|cannot promote' 'verify-degraded: refusal explains terminal level'

    Write-Host '--- Scan: offline gate x observed host status matrix ---'
    $scanHome = Join-Path $tmp 'scan-home'
    $scanProfile = Join-Path $scanHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $scanProfile | Out-Null
    $names = @('compatible-skipped', 'compatible-clear', 'mismatch-skipped', 'mismatch-clear', 'unknown-skipped')
    $dormant = 'dormant-clear'
    $dependencies = [ordered]@{}
    foreach ($name in $names) { $dependencies[$name] = '1.0.0' }
    $dependencies[$dormant] = '1.0.0'
    $manifest = [ordered]@{
        name        = 'demo'
        dependencies = $dependencies
        dsh         = @{ profile = @{ bundles = $names } }
    }
    Set-Content -LiteralPath (Join-Path $scanProfile 'package.json') -Value ($manifest | ConvertTo-Json -Depth 8) -Encoding utf8
    Set-Content -LiteralPath (Join-Path $scanProfile 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    foreach ($name in @($names + $dormant)) {
        $packageDir = Join-Path $scanProfile "node_modules\$name"
        New-Item -ItemType Directory -Force -Path $packageDir | Out-Null
        $manifest = [ordered]@{ name = $name; version = '1.0.0' }
        if ($name -ne 'unknown-skipped') {
            $range = if ($name -like 'compatible-*') { '>=0.2.0 <0.3.0' } else { '>=0.3.0 <0.4.0' }
            $manifest.engines = @{ dsh = $range }
        }
        Set-Content -LiteralPath (Join-Path $packageDir 'package.json') -Value ($manifest | ConvertTo-Json -Depth 5) -Encoding utf8
    }
    $scanRun = With-Env @{
        FAKE_DUMP_SKIP_BUNDLES = (ConvertTo-Json -InputObject @('compatible-skipped', 'mismatch-skipped', 'unknown-skipped') -Compress)
        FAKE_DUMP_SKIP_LOOKALIKES = '1'
        FAKE_DUMP_SKIP_SUFFIX = $skipSuffix
    } {
        Invoke-Script @($scanScript, '-DshHome', $scanHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '5000')
    }
    $scanSummary = Read-RunSummary $scanRun
    $scanReportPath = Resolve-ReportLeaf $scanSummary $scanHome
    $scanReport = Read-JsonFile $scanReportPath
    Assert-Equal 0 $scanRun.code 'scan-host: scan completes'
    Assert-Truthy $scanReport.gatesOk 'scan-host: non-target skips do not fail the profile gate'
    Assert-Truthy $scanReport.profiles.demo.gate.degraded 'scan-host: profile gate records degradation'
    Assert-Equal 'NON_TARGET_BUNDLE_SKIPPED' $scanReport.profiles.demo.gate.reasonCode 'scan-host: scan has no target bundle'
    Assert-Equal 3 (Get-ItemCount $scanReport.profiles.demo.gate.skippedBundles) 'scan-host: exact skip lines only'
    $matrix = @(
        @('compatible-skipped', 'skipped', 'conflict', 'pending'),
        @('compatible-clear', 'not-skipped', 'consistent', 'hold'),
        @('mismatch-skipped', 'skipped', 'consistent', 'pending'),
        @('mismatch-clear', 'not-skipped', 'conflict', 'pending'),
        @('unknown-skipped', 'skipped', 'not-comparable', 'pending'),
        @($dormant, 'not-deployed', 'not-observed', 'hold')
    )
    foreach ($row in $matrix) {
        $dep = Find-Dependency $scanReport $row[0]
        Assert-Equal $row[1] $dep.hostStatus "scan-host: $($row[0]) hostStatus"
        Assert-Equal $row[2] $dep.evidenceStatus "scan-host: $($row[0]) evidenceStatus"
        Assert-Equal $row[3] $dep.decision "scan-host: $($row[0]) decision"
    }
    foreach ($name in @('compatible-skipped', 'mismatch-clear')) {
        $dep = Find-Dependency $scanReport $name
        Assert-Equal 'evidence-conflict' $dep.evidenceReason "scan-host: $name conflict reason"
        Assert-True (@($scanReport.pending | Where-Object { $_.item -eq $name -and $_.reasonKind -eq 'evidence-conflict' }).Count -eq 1) "scan-host: $name conflict enters pending"
    }
    $skippedConflict = @($scanReport.pending | Where-Object { $_.item -eq 'compatible-skipped' })[0]
    Assert-Match $skippedConflict.why 'host dump skipped this exact bundle' 'scan-host: observed skip explains the conflict'
    $loadedConflict = @($scanReport.pending | Where-Object { $_.item -eq 'mismatch-clear' })[0]
    Assert-Match $loadedConflict.why 'host loaded this exact bundle' 'scan-host: observed load explains the conflict'
    Assert-Match (@($loadedConflict.options) -join ' ') '进候选实测' 'scan-host: observed load points at candidate evidence, not a skip check'
    Assert-True (@($scanReport.pending | Where-Object { $_.item -eq 'unknown-skipped' -and $_.reasonKind -eq 'host-skipped' }).Count -eq 1) 'scan-host: unknown declaration plus observed skip enters pending'
    Assert-True (@($scanReport.pending | Where-Object { $_.item -eq $dormant }).Count -eq 0) 'scan-host: undeployed dependency is not treated as a loaded bundle'
    $compatibleSkip = Find-Dependency $scanReport 'compatible-skipped'
    Assert-Equal 'ok' $compatibleSkip.gate 'scan-host: conflict does not rewrite the offline gate'
    $mismatchSkip = Find-Dependency $scanReport 'mismatch-skipped'
    Assert-Equal 'version-mismatch' $mismatchSkip.gate 'scan-host: matching host evidence preserves offline mismatch'
    Assert-EvidenceDoesNotContain $scanReport.profiles.demo.gate @($skipSecret, $skipSuffix, 'C:\Users\host-secret') 'scan-host'
    if ($null -ne $scanReportPath) {
        $scanRaw = Get-Content -LiteralPath $scanReportPath -Raw
        Assert-True (-not $scanRaw.Contains($skipSecret)) 'scan-host: persisted JSON excludes skip secret'
        Assert-True (-not $scanRaw.Contains($skipSuffix)) 'scan-host: persisted JSON excludes raw skip suffix'
    } else {
        Assert-Truthy $false 'scan-host: persisted JSON exists for redaction assertions'
    }

    $timeoutRun = With-Env @{ FAKE_DUMP_MODE = 'hang' } {
        Invoke-Script @($scanScript, '-DshHome', $scanHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '1200')
    }
    $timeoutSummary = Read-RunSummary $timeoutRun
    $timeoutReport = Read-JsonFile (Resolve-ReportLeaf $timeoutSummary $scanHome)
    Assert-Equal 0 $timeoutRun.code 'scan-timeout: scan still completes'
    foreach ($name in $names) {
        $dep = Find-Dependency $timeoutReport $name
        Assert-Equal 'unknown' $dep.hostStatus "scan-timeout: $name hostStatus is unknown"
        Assert-Equal 'unavailable' $dep.evidenceStatus "scan-timeout: $name evidence is unavailable"
    }
    Assert-True (-not $timeoutReport.gatesOk) 'scan-timeout: host observation failure remains a gate failure'

    Write-Host '--- Boot: startup warning/failure evidence ---'
    $warningHome = Join-Path $tmp 'boot-warning-home'
    New-Item -ItemType Directory -Force -Path (Join-Path $warningHome 'profiles\demo') | Out-Null
    $warningLine = "startup warning: fatal error recovered; secret=$startupSecret; source=$startupAbsolute"
    $nonFatalActivation = 'warning: optional plugin did not activate; host continues with degraded functionality'
    $warningSpecs = ConvertTo-Json -InputObject @(@{ name = 'startup-warning.log'; lines = @($warningLine, $nonFatalActivation, 'startup info: healthy continuation') }) -Depth 5 -Compress
    $warning = Invoke-Probe {
        With-Env @{ FAKE_BOOT_STARTUP_LOGS = $warningSpecs } {
            Invoke-BootGate -DshHome $warningHome -Profile demo -DshCommand $stub -SettleSeconds 0
        }
    }
    Assert-True ($null -eq $warning.Error) "boot-warning: probe completes ($($warning.Error))"
    $warningEvidence = if ($null -ne $warning.Value) { ConvertTo-GateEvidence $warning.Value } else { $null }
    Assert-Truthy $warningEvidence.ok 'boot-warning: warning does not fail a healthy boot'
    Assert-Truthy $warningEvidence.degraded 'boot-warning: warning marks degraded evidence'
    Assert-Equal 1 (Get-ItemCount $warningEvidence.startupLogs) 'boot-warning: one startup log summary'
    $warningLog = Get-ItemAt $warningEvidence.startupLogs
    Assert-Equal 'startup-warning.log' $warningLog.file 'boot-warning: only basename is retained'
    Assert-Equal 'warning' $warningLog.status 'boot-warning: warning classification'
    Assert-Equal 2 $warningLog.warningCount 'boot-warning: warning and did-not-activate are non-fatal warnings'
    Assert-Equal 0 $warningLog.failureCount 'boot-warning: no startup failure count'
    Assert-EvidenceDoesNotContain $warningEvidence @($startupSecret, $startupAbsolute, $warningLine, $nonFatalActivation, 'C:\Users\host-secret') 'boot-warning'

    $failureHome = Join-Path $tmp 'boot-failure-home'
    New-Item -ItemType Directory -Force -Path (Join-Path $failureHome 'profiles\demo') | Out-Null
    $failureLine = "startup failed: plugin did not start; secret=$startupSecret; source=$startupAbsolute"
    $failureSpecs = ConvertTo-Json -InputObject @(@{ name = '..\startup-failed.log'; lines = @($failureLine) }) -Depth 5 -Compress
    $failure = Invoke-Probe {
        With-Env @{ FAKE_BOOT_STARTUP_LOGS = $failureSpecs } {
            Invoke-BootGate -DshHome $failureHome -Profile demo -DshCommand $stub -SettleSeconds 0
        }
    }
    Assert-True ($null -eq $failure.Error) "boot-failure: probe completes ($($failure.Error))"
    $failureEvidence = if ($null -ne $failure.Value) { ConvertTo-GateEvidence $failure.Value } else { $null }
    Assert-True (-not $failureEvidence.ok) 'boot-failure: startup failed fails the gate'
    Assert-Equal 'STARTUP_FAILED' $failureEvidence.reasonCode 'boot-failure: stable startup failure reason'
    $failureLog = Get-ItemAt $failureEvidence.startupLogs
    Assert-Equal 'startup-failed.log' $failureLog.file 'boot-failure: evidence basename cannot traverse'
    Assert-Equal 'failed' $failureLog.status 'boot-failure: failed classification'
    Assert-Equal 1 $failureLog.failureCount 'boot-failure: startup failure count'
    Assert-EvidenceDoesNotContain $failureEvidence @($startupSecret, $startupAbsolute, $failureLine, 'C:\Users\host-secret') 'boot-failure'

    $priorityHome = Join-Path $tmp 'boot-priority-home'
    New-Item -ItemType Directory -Force -Path (Join-Path $priorityHome 'profiles\demo') | Out-Null
    $prioritySpecs = ConvertTo-Json -InputObject @(@{ name = 'startup-priority.log'; lines = @($warningLine, $failureLine) }) -Depth 5 -Compress
    $priority = Invoke-Probe {
        With-Env @{ FAKE_BOOT_STARTUP_LOGS = $prioritySpecs } {
            Invoke-BootGate -DshHome $priorityHome -Profile demo -DshCommand $stub -SettleSeconds 0
        }
    }
    $priorityEvidence = if ($null -ne $priority.Value) { ConvertTo-GateEvidence $priority.Value } else { $null }
    Assert-True (-not $priorityEvidence.ok) 'boot-priority: startup failure takes precedence over warning'
    $priorityLog = Get-ItemAt $priorityEvidence.startupLogs
    Assert-Equal 'failed' $priorityLog.status 'boot-priority: failed is the aggregate status'
    Assert-Equal 1 $priorityLog.warningCount 'boot-priority: warning is still counted'
    Assert-Equal 1 $priorityLog.failureCount 'boot-priority: failure is still counted'
    Assert-EvidenceDoesNotContain $priorityEvidence @($startupSecret, $startupAbsolute, $warningLine, $failureLine) 'boot-priority'

    Write-Host '--- Boot: only this boot increment is startup evidence ---'
    $historyHome = Join-Path $tmp 'boot-history-home'
    $historyLogDir = Join-Path $historyHome 'logs'
    New-Item -ItemType Directory -Force -Path (Join-Path $historyHome 'profiles\demo'), $historyLogDir | Out-Null
    Set-Content -LiteralPath (Join-Path $historyLogDir 'old.log') -Value @('startup failed: stale failure from an earlier boot') -Encoding utf8
    $healthyAppend = ConvertTo-Json -InputObject @(@{ name = 'old.log'; lines = @('startup info: current boot healthy') }) -Depth 5 -Compress
    $history = Invoke-Probe {
        With-Env @{ FAKE_BOOT_APPEND_LOGS = $healthyAppend } {
            Invoke-BootGate -DshHome $historyHome -Profile demo -DshCommand $stub -SettleSeconds 0
        }
    }
    Assert-True ($null -eq $history.Error) "boot-history: probe completes ($($history.Error))"
    $historyEvidence = if ($null -ne $history.Value) { ConvertTo-GateEvidence $history.Value } else { $null }
    Assert-Truthy $historyEvidence.ok 'boot-history: a stale failure does not fail a healthy boot'
    Assert-Equal 0 ([int](Get-ItemAt $historyEvidence.startupLogs).failureCount) 'boot-history: stale failures are not counted'
    Assert-Equal 1 (Get-ItemCount $historyEvidence.startupLogs) 'boot-history: only touched logs are reported'

    $incrementalFailureHome = Join-Path $tmp 'boot-incremental-failure-home'
    $incrementalLogDir = Join-Path $incrementalFailureHome 'logs'
    New-Item -ItemType Directory -Force -Path (Join-Path $incrementalFailureHome 'profiles\demo'), $incrementalLogDir | Out-Null
    Set-Content -LiteralPath (Join-Path $incrementalLogDir 'old.log') -Value @('startup info: previous boot was healthy') -Encoding utf8
    $failureAppend = ConvertTo-Json -InputObject @(@{ name = 'old.log'; lines = @('startup failed: current boot failed') }) -Depth 5 -Compress
    $incrementalFailure = Invoke-Probe {
        With-Env @{ FAKE_BOOT_APPEND_LOGS = $failureAppend } {
            Invoke-BootGate -DshHome $incrementalFailureHome -Profile demo -DshCommand $stub -SettleSeconds 0
        }
    }
    $incrementalFailureEvidence = if ($null -ne $incrementalFailure.Value) { ConvertTo-GateEvidence $incrementalFailure.Value } else { $null }
    Assert-True (-not $incrementalFailureEvidence.ok) 'boot-increment: a new failure still fails the gate'
    Assert-Equal 'STARTUP_FAILED' $incrementalFailureEvidence.reasonCode 'boot-increment: new failure reason is stable'
    Assert-Equal 1 ([int](Get-ItemAt $incrementalFailureEvidence.startupLogs).failureCount) 'boot-increment: only the new failure is counted'

    $truncatedHome = Join-Path $tmp 'boot-truncated-home'
    $truncatedLogDir = Join-Path $truncatedHome 'logs'
    New-Item -ItemType Directory -Force -Path (Join-Path $truncatedHome 'profiles\demo'), $truncatedLogDir | Out-Null
    Set-Content -LiteralPath (Join-Path $truncatedLogDir 'old.log') -Value @('startup failed: stale long line that is longer than the replacement') -Encoding utf8
    $truncatedReplace = ConvertTo-Json -InputObject @(@{ name = 'old.log'; lines = @('startup warning: current boot degraded') }) -Depth 5 -Compress
    $truncated = Invoke-Probe {
        With-Env @{ FAKE_BOOT_REPLACE_LOGS = $truncatedReplace } {
            Invoke-BootGate -DshHome $truncatedHome -Profile demo -DshCommand $stub -SettleSeconds 0
        }
    }
    $truncatedEvidence = if ($null -ne $truncated.Value) { ConvertTo-GateEvidence $truncated.Value } else { $null }
    Assert-Truthy $truncatedEvidence.ok 'boot-truncate: replacement content is read from the start'
    Assert-Equal 1 ([int](Get-ItemAt $truncatedEvidence.startupLogs).warningCount) 'boot-truncate: current warning is counted'
    Assert-Equal 0 ([int](Get-ItemAt $truncatedEvidence.startupLogs).failureCount) 'boot-truncate: truncated-away failures are gone'

    $rotatedHome = Join-Path $tmp 'boot-rotated-home'
    $rotatedLogDir = Join-Path $rotatedHome 'logs'
    New-Item -ItemType Directory -Force -Path (Join-Path $rotatedHome 'profiles\demo'), $rotatedLogDir | Out-Null
    Set-Content -LiteralPath (Join-Path $rotatedLogDir 'old.log') -Value @('startup warning: previous file') -Encoding utf8
    $rotatedReplace = ConvertTo-Json -InputObject @(@{ name = 'old.log'; lines = @('startup failed: rotated file is current') }) -Depth 5 -Compress
    $rotated = Invoke-Probe {
        With-Env @{ FAKE_BOOT_REPLACE_LOGS = $rotatedReplace } {
            Invoke-BootGate -DshHome $rotatedHome -Profile demo -DshCommand $stub -SettleSeconds 0
        }
    }
    $rotatedEvidence = if ($null -ne $rotated.Value) { ConvertTo-GateEvidence $rotated.Value } else { $null }
    Assert-True (-not $rotatedEvidence.ok) 'boot-rotate: a rotated-in failure fails the gate'
    Assert-Equal 1 ([int](Get-ItemAt $rotatedEvidence.startupLogs).failureCount) 'boot-rotate: rotated content is classified once'

    Write-Host '--- Registry: fallback, attempts, successful-only cache, latest-tag core ---'
    $tokens = $null
    $parseErrors = $null
    $scanAst = [Management.Automation.Language.Parser]::ParseFile($scanScript, [ref]$tokens, [ref]$parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'registry-ast: Scan script parses'
    $highestTagAst = $scanAst.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-HighestTagVersion' }, $true)
    Assert-True ($null -ne $highestTagAst) 'registry-ast: Get-HighestTagVersion exists'
    if ($null -ne $highestTagAst) { . ([scriptblock]::Create($highestTagAst.Extent.Text)) }
    Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Registry.psm1') -Force
    $script:RegistryCalls = [System.Collections.Generic.List[string]]::new()
    $script:RegistryHandler = $null
    $querier = {
        param($Registry, $Uri, $TimeoutMs)
        $script:RegistryCalls.Add([string]$Uri)
        return & $script:RegistryHandler $Uri
    }
    $now = { [DateTimeOffset]'2026-11-23T00:00:00Z' }

    $script:RegistryCalls.Clear()
    $script:RegistryHandler = {
        param($Uri)
        if (([uri]$Uri).Host -eq 'registry.npmjs.org') { throw 'fixture npmjs unavailable' }
        return [pscustomobject]@{ latest = '1.2.3'; next = '2.0.0-beta.1' }
    }
    $registryRows = @(Invoke-AutoUpgradeRegistryScan -Packages @('demo-plugin', 'demo-plugin') -BudgetMs 10000 -NowUtc $now -RegistryQuerier $querier)
    $registry = $registryRows[0]
    Assert-Equal 'npmmirror' $registry.selectedRegistry 'registry-fallback: mirror selected after npmjs failure'
    Assert-Equal 2 (Get-ItemCount $registry.attempts) 'registry-fallback: both attempts recorded'
    $attempt0 = Get-ItemAt $registry.attempts
    $attempt1 = Get-ItemAt $registry.attempts 1
    Assert-Equal 'npmjs' $attempt0.registry 'registry-fallback: npmjs is first attempt'
    Assert-True (-not $attempt0.ok) 'registry-fallback: npmjs failure recorded'
    Assert-Equal 'npmmirror' $attempt1.registry 'registry-fallback: mirror is second attempt'
    Assert-Truthy $attempt1.ok 'registry-fallback: mirror success recorded'
    Assert-Equal '1.2.3' $registry.tags.latest 'registry-fallback: mirror tags returned'
    Assert-Equal 2 $script:RegistryCalls.Count 'registry-fallback: exactly two HTTP calls'
    Assert-Truthy $registryRows[1].cacheHit 'registry-cache: successful result is cached within the bounded scan'
    Assert-Equal 2 $script:RegistryCalls.Count 'registry-cache: cache hit performs no HTTP call'

    $script:RegistryCalls.Clear()
    $script:RegistryHandler = {
        param($Uri)
        if (([uri]$Uri).Host -ne 'registry.npmjs.org') { throw 'mirror must not be called after primary success' }
        return [pscustomobject]@{ latest = '1.2.3'; next = '2.0.0-beta.1' }
    }
    $primary = @(Invoke-AutoUpgradeRegistryScan -Packages @('demo-plugin') -BudgetMs 10000 -NowUtc $now -RegistryQuerier $querier)[0]
    Assert-Equal 'npmjs' $primary.selectedRegistry 'registry-primary: npmjs success needs no mirror'
    Assert-Equal 1 (Get-ItemCount $primary.attempts) 'registry-primary: one attempt'
    Assert-Equal 1 $script:RegistryCalls.Count 'registry-primary: one HTTP call'

    $script:RegistryCalls.Clear()
    $script:RegistryHandler = { param($Uri) throw 'fixture registry unavailable' }
    $unavailable = @(Invoke-AutoUpgradeRegistryScan -Packages @('demo-plugin') -BudgetMs 10000 -NowUtc $now -RegistryQuerier $querier)[0]
    Assert-Equal $null $unavailable.tags 'registry-unavailable: all failures return no tags'
    Assert-Equal 2 (Get-ItemCount $unavailable.attempts) 'registry-unavailable: both failed attempts recorded'
    Assert-Equal 2 $script:RegistryCalls.Count 'registry-unavailable: both registries called'
    $script:RegistryHandler = {
        param($Uri)
        if (([uri]$Uri).Host -eq 'registry.npmjs.org') { throw 'fixture npmjs still unavailable' }
        return [pscustomobject]@{ latest = '1.2.3'; next = '2.0.0-beta.1' }
    }
    $recovered = @(Invoke-AutoUpgradeRegistryScan -Packages @('demo-plugin') -BudgetMs 10000 -NowUtc $now -RegistryQuerier $querier)[0]
    Assert-True (-not $recovered.cacheHit) 'registry-retry: a new bounded scan does not reuse an earlier failure'
    Assert-Equal 4 $script:RegistryCalls.Count 'registry-retry: recovery retries both registries'
    Assert-Equal '1.2.3' $recovered.tags.latest 'registry-retry: recovered mirror result returned'
    Assert-Equal 2 (Get-ItemCount $recovered.attempts) 'registry-retry: fresh attempts are recorded'

    $mixedTags = [pscustomobject]@{ latest = '1.2.3'; next = '2.0.0-beta.1'; rc = '1.9.0-rc.1' }
    Assert-Equal '2.0.0-beta.1' (Get-HighestTagVersion -Tags $mixedTags) 'core-highest-tag: highest prerelease remains selectable'
    $prereleaseOnly = [pscustomobject]@{ latest = '0.3.0-beta.1'; next = '0.4.0-rc.1' }
    Assert-Equal '0.4.0-rc.1' (Get-HighestTagVersion -Tags $prereleaseOnly) 'core-highest-tag: prerelease-only tags retain highest-tag behavior'
    $hostRange = '>=0.2.0-rc.1 <0.3.0-0'
    foreach ($version in @('0.2.2-alpha.2', '0.2.2-rc.1', '0.2.1')) {
        Assert-True (Test-SemVerRange -Version $version -Range $hostRange) "host-range: $version remains compatible"
    }
    foreach ($version in @('0.2.0-rc.0', '0.3.0', '0.3.0-alpha.1')) {
        Assert-True (-not (Test-SemVerRange -Version $version -Range $hostRange)) "host-range: $version remains outside the host interval"
    }

    $onlineHome = Join-Path $tmp 'online-home'
    New-Item -ItemType Directory -Force -Path (Join-Path $onlineHome 'profiles\demo\node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $onlineHome 'profiles\demo\package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $onlineHome 'profiles\demo\cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $onlineHome 'profiles\demo\node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.0.0","engines":{"dsh":">=0.2.0 <0.3.0"}}' -Encoding utf8
    $registryDriver = Join-Path $tmp 'registry-driver.ps1'
    @'
param([string]$ScanPath, [string]$HomeDir, [string]$DshCommand, [string]$Scenario, [string]$CallLog)
$ErrorActionPreference = 'Stop'
# The production transport is a millisecond-bounded HttpClient, so the old
# `function Invoke-RestMethod` shim can no longer intercept it. Inject the fake at the
# documented RegistryQuerier seam instead: same call log, same assertions, no network.
$fakeQuerier = {
    param($Registry, $Uri, $TimeoutMs)
    Add-Content -LiteralPath $CallLog -Value "$Uri|$TimeoutMs" -Encoding utf8
    $hostName = ([uri]$Uri).Host
    if ($Scenario -eq 'all-fail') { throw "fixture $hostName unavailable" }
    if ($hostName -eq 'registry.npmjs.org') { throw 'fixture npmjs unavailable' }
    if ($hostName -ne 'registry.npmmirror.com') { throw "unexpected registry $hostName" }
    if ($Uri -match 'demo-plugin') {
        if ($Scenario -eq 'no-update') { return [pscustomobject]@{ latest = '1.0.0'; next = '1.0.0' } }
        return [pscustomobject]@{ latest = '1.1.0'; next = '2.0.0-beta.1' }
    }
    if ($Scenario -eq 'prerelease-only') {
        return [pscustomobject]@{ latest = '0.3.0-beta.1'; next = '0.4.0-rc.1' }
    }
    return [pscustomobject]@{ latest = '0.2.3'; next = '0.4.0-beta.1'; rc = '0.3.0-rc.1' }
}
& $ScanPath -DshHome $HomeDir -Profiles demo -Online -NoSnapshot -DshCommand $DshCommand -DumpTimeoutMs 5000 -RegistryQuerier $fakeQuerier
'@ | Set-Content -LiteralPath $registryDriver -Encoding utf8

    function Invoke-OnlineRegistryScenario {
        param([string]$Scenario)
        $callLog = Join-Path $tmp "registry-$Scenario.calls"
        $run = Invoke-Script @($registryDriver, '-ScanPath', $scanScript, '-HomeDir', $onlineHome, '-DshCommand', $stub, '-Scenario', $Scenario, '-CallLog', $callLog)
        $summary = Read-RunSummary $run
        $report = Read-JsonFile (Resolve-ReportLeaf $summary $onlineHome)
        return [pscustomobject]@{ Run = $run; Summary = $summary; Report = $report; Calls = @((Get-Content -LiteralPath $callLog -ErrorAction SilentlyContinue)) }
    }

    function Assert-FallbackOrderPerPackage {
        param([string[]]$Calls, [string]$Prefix)
        $coreCalls = @($Calls | Where-Object { $_ -notmatch 'demo-plugin' })
        $pluginCalls = @($Calls | Where-Object { $_ -match 'demo-plugin' })
        foreach ($entry in @(@('core', $coreCalls), @('plugin', $pluginCalls))) {
            $packageCalls = @($entry[1])
            Assert-Equal 2 $packageCalls.Count "$Prefix`: $($entry[0]) has npmjs and mirror attempts"
            Assert-Match (Get-ItemAt $packageCalls) 'registry\.npmjs\.org' "$Prefix`: $($entry[0]) npmjs is first"
            Assert-Match (Get-ItemAt $packageCalls 1) 'registry\.npmmirror\.com' "$Prefix`: $($entry[0]) mirror is second"
        }
    }

    $onlineHighest = Invoke-OnlineRegistryScenario 'highest-tag-fallback'
    Assert-Equal 0 $onlineHighest.Run.code 'online-highest-tag: scan completes with mirror'
    Assert-Equal 4 $onlineHighest.Calls.Count 'online-highest-tag: core and plugin each fall back to mirror'
    Assert-FallbackOrderPerPackage $onlineHighest.Calls 'online-highest-tag'
    $corePending = @($onlineHighest.Report.pending | Where-Object { $_.item -eq 'DSH core' })[0]
    Assert-Equal 'core-update-available' $corePending.reasonKind 'online-highest-tag: core update has stable reasonKind'
    Assert-Equal 'latest-tag' $corePending.selectionPolicy 'online-highest-tag: core policy follows the default install tag'
    Assert-Equal $true $corePending.includePrerelease 'online-highest-tag: core prerelease inclusion is explicit'
    Assert-Equal 'latest' $corePending.pickedTag 'online-highest-tag: core picked tag is auditable'
    Assert-Equal '0.2.3' $corePending.pickedVersion 'online-highest-tag: the recommended version is explicit'
    Assert-Equal '0.4.0-beta.1' $corePending.availableTags.next 'online-highest-tag: the highest tag is still recorded for audit'
    Assert-Match $corePending.why 'only recorded, not recommended' 'online-highest-tag: the un-recommended higher tag is named'
    Assert-Match $corePending.why '0\.2\.3' 'online-highest-tag: the default-install tag is the core candidate'
    Assert-Equal 3 @($corePending.options).Count 'online-highest-tag: core offers three concrete choices'
    Assert-Match @($corePending.options)[0] '禁用不兼容插件' 'online-highest-tag: the unblocking choice is listed first'
    Assert-Match @($corePending.options)[0] 'IsolateBundles' 'online-highest-tag: the unblocking choice names the command that performs it'
    $plugin = Find-Dependency $onlineHighest.Report 'demo-plugin'
    Assert-Equal '1.1.0' $plugin.latest 'online-highest-tag: plugin still uses npm latest'
    Assert-Equal 'npm-latest' $plugin.selectionPolicy 'online-highest-tag: plugin policy differs explicitly from core'
    Assert-Equal 'latest' $plugin.pickedTag 'online-highest-tag: plugin picked tag is auditable'
    Assert-Equal $true $plugin.updateAvailable 'N10: a checked newer latest is explicitly updateAvailable=true'

    $onlineNoUpdate = Invoke-OnlineRegistryScenario 'no-update'
    Assert-Equal 0 $onlineNoUpdate.Run.code 'N10: a checked current plugin completes normally'
    $currentPlugin = Find-Dependency $onlineNoUpdate.Report 'demo-plugin'
    Assert-Equal $false $currentPlugin.updateAvailable 'N10: a checked same-version latest is explicitly updateAvailable=false'
    Assert-Equal 'latest' $currentPlugin.pickedTag 'N10: a checked no-update result still records the picked tag'

    $onlineFailure = Invoke-OnlineRegistryScenario 'all-fail'
    Assert-Equal 0 $onlineFailure.Run.code 'online-unavailable: scan completes with unavailable registry evidence'
    Assert-Equal 4 $onlineFailure.Calls.Count 'online-unavailable: both registries attempted for core and plugin'
    Assert-FallbackOrderPerPackage $onlineFailure.Calls 'online-unavailable'
    $failedCore = @($onlineFailure.Report.pending | Where-Object { $_.item -eq 'DSH core' -and $_.reasonKind -eq 'registry-unavailable' })[0]
    Assert-True ($null -ne $failedCore) 'online-unavailable: core registry failure enters pending'
    Assert-Equal 'registry-unavailable' $failedCore.reasonKind 'online-unavailable: stable failure reasonKind'
    $failedPlugin = @($onlineFailure.Report.pending | Where-Object { $_.item -eq 'demo-plugin' -and $_.reasonKind -eq 'registry-unavailable' })[0]
    Assert-True ($null -ne $failedPlugin) 'online-unavailable: plugin registry failure also enters pending'
    $failedDependency = Find-Dependency $onlineFailure.Report 'demo-plugin'
    Assert-True ($null -eq $failedDependency.updateAvailable) 'N10: a failed registry check is updateAvailable=null, not false'
    Assert-True ($null -eq $failedDependency.pickedTag) 'N10: a failed registry check cannot claim a picked tag'

    $onlinePrerelease = Invoke-OnlineRegistryScenario 'prerelease-only'
    Assert-Equal 0 $onlinePrerelease.Run.code 'online-prerelease-only: scan completes with prerelease-only core tags'
    Assert-Equal 4 $onlinePrerelease.Calls.Count 'online-prerelease-only: core and plugin each use both registries'
    Assert-FallbackOrderPerPackage $onlinePrerelease.Calls 'online-prerelease-only'
    $prereleaseCore = @($onlinePrerelease.Report.pending | Where-Object { $_.item -eq 'DSH core' })[0]
    Assert-Equal 'core-update-available' $prereleaseCore.reasonKind 'online-prerelease-only: highest prerelease remains an update'
    Assert-Equal 'latest-tag' $prereleaseCore.selectionPolicy 'online-prerelease-only: a prerelease latest tag is still the default-install tag'
    Assert-Equal $true $prereleaseCore.includePrerelease 'online-prerelease-only: prerelease inclusion remains explicit'
    Assert-Equal 'latest' $prereleaseCore.pickedTag 'online-prerelease-only: the latest tag is picked, not the highest rc'
    Assert-Equal '0.3.0-beta.1' $prereleaseCore.pickedVersion 'online-prerelease-only: the recommended version is explicit'
    Assert-Equal '0.4.0-rc.1' $prereleaseCore.availableTags.next 'online-prerelease-only: the higher rc tag is recorded'
    Assert-Match $prereleaseCore.why '0\.3\.0-beta\.1' 'online-prerelease-only: the latest tag decides the candidate'
} finally {
    foreach ($name in @('FAKE_DUMP_SKIP_BUNDLES', 'FAKE_DUMP_SKIP_STREAM', 'FAKE_DUMP_SKIP_SUFFIX', 'FAKE_DUMP_SKIP_LOOKALIKES', 'FAKE_DUMP_MODE', 'FAKE_BOOT_RECORD_HOME', 'FAKE_BOOT_STARTUP_LOGS', 'FAKE_BOOT_STARTUP_LOG_ROOT', 'FAKE_BOOT_APPEND_LOGS', 'FAKE_BOOT_REPLACE_LOGS')) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
}

Write-Host "`nASSERTIONS: $script:Assertions"
if ($script:Failures.Count) {
    foreach ($failure in $script:Failures) { Write-Host "FAIL: $failure" }
    Write-Host "FAIL host compatibility: $($script:Failures.Count)/$script:Assertions assertions failed"
    exit 1
}
Write-Host "PASS host compatibility ($script:Assertions assertions)"


