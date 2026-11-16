#Requires -Version 7.4
# N8 durable Desktop resume contract. Expected production entry point:
#   scripts/Invoke-AutoUpgradeDesktopResume.ps1
# Parameters used here: -DshHome, -Profile desktop, -PendingPath, -AdapterPath,
# -RecordPath, [-Resume], [-ExpectedRevision]. The adapter module exports
# New-DesktopResumeAdapter and returns GetLiveIdentity, GetEnabledSet,
# CommitEnabledSet, StopHost, StartHost, ProbeHost, RollbackCore and
# DetectConcurrentHost scriptblocks. This fixture never invokes real DSH/Electron.
# Run: pwsh -File test/ps/DesktopResume.Next.Tests.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$resumeScript = Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopResume.ps1'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-desktop-resume-next-' + [guid]::NewGuid().ToString('n'))
$null = New-Item -ItemType Directory -Path $tmp -Force
$adapterPath = Join-Path $tmp 'FakeDesktopResumeAdapter.psm1'

function Get-NextOptional {
    param([AllowNull()]$Object, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-NextTextHash {
    param([AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.Convert]::ToHexString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-NextTreeIdentity {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    $base = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $records = [System.Collections.Generic.List[string]]::new()
    $items = @(Get-Item -LiteralPath $Path -Force) + @(Get-ChildItem -LiteralPath $Path -Force -Recurse)
    foreach ($item in @($items | Sort-Object { $_.FullName.ToLowerInvariant() })) {
        $full = [System.IO.Path]::GetFullPath($item.FullName)
        $relative = if ($full.Length -eq $base.Length) { '.' } else { $full.Substring($base.Length).TrimStart('\', '/') -replace '\\', '/' }
        $kind = if ($item.PSIsContainer) { 'directory' } else { 'file' }
        $isReparse = ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        $linkType = if ($isReparse) { [string]$item.LinkType } else { '' }
        $target = if ($isReparse) { @($item.Target) -join ';' } else { '' }
        $fileHash = if (-not $item.PSIsContainer -and -not $isReparse) { (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        $records.Add(($kind, $relative, $linkType, $target, $fileHash) -join '|')
    }
    return ($records -join "`n")
}

function Get-NextTreeHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    return Get-NextTextHash -Text (Get-NextTreeIdentity -Path $Path)
}

function Get-NextRosterHash {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $manifest = Get-Content -LiteralPath (Join-Path $ProfilePath 'package.json') -Raw | ConvertFrom-Json
    $names = @($manifest.dsh.profile.bundles | ForEach-Object {
            if ($_ -is [string]) { [string]$_ } else { [string]$_.path }
        } | Sort-Object -CaseSensitive)
    return Get-NextTextHash -Text (ConvertTo-Json -InputObject ([string[]]$names) -Compress)
}

function New-NextSourceIdentity {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $patchPath = Join-Path $ProfilePath 'cordis.patch.yml'
    return [pscustomobject][ordered]@{
        manifestSha256 = (Get-FileHash -LiteralPath (Join-Path $ProfilePath 'package.json') -Algorithm SHA256).Hash.ToLowerInvariant()
        patchSha256 = if (Test-Path -LiteralPath $patchPath -PathType Leaf) { (Get-FileHash -LiteralPath $patchPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        nodeModulesSha256 = Get-NextTreeHash -Path (Join-Path $ProfilePath 'node_modules')
        rosterSha256 = Get-NextRosterHash -ProfilePath $ProfilePath
    }
}

function Get-NextSetKey {
    param([AllowNull()]$Items)
    return (@($Items | ForEach-Object { [string]$_ } | Sort-Object -CaseSensitive) -join ',')
}

function Invoke-NextBlock {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][scriptblock]$Body)
    Write-Host "`n--- $Name ---" -ForegroundColor Cyan
    try { & $Body }
    catch { Assert-True $false "unhandled $Name error: $($_.Exception.Message)`n$($_.ScriptStackTrace)" }
}

function Get-NextRunJson {
    param([Parameter(Mandatory = $true)]$Run)
    $text = ([string]$Run.text).Trim()
    if (-not [string]::IsNullOrWhiteSpace($text)) {
        try { return ($text | ConvertFrom-Json) } catch {
            $start = $text.IndexOf('{')
            $end = $text.LastIndexOf('}')
            if ($start -ge 0 -and $end -gt $start) {
                try { return ($text.Substring($start, $end - $start + 1) | ConvertFrom-Json) } catch { }
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$Run.json)) { return $null }
    try { return ([string]$Run.json | ConvertFrom-Json) } catch { return $null }
}

function Get-NextResultState {
    param([AllowNull()]$Result)
    if ($null -eq $Result) { return '' }
    $terminal = [string](Get-NextOptional -Object $Result -Name 'terminal')
    if (-not [string]::IsNullOrWhiteSpace($terminal)) { return $terminal }
    return [string](Get-NextOptional -Object $Result -Name 'state')
}

function Read-NextRecord {
    param([Parameter(Mandatory = $true)]$Fixture)
    if (-not (Test-Path -LiteralPath $Fixture.record -PathType Leaf)) { return $null }
    return (Get-Content -LiteralPath $Fixture.record -Raw | ConvertFrom-Json)
}

function Read-NextState {
    param([Parameter(Mandatory = $true)]$Fixture)
    return (Get-Content -LiteralPath $Fixture.state -Raw | ConvertFrom-Json)
}

function Write-NextState {
    param([Parameter(Mandatory = $true)]$Fixture, [Parameter(Mandatory = $true)]$State)
    Set-Content -LiteralPath $Fixture.state -Value ($State | ConvertTo-Json -Depth 12) -Encoding UTF8
}

function Update-NextState {
    param([Parameter(Mandatory = $true)]$Fixture, [Parameter(Mandatory = $true)][scriptblock]$Mutation)
    $state = Read-NextState -Fixture $Fixture
    & $Mutation $state
    Write-NextState -Fixture $Fixture -State $state
}

function Read-NextControl {
    param([Parameter(Mandatory = $true)]$Fixture)
    return (Get-Content -LiteralPath $Fixture.control -Raw | ConvertFrom-Json)
}

function Set-NextControl {
    param([Parameter(Mandatory = $true)]$Fixture, [Parameter(Mandatory = $true)][hashtable]$Values)
    $control = Read-NextControl -Fixture $Fixture
    foreach ($key in $Values.Keys) {
        $property = $control.PSObject.Properties[$key]
        if ($null -eq $property) { $control | Add-Member -NotePropertyName $key -NotePropertyValue $Values[$key] }
        else { $control.$key = $Values[$key] }
    }
    Set-Content -LiteralPath $Fixture.control -Value ($control | ConvertTo-Json -Depth 8) -Encoding UTF8
}

$fakeAdapterSource = @'
Set-StrictMode -Version Latest
function New-DesktopResumeAdapter {
    $controlPath = [string]$env:FAKE_DESKTOP_RESUME_CONTROL
    if ([string]::IsNullOrWhiteSpace($controlPath)) { throw 'fake adapter requires FAKE_DESKTOP_RESUME_CONTROL' }
    $readControl = { Get-Content -LiteralPath $controlPath -Raw | ConvertFrom-Json }.GetNewClosure()
    $statePath = [string](& $readControl).statePath
    $readState = { Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json }.GetNewClosure()
    $saveState = {
        param($State)
        $temporary = "$statePath.tmp"
        $json = $State | ConvertTo-Json -Depth 12
        [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporary -Destination $statePath -Force
    }.GetNewClosure()
    $setKey = { param($Items) (@($Items | ForEach-Object { [string]$_ } | Sort-Object -CaseSensitive) -join ',') }.GetNewClosure()
    $append = {
        param($State, $Operation, $Phase, $Enabled, $Outcome)
        $event = [pscustomobject]@{
            sequence = @($State.operations).Count + 1
            operation = [string]$Operation
            phase = [string]$Phase
            enabled = @($Enabled)
            setKey = (& $setKey $Enabled)
            outcome = [string]$Outcome
        }
        $State.operations = @($State.operations) + $event
    }.GetNewClosure()
    $crash = {
        param($Control, $Operation, $Phase)
        if ([string]$Control.crashAfter -eq "$($Operation):$Phase") {
            Stop-Process -Id $PID -Force -ErrorAction Stop
        }
    }.GetNewClosure()

    $getLiveIdentity = {
        $state = & $readState
        return $state.liveIdentity
    }.GetNewClosure()
    $getEnabledSet = {
        $state = & $readState
        return @($state.enabled)
    }.GetNewClosure()
    $commit = {
        param($Context)
        $control = & $readControl
        $state = & $readState
        $phase = [string]$Context.phase
        $enabled = @($Context.enabledBundles)
        $state.enabled = @($enabled)
        & $append $state 'commit' $phase $enabled 'ok'
        & $saveState $state
        & $crash $control 'commit' $phase
        return @{ ok = $true }
    }.GetNewClosure()
    $stop = {
        param($Context)
        $state = & $readState
        & $append $state 'stop' ([string]$Context.phase) @() 'ok'
        & $saveState $state
        return @{ ok = $true }
    }.GetNewClosure()
    $start = {
        param($Context)
        $state = & $readState
        & $append $state 'start' ([string]$Context.phase) @($Context.enabledBundles) 'ok'
        & $saveState $state
        return @{ ok = $true }
    }.GetNewClosure()
    $probe = {
        param($Context)
        $control = & $readControl
        $state = & $readState
        $phase = [string]$Context.phase
        $enabled = @($Context.enabledBundles)
        $key = & $setKey $enabled
        $ok = $true
        $infrastructure = $false
        $failed = @()
        $reason = ''
        switch ([string]$control.probeMode) {
            'batch' {
                if ($phase -eq 'batch-2' -and $key -eq 'beta-plugin,gamma-plugin') {
                    $ok = $false; $failed = @('beta-plugin', 'gamma-plugin'); $reason = 'controlled batch interaction'
                } elseif ($phase -match '(?i)single' -and $key -eq 'gamma-plugin') {
                    $ok = $false; $failed = @('gamma-plugin'); $reason = 'controlled gamma-only failure'
                }
            }
            'final' {
                if ($phase -like 'final*' -and $key -eq 'alpha-plugin,beta-plugin') {
                    $ok = $false; $failed = @('beta-plugin'); $reason = 'controlled final beta failure'
                }
            }
            'baseline' {
                if ($phase -eq 'baseline') { $ok = $false; $failed = @(); $reason = 'controlled empty-set baseline failure' }
            }
            'rpc' {
                if ($phase -match '(?i)batch|single|final' -and $key.Length -gt 0) {
                    $ok = $false; $infrastructure = $true; $failed = @($enabled); $reason = 'controlled RPC transport failure; failedBundles is untrusted'
                }
            }
        }
        & $append $state 'probe' $phase $enabled $(if ($ok) { 'ok' } else { 'failed' })
        & $saveState $state
        if (-not $ok) {
            return @{ ok = $false; infrastructure = $infrastructure; failedBundles = @($failed); reasonCode = $(if ($infrastructure) { 'HOST_RPC_FAILED' } else { 'LIVE_INTERACTION_FAILED' }); error = $reason }
        }
        $entries = @($enabled | ForEach-Object { [pscustomobject]@{ moduleName = [string]$_; enabled = $true; fiberPhase = 'active' } })
        return @{ ok = $true; infrastructure = $false; failedBundles = @(); entries = $entries }
    }.GetNewClosure()
    $rollback = {
        param($Context)
        $state = & $readState
        & $append $state 'rollback-core' ([string]$Context.phase) @() 'ok'
        $state.enabled = @()
        $state.liveIdentity.coreVersion = '0.2.2-rc.2'
        & $saveState $state
        return @{ ok = $true }
    }.GetNewClosure()
    $detect = {
        param($Context)
        $control = & $readControl
        $state = & $readState
        $phase = [string]$Context.phase
        $foreign = [string]$control.foreignPhase -eq $phase -or [string]$control.foreignPhase -eq 'always'
        & $append $state 'detect' $phase @() $(if ($foreign) { 'foreign' } else { 'clear' })
        & $saveState $state
        if ($foreign) {
            return @{ detected = $true; foreign = $true; ownedByRollout = $false; reasonCode = 'CONCURRENT_HOST_DETECTED'; error = "controlled foreign host at $phase" }
        }
        return @{ detected = $false; foreign = $false; ownedByRollout = $false }
    }.GetNewClosure()
    return @{
        GetLiveIdentity = $getLiveIdentity
        GetEnabledSet = $getEnabledSet
        CommitEnabledSet = $commit
        StopHost = $stop
        StartHost = $start
        ProbeHost = $probe
        RollbackCore = $rollback
        DetectConcurrentHost = $detect
    }
}
Export-ModuleMember -Function New-DesktopResumeAdapter
'@
Set-Content -LiteralPath $adapterPath -Value $fakeAdapterSource -Encoding UTF8

function New-NextResumeFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string[]]$Bundles = @('alpha-plugin'),
        [object[]]$EnableBatches,
        [string[]]$Incompatible = @(),
        [bool]$PreparationApplied = $true
    )
    $fixtureRoot = Join-Path $tmp $Name
    $fixtureHome = Join-Path $fixtureRoot 'home'
    $source = Join-Path $fixtureRoot 'rehearsal-source'
    $backup = Join-Path $fixtureRoot 'prepared-backup'
    $user = Join-Path $fixtureRoot 'user'
    $null = New-Item -ItemType Directory -Path $fixtureHome, (Join-Path $source 'node_modules\alpha-plugin\lib'), $backup, $user, (Join-Path $fixtureRoot 'appdata') -Force
    $bundleRows = @($Bundles | ForEach-Object { [string]$_ })
    $manifest = [ordered]@{ name = 'desktop-resume-fixture'; private = $true; version = '1.0.0'; dsh = @{ profile = @{ bundles = $bundleRows } } }
    Set-Content -LiteralPath (Join-Path $source 'package.json') -Value ($manifest | ConvertTo-Json -Depth 8) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $source 'cordis.patch.yml') -Value "# rehearsal source patch`n- insert: []`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $source 'node_modules\alpha-plugin\lib\payload.txt') -Value 'source identity payload' -Encoding UTF8
    Copy-Item -LiteralPath (Join-Path $source 'package.json') -Destination (Join-Path $backup 'package.json')
    Copy-Item -LiteralPath (Join-Path $source 'cordis.patch.yml') -Destination (Join-Path $backup 'cordis.patch.yml')
    $sourceIdentity = New-NextSourceIdentity -ProfilePath $source
    $backupHash = Get-NextTreeHash -Path $backup

    if ($null -eq $EnableBatches -or @($EnableBatches).Count -eq 0) {
        $EnableBatches = @($Bundles | ForEach-Object { $index = [array]::IndexOf($Bundles, $_) + 1; [pscustomobject]@{ index = $index; bundles = @([string]$_) } })
    }
    $planPath = Join-Path $fixtureRoot 'rehearsal-plan.json'
    Set-Content -LiteralPath $planPath -Value (@{ kind = 'desktop-roster-rehearsal'; terminal = 'committed'; sourceIdentity = $sourceIdentity } | ConvertTo-Json -Depth 8) -Encoding UTF8
    $pendingPath = Join-Path $fixtureRoot 'desktop-upgrade-pending.json'
    $versions = [ordered]@{}
    foreach ($bundle in $Bundles) { $versions[$bundle] = '1.0.0' }
    $pending = [pscustomobject][ordered]@{
        schemaVersion = 1; kind = 'desktop-upgrade-pending'; profile = 'desktop'; targetCoreVersion = '0.2.2-rc.3'
        rehearsalPlan = $planPath; rehearsalPlanSha256 = (Get-FileHash -LiteralPath $planPath -Algorithm SHA256).Hash.ToLowerInvariant()
        rehearsalSourceIdentity = $sourceIdentity; preparedBackupHash = $backupHash
        preparationApplied = $PreparationApplied; orchestrationBundle = 'dsh-auto-upgrade'
        pluginVersions = $versions
        disable = @($Bundles | ForEach-Object { [pscustomobject]@{ name = [string]$_; reason = 'prepared baseline' } })
        incompatible = @($Incompatible | ForEach-Object { [pscustomobject]@{ name = [string]$_; reason = 'controlled incompatible fixture' } })
        enableBatches = @($EnableBatches)
        backup = [pscustomobject]@{ path = $backup; preparedBackupHash = $backupHash }
    }
    Set-Content -LiteralPath $pendingPath -Value ($pending | ConvertTo-Json -Depth 12) -Encoding UTF8

    $statePath = Join-Path $fixtureRoot 'fake-live-state.json'
    $controlPath = Join-Path $fixtureRoot 'adapter-control.json'
    $liveIdentity = [pscustomobject]@{
        manifestSha256 = $sourceIdentity.manifestSha256; patchSha256 = $sourceIdentity.patchSha256
        nodeModulesSha256 = $sourceIdentity.nodeModulesSha256; rosterSha256 = $sourceIdentity.rosterSha256
        coreVersion = '0.2.2-rc.2'
    }
    $state = [pscustomobject]@{
        enabled = @($Bundles); liveIdentity = $liveIdentity; operations = @()
    }
    Set-Content -LiteralPath $statePath -Value ($state | ConvertTo-Json -Depth 12) -Encoding UTF8
    Set-Content -LiteralPath $controlPath -Value (@{ statePath = $statePath; probeMode = 'normal'; foreignPhase = ''; crashAfter = '' } | ConvertTo-Json -Depth 6) -Encoding UTF8
    $sentinel = Join-Path $fixtureRoot 'user-sentinel.txt'
    Set-Content -LiteralPath $sentinel -Value 'ORIGINAL-FOREIGN-USER-BYTES' -Encoding UTF8
    return [pscustomobject]@{
        root = $fixtureRoot; home = $fixtureHome; source = $source; backup = $backup; user = $user
        appdata = Join-Path $fixtureRoot 'appdata'; pending = $pendingPath; record = Join-Path $fixtureRoot 'desktop-resume.json'
        state = $statePath; control = $controlPath; sentinel = $sentinel; sourceIdentity = $sourceIdentity
        backupHash = $backupHash; preparationApplied = $PreparationApplied; bundles = $Bundles
    }
}

function Invoke-NextResume {
    param(
        [Parameter(Mandatory = $true)]$Fixture,
        [switch]$Resume,
        [AllowNull()][Nullable[long]]$ExpectedRevision
    )
    $saved = @{ control = $env:FAKE_DESKTOP_RESUME_CONTROL; user = $env:USERPROFILE; home = $env:HOME; appdata = $env:APPDATA }
    try {
        $env:FAKE_DESKTOP_RESUME_CONTROL = $Fixture.control
        $env:USERPROFILE = $Fixture.user
        $env:HOME = $Fixture.user
        $env:APPDATA = $Fixture.appdata
        $arguments = [System.Collections.Generic.List[string]]::new()
        $arguments.Add($resumeScript); $arguments.Add('-DshHome'); $arguments.Add($Fixture.home)
        $arguments.Add('-Profile'); $arguments.Add('desktop'); $arguments.Add('-PendingPath'); $arguments.Add($Fixture.pending)
        $arguments.Add('-AdapterPath'); $arguments.Add($adapterPath); $arguments.Add('-RecordPath'); $arguments.Add($Fixture.record)
        if ($Resume) { $arguments.Add('-Resume') }
        if ($null -ne $ExpectedRevision) { $arguments.Add('-ExpectedRevision'); $arguments.Add([string][long]$ExpectedRevision) }
        return Invoke-Script -Arguments @($arguments.ToArray())
    } finally {
        $env:FAKE_DESKTOP_RESUME_CONTROL = $saved.control
        $env:USERPROFILE = $saved.user
        $env:HOME = $saved.home
        $env:APPDATA = $saved.appdata
    }
}

function Assert-NextResultPresent {
    param([Parameter(Mandatory = $true)]$Run, [Parameter(Mandatory = $true)][string]$Name)
    $result = Get-NextRunJson -Run $Run
    Assert-True ($null -ne $result) "${Name}: durable JSON result is required (output: $($Run.text))"
    return $result
}

function Complete-NextRestart {
    param([Parameter(Mandatory = $true)]$Fixture)
    Update-NextState -Fixture $Fixture -Mutation {
        param($State)
        $State.liveIdentity.coreVersion = '0.2.2-rc.3'
        if ($Fixture.preparationApplied) { $State.enabled = @() }
    }.GetNewClosure()
}

function Get-NextMutatingOperations {
    param([Parameter(Mandatory = $true)]$Fixture)
    return @((Read-NextState -Fixture $Fixture).operations | Where-Object { $_.operation -in @('commit', 'start', 'stop', 'rollback-core') })
}

function Assert-NextCommitBeforeStart {
    param([Parameter(Mandatory = $true)]$Fixture, [Parameter(Mandatory = $true)][string]$Phase, [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ExpectedSet)
    $operations = @((Read-NextState -Fixture $Fixture).operations)
    $start = $operations | Where-Object { $_.operation -eq 'start' -and $_.phase -eq $Phase } | Select-Object -First 1
    Assert-True ($null -ne $start) "startup commit: $Phase host start is observed"
    if ($null -eq $start) { return }
    $commit = $operations | Where-Object { $_.operation -eq 'commit' -and $_.sequence -lt $start.sequence } | Select-Object -Last 1
    Assert-True ($null -ne $commit) "startup commit: $Phase has a preceding enabled-set commit"
    if ($null -ne $commit) { Assert-Equal $ExpectedSet ([string]$commit.setKey) "startup commit: $Phase starts with the last committed set" }
}

try {
    Invoke-NextBlock 'deployment closure ships the durable resume entry point' {
        $indexText = Get-Content -LiteralPath (Join-Path $root 'lib\index.js') -Raw
        $required = [regex]::Match($indexText, 'const\s+REQUIRED_SCRIPT_FILES\s*=\s*\[(?<body>[\s\S]*?)\];')
        Assert-True $required.Success 'deployment: lib/index.js declares REQUIRED_SCRIPT_FILES'
        if ($required.Success) {
            Assert-Match $required.Groups['body'].Value '(?m)["'']Invoke-AutoUpgradeDesktopResume\.ps1["'']' 'deployment: REQUIRED_SCRIPT_FILES ships Invoke-AutoUpgradeDesktopResume.ps1'
        }
    }

    Invoke-NextBlock 'durable identity, nonterminal progress, CAS and committed happy path' {
        $fixture = New-NextResumeFixture -Name 'happy' -Bundles @('alpha-plugin', 'beta-plugin')
        $pendingBefore = Get-NextTreeIdentity -Path $fixture.pending
        $backupBefore = Get-NextTreeIdentity -Path $fixture.backup
        $begin = Invoke-NextResume -Fixture $fixture
        $beginResult = Assert-NextResultPresent -Run $begin -Name 'begin'
        if ($null -eq $beginResult) { return }
        Assert-Equal 'awaiting-restart' (Get-NextResultState -Result $beginResult) "begin: persists pending then waits for the user restart without probing (result: $($beginResult | ConvertTo-Json -Depth 8 -Compress))"
        $record = Read-NextRecord -Fixture $fixture
        Assert-True ($null -ne $record) 'begin: desktop resume record exists'
        if ($null -eq $record) { return }
        Assert-Equal 'desktop-resume-v1' ([string]$record.kind) 'begin: durable record kind is desktop-resume-v1'
        Assert-Equal 'desktop' ([string]$record.profile) 'begin: record binds the Desktop profile'
        Assert-Equal ((Get-FileHash -LiteralPath $fixture.pending -Algorithm SHA256).Hash.ToLowerInvariant()) ([string]$record.pendingPlanSha256) 'begin: exact pending plan bytes are bound'
        Assert-Equal $fixture.backupHash ([string]$record.preparedBackupHash) 'begin: recursive prepared-backup hash is bound'
        Assert-Equal $fixture.sourceIdentity.manifestSha256 ([string]$record.rehearsalSourceIdentity.manifestSha256) 'begin: rehearsal source identity is bound'
        Assert-Equal '0.2.2-rc.2' ([string]$record.currentLiveIdentity.coreVersion) 'begin: current pre-restart live identity is bound'
        Assert-True (@('committed', 'committed-degraded', 'attention', 'rolled-back') -notcontains (Get-NextResultState -Result $record)) 'begin: durable record remains nonterminal while awaiting restart'
        Assert-True ([long]$record.revision -gt 0) 'begin: revision starts positive'
        Assert-Equal 0 @(Get-NextMutatingOperations -Fixture $fixture).Count 'begin: waiting for restart performs no lifecycle/profile mutation'
        Assert-Equal 0 @((Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'probe' }).Count 'begin: waiting for restart performs zero probe calls'

        $recordBeforeStale = Get-Content -LiteralPath $fixture.record -Raw
        Complete-NextRestart -Fixture $fixture
        $stale = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision + 10)
        $staleResult = Get-NextRunJson -Run $stale
        $staleReason = if ($null -ne $staleResult) { [string]$staleResult.error + [string]$staleResult.reasonCode } else { $stale.text }
        Assert-True ($stale.code -ne 0 -or ($null -ne $staleResult -and -not [bool]$staleResult.ok)) 'CAS: stale expected revision is rejected'
        Assert-Match $staleReason '(?i)revision|CAS|stale' 'CAS: rejection identifies revision mismatch'
        Assert-Equal $recordBeforeStale (Get-Content -LiteralPath $fixture.record -Raw) 'CAS: stale writer cannot rewrite the durable record'
        Assert-Equal 0 @(Get-NextMutatingOperations -Fixture $fixture).Count 'CAS: stale writer has zero adapter side effects'

        $resumed = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
        $result = Assert-NextResultPresent -Run $resumed -Name 'committed resume'
        if ($null -eq $result) { return }
        Assert-Equal 'committed' (Get-NextResultState -Result $result) 'happy path: terminal state is committed'
        Assert-Equal 'alpha-plugin,beta-plugin' (Get-NextSetKey -Items $result.committedEnabledBundles) 'happy path: all verified bundles are committed'
        Assert-Equal 0 @($result.failedBundles).Count 'happy path: no plugin is failed'
        $finalRecord = Read-NextRecord -Fixture $fixture
        Assert-True ([long]$finalRecord.revision -gt [long]$record.revision) 'CAS: every successful resume advances revision'
        Assert-Equal 'committed' (Get-NextResultState -Result $finalRecord) 'happy path: durable record reaches the same committed terminal state'
        Assert-Equal '0.2.2-rc.3' ([string]$finalRecord.currentLiveIdentity.coreVersion) 'happy path: post-restart live identity is rebound before probing'
        Assert-NextCommitBeforeStart -Fixture $fixture -Phase 'baseline' -ExpectedSet ''
        $baselineCommits = @((Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'commit' -and $_.phase -eq 'baseline' })
        Assert-True ($baselineCommits.Count -gt 0) 'baseline: all-disable baseline is committed'
        Assert-Equal '' ([string]$baselineCommits[0].setKey) 'baseline: first enabled set is empty'
        Assert-NextCommitBeforeStart -Fixture $fixture -Phase 'batch-1' -ExpectedSet 'alpha-plugin'
        Assert-NextCommitBeforeStart -Fixture $fixture -Phase 'batch-2' -ExpectedSet 'alpha-plugin,beta-plugin'
        Assert-Equal $pendingBefore (Get-NextTreeIdentity -Path $fixture.pending) 'happy path: pending evidence is not rewritten'
        Assert-Equal $backupBefore (Get-NextTreeIdentity -Path $fixture.backup) 'happy path: prepared backup remains byte-identical'
    }

    Invoke-NextBlock 'preparationApplied=false never performs generic all-disable' {
        $fixture = New-NextResumeFixture -Name 'not-applied' -Bundles @('alpha-plugin', 'beta-plugin', 'gamma-plugin') `
            -EnableBatches @([pscustomobject]@{ index = 1; bundles = @('alpha-plugin') }, [pscustomobject]@{ index = 2; bundles = @('gamma-plugin') }) `
            -Incompatible @('beta-plugin') -PreparationApplied $false
        $begin = Invoke-NextResume -Fixture $fixture
        if ($null -eq (Assert-NextResultPresent -Run $begin -Name 'not-applied begin')) { return }
        $record = Read-NextRecord -Fixture $fixture
        if ($null -eq $record) { Assert-True $false 'not-applied: durable record exists'; return }
        Complete-NextRestart -Fixture $fixture
        $run = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
        $result = Assert-NextResultPresent -Run $run -Name 'not-applied resume'
        if ($null -eq $result) { return }
        Assert-Equal 'committed' (Get-NextResultState -Result $result) 'not-applied: already enabled verified roster can commit'
        $commits = @((Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'commit' })
        Assert-Equal 0 @($commits | Where-Object { [string]$_.setKey -eq '' }).Count 'not-applied: no generic empty/all-disable commit is issued'
        Assert-Equal 0 @($commits | Where-Object { $_.enabled -contains 'beta-plugin' }).Count 'not-applied: incompatible beta is never enabled'
        Assert-Equal 'alpha-plugin,gamma-plugin' (Get-NextSetKey -Items $result.committedEnabledBundles) 'not-applied: only verified non-incompatible plugins remain enabled'
    }

    Invoke-NextBlock 'batch failure isolates only the failing increment' {
        $fixture = New-NextResumeFixture -Name 'batch-failure' -Bundles @('alpha-plugin', 'beta-plugin', 'gamma-plugin') `
            -EnableBatches @([pscustomobject]@{ index = 1; bundles = @('alpha-plugin') }, [pscustomobject]@{ index = 2; bundles = @('beta-plugin', 'gamma-plugin') })
        Set-NextControl -Fixture $fixture -Values @{ probeMode = 'batch' }
        $begin = Invoke-NextResume -Fixture $fixture
        if ($null -eq (Assert-NextResultPresent -Run $begin -Name 'batch begin')) { return }
        $record = Read-NextRecord -Fixture $fixture
        if ($null -eq $record) { Assert-True $false 'batch: durable record exists'; return }
        Complete-NextRestart -Fixture $fixture
        $run = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
        $result = Assert-NextResultPresent -Run $run -Name 'batch recovery'
        if ($null -eq $result) { return }
        Assert-Equal 'committed-degraded' (Get-NextResultState -Result $result) 'batch recovery: isolated gamma makes terminal state degraded'
        Assert-Equal 'alpha-plugin,beta-plugin' (Get-NextSetKey -Items $result.committedEnabledBundles) 'batch recovery: previously proven alpha and independently proven beta survive'
        Assert-Equal 'gamma-plugin' (Get-NextSetKey -Items $result.failedBundles) 'batch recovery: only failing increment gamma is isolated'
        $lastCommit = (Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'commit' } | Select-Object -Last 1
        Assert-Equal 'alpha-plugin,beta-plugin' ([string]$lastCommit.setKey) 'batch recovery: final durable enabled set equals the proven subset'
        Assert-True (@((Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'probe' -and $_.outcome -eq 'ok' -and $_.setKey -eq 'alpha-plugin,beta-plugin' }).Count -gt 0) 'batch recovery: retained subset has its own successful probe'
        Assert-Equal 0 @((Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'rollback-core' }).Count 'batch recovery: non-baseline plugin failure never rolls back core'
    }

    Invoke-NextBlock 'final failure rolls back only a re-proven subset' {
        $fixture = New-NextResumeFixture -Name 'final-failure' -Bundles @('alpha-plugin', 'beta-plugin')
        Set-NextControl -Fixture $fixture -Values @{ probeMode = 'final' }
        $begin = Invoke-NextResume -Fixture $fixture
        if ($null -eq (Assert-NextResultPresent -Run $begin -Name 'final begin')) { return }
        $record = Read-NextRecord -Fixture $fixture
        if ($null -eq $record) { Assert-True $false 'final: durable record exists'; return }
        Complete-NextRestart -Fixture $fixture
        $run = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
        $result = Assert-NextResultPresent -Run $run -Name 'final recovery'
        if ($null -eq $result) { return }
        Assert-Equal 'committed-degraded' (Get-NextResultState -Result $result) 'final recovery: beta isolation is degraded, never plain committed'
        Assert-Equal 'alpha-plugin' (Get-NextSetKey -Items $result.committedEnabledBundles) 'final recovery: only re-proven alpha remains'
        Assert-Equal 'beta-plugin' (Get-NextSetKey -Items $result.failedBundles) 'final recovery: only beta is rolled back'
        $operations = @((Read-NextState -Fixture $fixture).operations)
        $failedFinal = @($operations | Where-Object { $_.operation -eq 'probe' -and $_.phase -like 'final*' -and $_.outcome -eq 'failed' -and $_.setKey -eq 'alpha-plugin,beta-plugin' })
        Assert-True ($failedFinal.Count -ge 2) 'final recovery: full final set is retried before degradation'
        $fallbackProbe = @($operations | Where-Object { $_.operation -eq 'probe' -and $_.outcome -eq 'ok' -and $_.setKey -eq 'alpha-plugin' -and $failedFinal.Count -gt 0 -and $_.sequence -gt $failedFinal[0].sequence })
        Assert-True ($fallbackProbe.Count -gt 0) 'final recovery: smaller alpha set has a successful probe after final failure'
        $lastCommit = $operations | Where-Object { $_.operation -eq 'commit' } | Select-Object -Last 1
        Assert-Equal 'alpha-plugin' ([string]$lastCommit.setKey) 'final recovery: last committed set is the re-proven subset'
        Assert-Equal 0 @($operations | Where-Object { $_.operation -eq 'rollback-core' }).Count 'final recovery: final plugin failure does not roll back core'
    }

    Invoke-NextBlock 'baseline failure rolls back core; RPC failure is ATTENTION with no attribution' {
        foreach ($mode in @('baseline', 'rpc')) {
            $fixture = New-NextResumeFixture -Name "probe-$mode" -Bundles @('alpha-plugin', 'beta-plugin')
            Set-NextControl -Fixture $fixture -Values @{ probeMode = $mode }
            $begin = Invoke-NextResume -Fixture $fixture
            if ($null -eq (Assert-NextResultPresent -Run $begin -Name "$mode begin")) { continue }
            $record = Read-NextRecord -Fixture $fixture
            if ($null -eq $record) { Assert-True $false "${mode}: durable record exists"; continue }
            Complete-NextRestart -Fixture $fixture
            $run = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
            $result = Assert-NextResultPresent -Run $run -Name "$mode resume"
            if ($null -eq $result) { continue }
            if ($mode -eq 'baseline') {
                Assert-Equal 'rolled-back' (Get-NextResultState -Result $result) 'baseline failure: terminal state is rolled-back'
                Assert-Equal 1 @((Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'rollback-core' }).Count 'baseline failure: core rollback happens exactly once'
            } else {
                Assert-Equal 'attention' (Get-NextResultState -Result $result) 'RPC failure: infrastructure outage requires ATTENTION'
                Assert-Match ([string]$result.error) '(?i)RPC|transport|infrastructure' 'RPC failure: infrastructure error is preserved'
            }
            Assert-Equal 0 @($result.failedBundles).Count "${mode}: failedBundles stays empty without trustworthy per-plugin evidence"
        }
    }

    Invoke-NextBlock 'foreign host freezes all writes' {
        $fixture = New-NextResumeFixture -Name 'foreign' -Bundles @('alpha-plugin')
        $pendingBefore = Get-NextTreeIdentity -Path $fixture.pending
        $backupBefore = Get-NextTreeIdentity -Path $fixture.backup
        $sourceBefore = Get-NextTreeIdentity -Path $fixture.source
        $sentinelBefore = Get-Content -LiteralPath $fixture.sentinel -Raw
        $begin = Invoke-NextResume -Fixture $fixture
        if ($null -eq (Assert-NextResultPresent -Run $begin -Name 'foreign begin')) { return }
        $record = Read-NextRecord -Fixture $fixture
        if ($null -eq $record) { Assert-True $false 'foreign: durable record exists'; return }
        Set-NextControl -Fixture $fixture -Values @{ foreignPhase = 'preflight' }
        Complete-NextRestart -Fixture $fixture
        $run = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
        $result = Assert-NextResultPresent -Run $run -Name 'foreign resume'
        if ($null -eq $result) { return }
        Assert-Equal 'attention' (Get-NextResultState -Result $result) 'foreign host: terminal state is ATTENTION'
        Assert-Match ([string]$result.reasonCode) '(?i)CONCURRENT_HOST_DETECTED|FOREIGN' 'foreign host: reason is CONCURRENT_HOST_DETECTED'
        Assert-Equal 0 @(Get-NextMutatingOperations -Fixture $fixture).Count 'foreign host: no commit/start/stop/rollback or kill-equivalent write occurs'
        Assert-Equal $pendingBefore (Get-NextTreeIdentity -Path $fixture.pending) 'foreign host: pending plan is untouched'
        Assert-Equal $backupBefore (Get-NextTreeIdentity -Path $fixture.backup) 'foreign host: backup is untouched'
        Assert-Equal $sourceBefore (Get-NextTreeIdentity -Path $fixture.source) 'foreign host: rehearsal source is untouched'
        Assert-Equal $sentinelBefore (Get-Content -LiteralPath $fixture.sentinel -Raw) 'foreign host: foreign user bytes are not reverted or overwritten'
    }

    Invoke-NextBlock 'pending, backup and live identity drift are rejected before mutation' {
        foreach ($tamper in @('pending', 'backup', 'live')) {
            $fixture = New-NextResumeFixture -Name "binding-$tamper"
            $begin = Invoke-NextResume -Fixture $fixture
            if ($null -eq (Assert-NextResultPresent -Run $begin -Name "$tamper begin")) { continue }
            $record = Read-NextRecord -Fixture $fixture
            if ($null -eq $record) { Assert-True $false "${tamper}: durable record exists"; continue }
            Complete-NextRestart -Fixture $fixture
            switch ($tamper) {
                'pending' {
                    $pending = Get-Content -LiteralPath $fixture.pending -Raw | ConvertFrom-Json
                    $pending | Add-Member -NotePropertyName 'operatorChangedAfterBegin' -NotePropertyValue $true
                    Set-Content -LiteralPath $fixture.pending -Value ($pending | ConvertTo-Json -Depth 12) -Encoding UTF8
                }
                'backup' { Add-Content -LiteralPath (Join-Path $fixture.backup 'package.json') -Value ' ' -Encoding UTF8 }
                'live' { Update-NextState -Fixture $fixture -Mutation { param($State) $State.liveIdentity.rosterSha256 = '0' * 64 } }
            }
            $run = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
            $result = Get-NextRunJson -Run $run
            $reason = if ($null -ne $result) { [string]$result.error + [string]$result.reasonCode } else { $run.text }
            Assert-True ($run.code -ne 0 -or ($null -ne $result -and (Get-NextResultState -Result $result) -eq 'attention')) "binding [$tamper]: changed identity is rejected"
            Assert-Match $reason '(?i)hash|identity|drift|pending|backup|live' "binding [$tamper]: rejection names the failed binding"
            Assert-Equal 0 @(Get-NextMutatingOperations -Fixture $fixture).Count "binding [$tamper]: rejection has zero lifecycle/profile writes"
        }
    }

    Invoke-NextBlock 'process kill resumes the same identity without replaying a committed batch' {
        $fixture = New-NextResumeFixture -Name 'crash-resume'
        $begin = Invoke-NextResume -Fixture $fixture
        if ($null -eq (Assert-NextResultPresent -Run $begin -Name 'crash begin')) { return }
        $record = Read-NextRecord -Fixture $fixture
        if ($null -eq $record) { Assert-True $false 'crash: durable record exists'; return }
        Complete-NextRestart -Fixture $fixture
        Set-NextControl -Fixture $fixture -Values @{ crashAfter = 'commit:batch-1' }
        $killed = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$record.revision)
        Assert-True ($killed.code -ne 0) "crash: controlled child pwsh was killed after batch-1 commit (output: $($killed.text))"
        $crashRecord = Read-NextRecord -Fixture $fixture
        Assert-True ($null -ne $crashRecord) 'crash: durable record survives process kill'
        if ($null -eq $crashRecord) { return }
        Assert-True (@('committed', 'committed-degraded', 'attention', 'rolled-back') -notcontains (Get-NextResultState -Result $crashRecord)) 'crash: last durable state is nonterminal, not a false terminal commit'
        Assert-True ([long]$crashRecord.revision -gt [long]$record.revision) 'crash: progress was persisted with a newer revision before the kill'
        $identityAtCrash = Read-NextState -Fixture $fixture | Select-Object -ExpandProperty liveIdentity
        $batchCommitsBefore = @((Read-NextState -Fixture $fixture).operations | Where-Object { $_.operation -eq 'commit' -and $_.phase -eq 'batch-1' }).Count
        Assert-Equal 1 $batchCommitsBefore 'crash: batch-1 enabled set was committed before the kill'

        Set-NextControl -Fixture $fixture -Values @{ crashAfter = '' }
        $resumed = Invoke-NextResume -Fixture $fixture -Resume -ExpectedRevision ([long]$crashRecord.revision)
        $result = Assert-NextResultPresent -Run $resumed -Name 'same-identity resume'
        if ($null -eq $result) { return }
        Assert-Equal 'committed' (Get-NextResultState -Result $result) 'crash recovery: same identity resumes to committed'
        $finalRecord = Read-NextRecord -Fixture $fixture
        Assert-Equal ([string]$identityAtCrash.manifestSha256) ([string]$finalRecord.currentLiveIdentity.manifestSha256) 'crash recovery: live identity is unchanged across resume'
        Assert-Equal ([string]$identityAtCrash.coreVersion) ([string]$finalRecord.currentLiveIdentity.coreVersion) 'crash recovery: same core identity is required'
        $operations = @((Read-NextState -Fixture $fixture).operations)
        Assert-Equal 1 @($operations | Where-Object { $_.operation -eq 'commit' -and $_.phase -eq 'batch-1' }).Count 'crash recovery: externally committed batch-1 is not replayed'
        Assert-Equal 1 @($operations | Where-Object { $_.operation -eq 'commit' -and $_.phase -eq 'baseline' }).Count 'crash recovery: all-disable baseline is not replayed'
        Assert-Equal 'committed' (Get-NextResultState -Result $finalRecord) 'crash recovery: durable record reaches committed after same-identity resume'
        Assert-True ([long]$finalRecord.revision -gt [long]$crashRecord.revision) 'crash recovery: successful same-identity resume advances revision again'
    }

    Invoke-NextBlock 'a persisted batch larger than five fails closed' {
        $bundles = @('alpha-plugin', 'beta-plugin', 'gamma-plugin', 'delta-plugin', 'epsilon-plugin', 'zeta-plugin')
        $fixture = New-NextResumeFixture -Name 'oversized-batch' -Bundles $bundles -EnableBatches @([pscustomobject]@{ index = 1; bundles = $bundles })
        $run = Invoke-NextResume -Fixture $fixture
        $result = Assert-NextResultPresent -Run $run -Name 'batch limit'
        if ($null -eq $result) { return }
        $reason = [string]$result.error + [string]$result.reasonCode
        Assert-True ($run.code -ne 0 -or -not [bool]$result.ok) 'batch limit: a durable batch larger than five is rejected'
        Assert-Match $reason '(?i)batch|five|5|size' 'batch limit: rejection identifies the batch bound'
        Assert-Equal 0 @(Get-NextMutatingOperations -Fixture $fixture).Count 'batch limit: invalid plan has zero side effects'
    }
} finally {
    Remove-Item Env:FAKE_DESKTOP_RESUME_CONTROL -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL desktop-resume-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  x $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS desktop-resume-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
