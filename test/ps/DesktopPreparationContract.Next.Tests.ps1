#Requires -Version 7.4
# Real Prepare output is fed directly to Resume: backup.path and preparedBackupHash are
# deliberately NOT supplemented by this fixture. All lifecycle operations use a file-backed
# fake adapter; no real Electron, DSH Desktop, installer or production profile is contacted.
# preparationApplied=true is accompanied by an explicit expected-identity approval contract:
#   preparationApproval = { approvedBy, approvedAt, expectedLiveIdentity }
# The expected production behavior is to accept that approved transition, not arbitrary drift.
# Run: pwsh -File test/ps/DesktopPreparationContract.Next.Tests.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-desktop-preparation-contract-' + [guid]::NewGuid().ToString('n'))
$null = New-Item -ItemType Directory -Force -Path $tmp
$testUser = 'desktop-preparation-contract'
$testAppData = Join-Path $tmp 'appdata'
$null = New-Item -ItemType Directory -Force -Path $testAppData
$oldUser = $env:USERNAME
$oldAppData = $env:APPDATA
$oldAdapter = $env:AUTO_UPGRADE_DESKTOP_RESUME_ADAPTER
$oldControl = $env:AUTO_UPGRADE_DESKTOP_RESUME_CONTROL
$env:USERNAME = $testUser
$env:APPDATA = $testAppData

function Get-ContractTextHash {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}

function ConvertTo-ContractJson {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    return ($Value | ConvertTo-Json -Depth 80 -Compress)
}

function Save-ContractJson {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][AllowNull()][object]$Value)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Force -Path $parent }
    [System.IO.File]::WriteAllText($Path, (ConvertTo-ContractJson $Value), [System.Text.UTF8Encoding]::new($false))
}

function Get-ContractRunJson {
    param([Parameter(Mandatory = $true)][AllowNull()][object]$Run)
    if ($null -eq $Run -or $null -eq $Run.json) { return $null }
    $parsed = $Run.json
    for ($i = 0; $i -lt 4; $i++) {
        if ($parsed -is [string]) {
            if ([string]::IsNullOrWhiteSpace($parsed)) { return $null }
            try { $parsed = $parsed | ConvertFrom-Json } catch { return $null }
            continue
        }
        if (@($parsed.PSObject.Properties.Name) -contains 'json' -and $parsed.json -is [string]) { $parsed = $parsed.json; continue }
        break
    }
    return $parsed
}

function Invoke-ContractScript {
    param([Parameter(Mandatory = $true)][string]$ScriptPath, [Parameter(Mandatory = $true)][string[]]$ArgumentList)
    $run = Invoke-Script -Arguments (@($ScriptPath) + @($ArgumentList))
    $json = $run.json
    try {
        $wholeOutput = $run.text | ConvertFrom-Json
        if ($null -ne $wholeOutput) { $json = $run.text.Trim() }
    } catch { }
    return [pscustomobject]@{ code = $run.code; json = $json; text = $run.text; stderr = $run.text }
}

function Get-ContractTextIdentity {
    param(
        [Parameter(Mandatory = $true)][string]$CoreVersion,
        [Parameter(Mandatory = $true)][string]$PackageJson,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$CordisPatch,
        [Parameter(Mandatory = $true)][string[]]$Roster
    )
    $sortedRoster = @($Roster | Sort-Object -CaseSensitive)
    return [ordered]@{
        coreVersion = $CoreVersion
        manifestSha256 = Get-ContractTextHash $PackageJson
        patchSha256 = Get-ContractTextHash $CordisPatch
        nodeModulesSha256 = Get-ContractTextHash '<absent>'
        rosterSha256 = Get-ContractTextHash (ConvertTo-Json -InputObject ([string[]]$sortedRoster) -Compress)
    }
}

function New-ContractFixture {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][ValidateSet('committed', 'committed-degraded')][string]$TerminalState)
    $fixtureRoot = Join-Path $tmp $Name
    $dshHome = Join-Path $fixtureRoot 'home'
    $profile = Join-Path $dshHome 'profiles\desktop'
    $rehearsalWork = Join-Path $fixtureRoot 'rehearsal-work'
    $output = Join-Path $fixtureRoot 'prepared'
    $control = Join-Path $fixtureRoot 'adapter-control'
    $null = New-Item -ItemType Directory -Force -Path $profile, $rehearsalWork, $control

    $roster = @('@deepseek-ai/dsh-base', 'dsh-auto-upgrade', 'test-alpha')
    $package = (@{
        name = 'desktop'; private = $true
        dependencies = [ordered]@{ 'test-alpha' = '1.0.0'; 'dsh-auto-upgrade' = '0.1.5-agent.4' }
        dsh = @{ profile = @{ bundles = $roster } }
    } | ConvertTo-Json -Depth 10 -Compress)
    $initialPatch = "# desktop preparation contract`n- insert: []`n"
    [System.IO.File]::WriteAllText((Join-Path $profile 'package.json'), $package, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $profile 'cordis.patch.yml'), $initialPatch, [System.Text.UTF8Encoding]::new($false))
    $sourceIdentity = Get-ContractTextIdentity -CoreVersion '0.1.5' -PackageJson $package -CordisPatch $initialPatch -Roster $roster

    @'
- id: alpha-entry
  name: 'test-alpha'
- id: auto-upgrade-entry
  name: 'dsh-auto-upgrade'
'@ | Set-Content -LiteralPath (Join-Path $rehearsalWork 'dump.stdout.log') -Encoding UTF8
    $plan = [ordered]@{
        schemaVersion = 1
        kind = 'desktop-roster-rehearsal'
        terminal = $TerminalState
        targetCoreVersion = '0.1.6'
        sourceProfile = 'desktop'
        workDirectory = $rehearsalWork
        sourceIdentity = $sourceIdentity
        bundles = @(
            [ordered]@{ name = '@deepseek-ai/dsh-base'; version = '0.1.5'; decision = 'enable'; reason = 'platform' },
            [ordered]@{ name = 'test-alpha'; version = '1.0.0'; decision = 'enable'; reason = 'verified' },
            [ordered]@{ name = 'dsh-auto-upgrade'; version = '0.1.5-agent.4'; decision = 'enable'; reason = 'verified' }
        )
    }
    $planPath = Join-Path $dshHome 'auto-upgrade\desktop-rehearsal\desktop-roster-plan.latest.json'
    Save-ContractJson $planPath $plan

    $prepareScript = Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopPrepare.ps1'
    $prepare = Invoke-ContractScript -ScriptPath $prepareScript -ArgumentList @(
        '-DshHome', $dshHome, '-Profile', 'desktop', '-PlanPath', $planPath, '-OutputRoot', $output
    )
    $prepareJson = Get-ContractRunJson $prepare
    if ([string]$prepare.code -ne '0') { throw "fixture setup failed in real DesktopPrepare for $Name (exit=$($prepare.code)): $($prepare.text)" }
    $hasPrepareOk = $false
    if ($null -ne $prepareJson) { $hasPrepareOk = @($prepareJson.PSObject.Properties.Name) -contains 'ok' }
    if (-not $hasPrepareOk) { throw "real DesktopPrepare emitted no ok property for $Name (type=$($prepareJson.GetType().FullName); properties=$(@($prepareJson.PSObject.Properties.Name) -join ',')): $($prepare.text)" }
    if ($prepareJson.ok -ne $true) { throw "real DesktopPrepare returned not-ok for $Name`: $($prepare.text)" }
    $pendingPath = [string]$prepareJson.pending
    $pending = Get-Content -LiteralPath $pendingPath -Raw | ConvertFrom-Json
    # Feed the real Prepare DTO directly to Resume. The fixture never supplements
    # backup.path or preparedBackupHash; after N9 both must come from Prepare itself.

    $adapterState = [ordered]@{
        liveIdentity = $sourceIdentity
        coreVersion = '0.1.5'
        enabledBundles = @('@deepseek-ai/dsh-base', 'dsh-auto-upgrade', 'test-alpha')
        hostStopped = $false
        log = @()
    }
    Save-ContractJson (Join-Path $control 'state.json') $adapterState
    return [pscustomobject]@{
        Name = $Name
        Home = $dshHome
        Output = $output
        PendingPath = $pendingPath
        Pending = $pending
        Control = $control
        StatePath = (Join-Path $control 'state.json')
        InitialPatch = $initialPatch
        PackageJson = $package
        Roster = $roster
        SourceIdentity = $sourceIdentity
    }
}

$adapterPath = Join-Path $tmp 'FakeDesktopPreparationAdapter.psm1'
@'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Get-FakeControl { return $env:AUTO_UPGRADE_DESKTOP_RESUME_CONTROL }
function Read-FakeState {
    $path = Join-Path (Get-FakeControl) 'state.json'
    return [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
}
function Save-FakeState($State) {
    $path = Join-Path (Get-FakeControl) 'state.json'
    [System.IO.File]::WriteAllText($path, ($State | ConvertTo-Json -Depth 40 -Compress), [System.Text.UTF8Encoding]::new($false))
}
function Add-FakeLog([string]$Op, [AllowNull()][object]$Detail) {
    $path = Join-Path (Get-FakeControl) 'log.jsonl'
    $line = @{ op = $Op; detail = $Detail } | ConvertTo-Json -Depth 30 -Compress
    [System.IO.File]::AppendAllText($path, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}
function New-DesktopResumeAdapter {
    param([hashtable]$Configuration)
    $adapter = @{}
    $adapter['GetLiveIdentity'] = {
        $state = Read-FakeState
        $identity = [ordered]@{}
        foreach ($name in @('manifestSha256', 'patchSha256', 'nodeModulesSha256', 'rosterSha256')) {
            $identity[$name] = [string]$state.liveIdentity.$name
        }
        $identity['coreVersion'] = [string]$state.coreVersion
        return [pscustomobject]$identity
    }.GetNewClosure()
    $adapter['GetEnabledSet'] = { return ,@((Read-FakeState).enabledBundles) }.GetNewClosure()
    $adapter['StopHost'] = {
        Add-FakeLog 'StopHost' $null
        $state = Read-FakeState
        $state.hostStopped = $true
        Save-FakeState $state
        return @{ ok = $true; expectedFailureCode = 2; observedFailureCode = 2 }
    }.GetNewClosure()
    $adapter['StartHost'] = {
        Add-FakeLog 'StartHost' $null
        $state = Read-FakeState
        $state.hostStopped = $false
        Save-FakeState $state
        return @{ ok = $true }
    }.GetNewClosure()
    $adapter['ProbeHost'] = {
        Add-FakeLog 'ProbeHost' $null
        return @{ ok = $true; capabilities = @('live-activation-v1'); pluginEnabled = $true }
    }.GetNewClosure()
    $adapter['CommitEnabledSet'] = {
        param($context)
        Add-FakeLog 'CommitEnabledSet' @{ stage = $context.phase; newEnabled = @($context.enabledBundles) }
        $state = Read-FakeState
        $state.enabledBundles = @($context.enabledBundles)
        Save-FakeState $state
        return @{ ok = $true }
    }.GetNewClosure()
    $adapter['RollbackCore'] = {
        param($reason)
        Add-FakeLog 'RollbackCore' @{ reason = $reason }
        return @{ ok = $true }
    }.GetNewClosure()
    $adapter['DetectConcurrentHost'] = { return @{ detected = $false } }.GetNewClosure()
    return $adapter
}
Export-ModuleMember -Function New-DesktopResumeAdapter, Get-FakeControl, Read-FakeState, Save-FakeState, Add-FakeLog
'@ | Set-Content -LiteralPath $adapterPath -Encoding UTF8

function Invoke-ContractResume {
    param([Parameter(Mandatory = $true)][pscustomobject]$Fixture, [Parameter(Mandatory = $true)][ValidateSet('begin', 'resume')][string]$Mode, [Parameter(Mandatory = $true)][string]$Now)
    $env:AUTO_UPGRADE_DESKTOP_RESUME_ADAPTER = $adapterPath
    $env:AUTO_UPGRADE_DESKTOP_RESUME_CONTROL = $Fixture.Control
    $recordPath = Join-Path $Fixture.Output 'resume.json'
    $argumentList = @('-DshHome', $Fixture.Home, '-Profile', 'desktop', '-PendingPath', $Fixture.PendingPath, '-AdapterPath', $adapterPath, '-RecordPath', $recordPath)
    if ($Mode -eq 'resume') {
        $record = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json
        $argumentList += @('-Resume', '-ExpectedRevision', [string]$record.revision)
    }
    return Invoke-ContractScript -ScriptPath (Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopResume.ps1') -ArgumentList $argumentList
}

function Update-ContractLiveState {
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$Fixture,
        [Parameter(Mandatory = $true)][AllowNull()][object]$Identity,
        [Parameter(Mandatory = $true)][string]$CoreVersion,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$EnabledBundles
    )
    $state = Get-Content -LiteralPath $Fixture.StatePath -Raw | ConvertFrom-Json
    $state.liveIdentity = $Identity
    $state.coreVersion = $CoreVersion
    $state.enabledBundles = @($EnabledBundles)
    Save-ContractJson $Fixture.StatePath $state
}

function Read-ContractRecord {
    param([Parameter(Mandatory = $true)][pscustomobject]$Fixture)
    $recordPath = Join-Path $Fixture.Output 'resume.json'
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) { return $null }
    return Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json
}

function Invoke-ContractBlock {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][scriptblock]$Body)
    Write-Host "`n--- $Name ---" -ForegroundColor Cyan
    try { & $Body }
    catch { Assert-True $false "unhandled $Name error: $($_.Exception.Message)`n$($_.ScriptStackTrace)" }
}

try {
    Invoke-ContractBlock 'real committed-degraded Prepare output resumes without DTO supplementation' {
        $fixture = New-ContractFixture -Name 'degraded' -TerminalState 'committed-degraded'
        $begin = Invoke-ContractResume -Fixture $fixture -Mode 'begin' -Now '2026-11-17T00:01:00Z'
        $beginJson = Get-ContractRunJson $begin
        Assert-Equal 0 $begin.code "degraded: Resume consumes real Prepare output and accepts committed-degraded (reason: $($beginJson.reasonCode); stderr: $($begin.stderr))"
        if ($begin.code -ne 0) { return }
        Update-ContractLiveState -Fixture $fixture -Identity $fixture.SourceIdentity -CoreVersion '0.1.6' -EnabledBundles @('@deepseek-ai/dsh-base', 'test-alpha', 'dsh-auto-upgrade')
        $resumed = Invoke-ContractResume -Fixture $fixture -Mode 'resume' -Now '2026-11-17T00:02:00Z'
        $resumedJson = Get-ContractRunJson $resumed
        Assert-Equal 0 $resumed.code "degraded: approved fake adapter lifecycle reaches final success (reason: $($resumedJson.reasonCode); stderr: $($resumed.stderr))"
        Assert-True ([bool]$resumedJson.ok) 'degraded: final Resume JSON reports success'
    }

    Invoke-ContractBlock 'approved empty-set preparation and its expected patch identity transition resume' {
        $fixture = New-ContractFixture -Name 'approved-preparation' -TerminalState 'committed'
        $approvedPatch = @'
schema: cordis-patch-v1
patches:
  - target: cordis.plugin.entry
    enabledBundles: [@deepseek-ai/dsh-auto-upgrade]
'@
        $expectedIdentity = Get-ContractTextIdentity -CoreVersion '0.1.5' -PackageJson $fixture.PackageJson -CordisPatch $approvedPatch -Roster $fixture.Roster
        $pending = Get-Content -LiteralPath $fixture.PendingPath -Raw | ConvertFrom-Json
        $disableNames = @($pending.disable | ForEach-Object { $_.name })
        $batchNames = @($pending.enableBatches | ForEach-Object { $_.bundles })
        Assert-True ($disableNames -contains 'dsh-auto-upgrade') 'N10: real Prepare disables the orchestrator as well as third-party bundles'
        Assert-True ($batchNames -contains 'dsh-auto-upgrade') 'N10: real Prepare keeps the orchestrator in a restore batch'
        Assert-True (-not [bool]$pending.orchestratorStaysEnabled) 'N10: Preparation DTO cannot claim that the orchestrator stays enabled'
        $pending.preparationApplied = $true
        $pending | Add-Member -MemberType NoteProperty -Name preparationApproval -Value ([pscustomobject]@{
            approvedBy = 'desktop-preparation-contract-explicit-approval'
            approvedAt = '2026-11-17T00:00:30Z'
            expectedLiveIdentity = $expectedIdentity
        })
        Save-ContractJson $fixture.PendingPath $pending

        $begin = Invoke-ContractResume -Fixture $fixture -Mode 'begin' -Now '2026-11-17T00:03:00Z'
        $beginJson = Get-ContractRunJson $begin
        Assert-Equal 0 $begin.code "approved preparation: real Prepare DTO and explicit preparationApproval are accepted (reason: $($beginJson.reasonCode); stderr: $($begin.stderr))"
        if ($begin.code -ne 0) { return }
        $record = Read-ContractRecord $fixture
        Assert-True ([bool]$record.preparationApplied) 'approved preparation: durable Resume record preserves preparationApplied=true'
        Update-ContractLiveState -Fixture $fixture -Identity $expectedIdentity -CoreVersion '0.1.6' -EnabledBundles @()
        $resumed = Invoke-ContractResume -Fixture $fixture -Mode 'resume' -Now '2026-11-17T00:04:00Z'
        $resumedJson = Get-ContractRunJson $resumed
        Assert-Equal 0 $resumed.code "approved preparation: expected patch identity transition is not LIVE_IDENTITY_DRIFT (reason: $($resumedJson.reasonCode); stderr: $($resumed.stderr))"
        Assert-True ([bool]$resumedJson.ok) 'approved preparation: final Resume JSON reports success'
        $logPath = Join-Path $fixture.Control 'log.jsonl'
        $commits = @(if (Test-Path -LiteralPath $logPath) {
            Get-Content -LiteralPath $logPath | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.op -eq 'CommitEnabledSet' -and $_.detail.stage -eq 'baseline' }
        })
        Assert-True ($commits.Count -gt 0) 'approved preparation: empty-set baseline was actually committed'
        if ($commits.Count -gt 0) { Assert-Equal 0 @($commits[0].detail.newEnabled).Count 'approved preparation: baseline enabled set is empty' }
        $restoreCommits = @(if (Test-Path -LiteralPath $logPath) {
            Get-Content -LiteralPath $logPath | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.op -eq 'CommitEnabledSet' -and $_.detail.stage -ne 'baseline' }
        })
        $restoredNames = @($restoreCommits | ForEach-Object { $_.detail.newEnabled })
        Assert-True ($restoredNames -contains 'dsh-auto-upgrade') 'N10: an external Resume batch restores the orchestrator after the empty baseline'
    }

    Invoke-ContractBlock 'unapproved live patch drift is still rejected before mutation' {
        $fixture = New-ContractFixture -Name 'unapproved-drift' -TerminalState 'committed'
        $begin = Invoke-ContractResume -Fixture $fixture -Mode 'begin' -Now '2026-11-17T00:05:00Z'
        $beginJson = Get-ContractRunJson $begin
        Assert-Equal 0 $begin.code "drift guard: begin consumes real Prepare output (reason: $($beginJson.reasonCode); stderr: $($begin.stderr))"
        if ($begin.code -ne 0) { return }
        $driftIdentity = Get-ContractTextIdentity -CoreVersion '0.1.5' -PackageJson $fixture.PackageJson -CordisPatch ($fixture.InitialPatch + "`n# unauthorized drift`n") -Roster $fixture.Roster
        Update-ContractLiveState -Fixture $fixture -Identity $driftIdentity -CoreVersion '0.1.6' -EnabledBundles @('@deepseek-ai/dsh-base', 'test-alpha', 'dsh-auto-upgrade')
        $resumed = Invoke-ContractResume -Fixture $fixture -Mode 'resume' -Now '2026-11-17T00:06:00Z'
        $resumedJson = Get-ContractRunJson $resumed
        Assert-True ($resumed.code -ne 0 -or -not [bool]$resumedJson.ok) 'drift guard: unapproved patch identity transition cannot report success'
        Assert-Match ([string]$resumedJson.reasonCode) 'LIVE_IDENTITY_DRIFT' 'drift guard: failure reason is LIVE_IDENTITY_DRIFT'
        $logPath = Join-Path $fixture.Control 'log.jsonl'
        $mutations = @(if (Test-Path -LiteralPath $logPath) {
            Get-Content -LiteralPath $logPath | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.op -in @('CommitEnabledSet', 'RollbackCore') }
        })
        Assert-Equal 0 $mutations.Count 'drift guard: no enabled-set or rollback mutation follows unapproved drift'
    }
} finally {
    if ($null -eq $oldUser) { Remove-Item Env:\USERNAME -ErrorAction SilentlyContinue } else { $env:USERNAME = $oldUser }
    if ($null -eq $oldAppData) { Remove-Item Env:\APPDATA -ErrorAction SilentlyContinue } else { $env:APPDATA = $oldAppData }
    if ($null -eq $oldAdapter) { Remove-Item Env:\AUTO_UPGRADE_DESKTOP_RESUME_ADAPTER -ErrorAction SilentlyContinue } else { $env:AUTO_UPGRADE_DESKTOP_RESUME_ADAPTER = $oldAdapter }
    if ($null -eq $oldControl) { Remove-Item Env:\AUTO_UPGRADE_DESKTOP_RESUME_CONTROL -ErrorAction SilentlyContinue } else { $env:AUTO_UPGRADE_DESKTOP_RESUME_CONTROL = $oldControl }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL desktop-preparation-contract-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS desktop-preparation-contract-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
