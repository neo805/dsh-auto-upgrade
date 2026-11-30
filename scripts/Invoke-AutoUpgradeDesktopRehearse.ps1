<#
.SYNOPSIS  Rehearse a profile's bundle roster against a target DSH core without touching the source profile.
.DESCRIPTION
    The Desktop profile is managed exclusively by the Electron app: the external CLI refuses
    `--profile desktop`, and the Desktop core lives inside a read-only app.asar. This executor
    therefore rehearses the *roster* instead of switching the live profile:

        1. copy `<SourceProfile>` (package.json + cordis.patch.yml) into an isolated DSH_HOME as
           `<Profile>` and junction its node_modules to the source profile's tree;
        2. dump-compose that copy with the target core and record the incompatible bundles the
           core skips;
        3. boot the copy on port 0, probe `pluginInventory/list`, then run the staged activation
           engine against the copy only (all-disabled baseline -> batches -> final set), reusing
           the exact failure policy the live path uses;
        4. emit a roster plan: per bundle keep/disable, the incompatible list, the verified
           enabled set and per-phase probe evidence.

    The source profile is never written. The copy, the logs and the plan stay on disk as
    evidence until the operator removes the work directory.
.PARAMETER DshHome
    Source DSH home that owns the profile. Defaults to $env:DSH_HOME or ~/.dsh.
.PARAMETER SourceProfile
    Profile whose roster is rehearsed. Default 'desktop'.
.PARAMETER Profile
    Name of the isolated rehearsal copy. Must not be 'web' or 'desktop'.
.PARAMETER TargetCoreVersion
    Version the target core must report. Default '0.2.2-rc.3'.
.PARAMETER CorePath
    Installed target core package root (the directory containing package.json and lib/bin.js).
    When omitted the executor looks for a matching installed core (npm global, then the Web
    profile) and fails closed when none matches the requested version.
.PARAMETER WorkRoot
    Root for rehearsal work directories. Default $DSH_HOME/auto-upgrade/desktop-rehearsal.
.PARAMETER BatchSize
    Staged-activation batch size (1..5). Default 3.
.PARAMETER Bundles
    Subset of profile bundles to rehearse. Defaults to every bundle declared by the profile.
.PARAMETER OutputPath
    Plan JSON path. Default <WorkRoot>/<stamp>-roster-plan.json.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$SourceProfile = 'desktop',
    [string]$Profile = 'deskprep',
    [string]$TargetCoreVersion = '0.2.2-rc.3',
    [string]$CorePath,
    [string]$WorkRoot,
    [ValidateRange(1, 5)][int]$BatchSize = 3,
    [string[]]$Bundles,
    [int]$BootTimeoutMs = 120000,
    [int]$ProbeTimeoutSeconds = 15,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptRoot = $PSScriptRoot
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.ProfileActivation.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.LiveActivation.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.HostProbe.psm1') -Force
# ProfileActivation/LiveActivation re-import Isolation with -Force; importing it last keeps its
# exported helpers addressable in this session state.
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.Isolation.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.LoaderResolution.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.Sandbox.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.ServiceDependency.psm1') -Force

function Get-RehearseTextHash {
    param([AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.Convert]::ToHexString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant() }
    finally { $sha.Dispose() }
}
function Get-RehearseTreeIdentity {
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
function Get-RehearseSourceIdentity {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $manifestPath = Join-Path $ProfilePath 'package.json'
    $patchPath = Join-Path $ProfilePath 'cordis.patch.yml'
    $manifest = Get-JsonFile -Path $manifestPath
    $names = @($manifest.dsh.profile.bundles | ForEach-Object {
            if ($_ -is [string]) { [string]$_ } else { [string]$_.path }
        } | Sort-Object -CaseSensitive)
    return [ordered]@{
        manifestSha256    = Get-FileHashHex -Path $manifestPath
        patchSha256       = if (Test-Path -LiteralPath $patchPath -PathType Leaf) { Get-FileHashHex -Path $patchPath } else { '' }
        nodeModulesSha256 = Get-RehearseTextHash -Text (Get-RehearseTreeIdentity -Path (Join-Path $ProfilePath 'node_modules'))
        rosterSha256      = Get-RehearseTextHash -Text (ConvertTo-Json -InputObject ([string[]]$names) -Compress)
    }
}

function Resolve-RehearseHome {
    param([string]$Requested)
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { return [System.IO.Path]::GetFullPath($Requested) }
    if (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) { return [System.IO.Path]::GetFullPath($env:DSH_HOME) }
    return [System.IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.dsh'))
}

function Resolve-RehearseCore {
    param([string]$Requested, [string]$Version)
    $candidates = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { $candidates.Add([System.IO.Path]::GetFullPath($Requested)) }
    $npmCore = Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh'
    if (Test-Path -LiteralPath (Join-Path $npmCore 'package.json') -PathType Leaf) { $candidates.Add($npmCore) }
    $resolved = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in $candidates) {
        $manifestPath = Join-Path $candidate 'package.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
        $manifest = Get-JsonFile -Path $manifestPath
        $resolved.Add([pscustomobject]@{ path = $candidate; version = [string]$manifest.version; name = [string]$manifest.name })
    }
    foreach ($item in $resolved) {
        if ($item.version -ceq $Version) { return $item }
    }
    $seen = ($resolved | ForEach-Object { "$($_.path)@$($_.version)" }) -join '; '
    throw "rehearsal: no installed core matches target version '$Version' (looked at: $seen). Pass -CorePath."
}

function Resolve-RehearseNode {
    $command = Get-Command node -ErrorAction SilentlyContinue
    if ($null -eq $command) { throw 'rehearsal: node is not on PATH' }
    return [string]$command.Source
}

function Get-RehearseOptional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Read-RehearseFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $stream = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $reader = [System.IO.StreamReader]::new($stream)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Invoke-RehearseDump {
    param([string]$Node, [string]$CoreRoot, [string]$ProfileName, [string]$rehearsalHome, [int]$TimeoutMs)
    $bin = Join-Path $CoreRoot 'lib\bin.js'
    $arguments = @($bin, '--profile', $ProfileName, '--dump-config')
    $info = [System.Diagnostics.ProcessStartInfo]::new($Node)
    foreach ($argument in $arguments) { $null = $info.ArgumentList.Add([string]$argument) }
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.Environment['DSH_HOME'] = $rehearsalHome
    $info.Environment['DSH_PROFILE'] = $ProfileName
    $info.Environment['DSH_TELEMETRY_DISABLED'] = '1'
    $process = [System.Diagnostics.Process]::Start($info)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) {
        try { $process.Kill($true) } catch { }
        throw "rehearsal: dump-config did not finish within $TimeoutMs ms"
    }
    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    return [pscustomobject]@{ exitCode = $process.ExitCode; stdout = $stdout; stderr = $stderr }
}

function Get-RehearseSkippedBundles {
    param([string]$Text)
    $skipped = [System.Collections.Generic.List[object]]::new()
    foreach ($line in ($Text -split "`r?`n")) {
        $match = [regex]::Match($line, '(?i)skipping profile bundle\s+"?([^":\s]+)"?\s*:?\s*(.*)$')
        if ($match.Success) {
            $skipped.Add([pscustomobject]@{ bundle = [string]$match.Groups[1].Value; reason = ([string]$match.Groups[2].Value).Trim() })
        }
    }
    return @($skipped.ToArray())
}

function Start-RehearseHost {
    param([string]$Node, [string]$CoreRoot, [string]$ProfileName, [string]$rehearsalHome, [int]$TimeoutMs, [string]$LogDirectory, [object]$Sandbox)
    $bin = Join-Path $CoreRoot 'lib\bin.js'
    if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) { throw "rehearsal: target core has no lib\bin.js at $bin" }
    $stdoutPath = Join-Path $LogDirectory 'host.stdout.log'
    $stderrPath = Join-Path $LogDirectory 'host.stderr.log'
    $arguments = @(('"' + $bin + '"'), '--profile', $ProfileName, '--port', '0', '--no-open')
    $environment = @{
        DSH_HOME              = $rehearsalHome
        DSH_PROFILE           = $ProfileName
        DSH_TELEMETRY_DISABLED = '1'
    }
    if ($null -ne $Sandbox) {
        foreach ($key in @($Sandbox.environment.Keys)) { $environment[[string]$key] = [string]$Sandbox.environment[$key] }
    }
    $process = Start-Process -FilePath $Node -ArgumentList $arguments -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru -NoNewWindow -Environment $environment
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $url = $null
    while ($watch.ElapsedMilliseconds -lt $TimeoutMs) {
        if ($process.HasExited) { break }
        $text = Read-RehearseFile -Path $stdoutPath
        $match = [regex]::Match($text, 'http://127\.0\.0\.1:(\d+)/\?\S+')
        if ($match.Success) { $url = $match.Value; break }
        Start-Sleep -Milliseconds 100
    }
    if ($null -eq $url) {
        $stderr = (Read-RehearseFile -Path $stderrPath).Trim()
        try { if (-not $process.HasExited) { $null = & taskkill.exe /PID ([int]$process.Id) /T /F } } catch { }
        throw "rehearsal: host did not print a token URL (exit=$($process.HasExited); stderr=$stderr)"
    }
    $port = [int]([regex]::Match($url, ':(\d+)/').Groups[1].Value)
    return [pscustomobject]@{ ok = $true; process = $process; nodePid = [int]$process.Id; port = $port; url = $url }
}
function Stop-RehearseHost {
    param([object]$HostState, [string]$Node, [string]$CoreRoot)
    if ($null -eq $HostState) { return [pscustomobject]@{ ok = $true; pid = $null } }
    $process = $HostState.process
    if ($null -eq $process) { return [pscustomobject]@{ ok = $true; pid = $null } }
    $pidValue = [int]$process.Id
    if (-not $process.HasExited) {
        & taskkill.exe /PID $pidValue /T /F *> $null
        $null = $process.WaitForExit(15000)
        if (-not $process.HasExited) { return [pscustomobject]@{ ok = $false; pid = $pidValue; error = "rehearsal: host $pidValue did not exit" } }
    }
    return [pscustomobject]@{ ok = $true; pid = $pidValue }
}

$resolvedHome = Resolve-RehearseHome -Requested $DshHome
if ([string]::IsNullOrWhiteSpace($WorkRoot)) { $WorkRoot = Join-Path $resolvedHome 'auto-upgrade\desktop-rehearsal' }
$WorkRoot = [System.IO.Path]::GetFullPath($WorkRoot)
if ($Profile -in @('web', 'desktop')) { throw "rehearsal: '$Profile' is a live profile name; choose an isolated rehearsal name" }
$sourceProfilePath = Join-Path $resolvedHome (Join-Path 'profiles' $SourceProfile)
if (-not (Test-Path -LiteralPath (Join-Path $sourceProfilePath 'package.json') -PathType Leaf)) { throw "rehearsal: source profile '$SourceProfile' has no package.json under $sourceProfilePath" }
$sourceManifest = Get-JsonFile -Path (Join-Path $sourceProfilePath 'package.json')
$sourceBundles = @($sourceManifest.dsh.profile.bundles | ForEach-Object { [string]$_ } | Where-Object { $_ })
if ($sourceBundles.Count -eq 0) { throw "rehearsal: source profile '$SourceProfile' declares no dsh.profile.bundles" }
$testBundles = if ($null -ne $Bundles -and @($Bundles).Count -gt 0) { @($Bundles | ForEach-Object { [string]$_ }) } else { $sourceBundles }

$core = Resolve-RehearseCore -Requested $CorePath -Version $TargetCoreVersion
$node = Resolve-RehearseNode

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$work = Join-Path $WorkRoot ("$stamp-$Profile")
$rehearsalHome = Join-Path $work 'home'
$profilePath = Join-Path $rehearsalHome (Join-Path 'profiles' $Profile)
$null = New-Item -ItemType Directory -Path $profilePath -Force
Copy-Item -LiteralPath (Join-Path $sourceProfilePath 'package.json') -Destination (Join-Path $profilePath 'package.json') -Force
$sourcePatch = Join-Path $sourceProfilePath 'cordis.patch.yml'
if (Test-Path -LiteralPath $sourcePatch -PathType Leaf) { Copy-Item -LiteralPath $sourcePatch -Destination (Join-Path $profilePath 'cordis.patch.yml') -Force }
$originalPatch = Join-Path $work 'cordis.patch.yml.original'
if (Test-Path -LiteralPath (Join-Path $profilePath 'cordis.patch.yml') -PathType Leaf) { Copy-Item -LiteralPath (Join-Path $profilePath 'cordis.patch.yml') -Destination $originalPatch -Force }
$sourceModules = Join-Path $sourceProfilePath 'node_modules'
if (-not (Test-Path -LiteralPath $sourceModules -PathType Container)) { throw "rehearsal: source profile has no node_modules at $sourceModules" }
$sourceIdentityBefore = Get-RehearseSourceIdentity -ProfilePath $sourceProfilePath
# Copy the tree; a junction would let the rehearsal host write through to the live profile.
Copy-Item -LiteralPath $sourceModules -Destination (Join-Path $profilePath 'node_modules') -Recurse -Force
Set-Content -LiteralPath (Join-Path $work 'README.txt') -Value @(
    "Isolated roster rehearsal for profile '$SourceProfile' -> '$Profile'."
    "Source profile was only read. This copy and its logs/plan are evidence."
) -Encoding UTF8

$dump = Invoke-RehearseDump -Node $node -CoreRoot $core.path -ProfileName $Profile -RehearsalHome $rehearsalHome -TimeoutMs $BootTimeoutMs
Set-Content -LiteralPath (Join-Path $work 'dump.stdout.log') -Value $dump.stdout -Encoding UTF8
Set-Content -LiteralPath (Join-Path $work 'dump.stderr.log') -Value $dump.stderr -Encoding UTF8
if ($dump.exitCode -ne 0) { throw "rehearsal: dump-config exited $($dump.exitCode); see $(Join-Path $work 'dump.stderr.log')" }
$entries = @(ConvertFrom-AutoUpgradeConfigText -Text $dump.stdout)
if ($entries.Count -eq 0) { throw 'rehearsal: dump-config produced no composed entries' }
$skipped = @(Get-RehearseSkippedBundles -Text $dump.stderr)
$composedBundles = @($entries | ForEach-Object { [string]$_.name } | Where-Object { $_ })
$rehearsable = @($testBundles | Where-Object { $composedBundles -contains $_ })
$skippedNames = @($skipped | ForEach-Object { [string]$_.bundle })
if ($rehearsable.Count -eq 0) { throw 'rehearsal: no requested bundle is present in the composed configuration' }

$hostState = $null
$hostLog = Join-Path $work 'host.log'
# The rehearsal boots the target core with private XDG/TEMP roots. A daemon plugin that reads
# only HOME would otherwise attach to the production instance, exactly the failure that let a
# candidate rotate the live billion-context proxy. The production state roots are snapshotted so
# a stray writer is caught even when its plugin is not on the known-daemon list.
$sandbox = New-AutoUpgradeHostSandbox -Root (Join-Path $work 'sandbox') -Name 'rehearsal-host'
$script:rehearsalSandbox = $sandbox
$externalBefore = Get-AutoUpgradeExternalStateSnapshot
Add-Content -LiteralPath $hostLog -Value ("sandbox {0}" -f $sandbox.paths.state)
# A profile patch or agent preset that names a module subpath the target core no longer
# exports composes no session at all while every fiber still looks active. Resolve those
# references statically before spending minutes on staged activation.
$loader = Resolve-AutoUpgradeLoaderReferences -ProfilePath $profilePath -CorePath $core.path -Bundles @($rehearsable)
$blockingLoader = @($loader.references | Where-Object { -not $_.ok -and [bool]$_.blocking })
Add-Content -LiteralPath $hostLog -Value ("loader references={0} blockingFailures={1}" -f $loader.referenceCount, $blockingLoader.Count)
$startHost = {
    param([hashtable]$State)
    $script:hostState = Start-RehearseHost -Node $node -CoreRoot $core.path -ProfileName $Profile -RehearsalHome $rehearsalHome -TimeoutMs $BootTimeoutMs -LogDirectory $work -Sandbox $script:rehearsalSandbox
    Add-Content -LiteralPath $hostLog -Value ("start phase={0} pid={1} port={2}" -f $State.phase, $script:hostState.nodePid, $script:hostState.port)
    # A host crash must surface as a lifecycle failure in the activation engine, which is
    # the same contract the live adapter follows.
    return [pscustomobject]@{ ok = $true; pid = $script:hostState.nodePid; port = $script:hostState.port }
}
$stopHost = {
    param([hashtable]$State)
    $result = Stop-RehearseHost -HostState $script:hostState -Node $node -CoreRoot $core.path
    $script:hostState = $null
    Add-Content -LiteralPath $hostLog -Value ("stop phase={0} ok={1} pid={2}" -f $State.phase, $result.ok, $result.pid)
    return $result
}
$commitSet = {
    param([hashtable]$State)
    $result = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $profilePath -ConfigText $dump.stdout -Bundles @($rehearsable) -EnabledBundles @($State.enabledBundles)
    Add-Content -LiteralPath $hostLog -Value ("commit phase={0} enabled={1} disabledIds={2}" -f $State.phase, (@($State.enabledBundles) -join ','), (@($result.disabledEntryIds) -join ','))
    return [pscustomobject]@{ ok = $true; disabledEntryIds = @($result.disabledEntryIds); previousText = $result.previousText }
}
$script:rehearsalInfrastructureError = $null
$probeHost = {
    param([hashtable]$State)
    if ($null -eq $script:hostState) {
        $script:rehearsalInfrastructureError = 'rehearsal: probe called without a live host'
        return [pscustomobject]@{ ok = $false; entryCount = 0; activeCount = 0; failedBundles = @(); error = $script:rehearsalInfrastructureError }
    }
    $probe = Invoke-AutoUpgradeHostRpcProbe -Url $script:hostState.url -TimeoutSeconds $ProbeTimeoutSeconds
    if (-not [bool]$probe.ok -or [int]$probe.entryCount -eq 0) {
        # No per-plugin evidence exists when the transport/RPC itself failed. Attributing the
        # whole enabled set would turn an infrastructure outage into plugin failures.
        $script:rehearsalInfrastructureError = "rehearsal: host RPC is unavailable: $($probe.error)"
        Add-Content -LiteralPath $hostLog -Value ("probe phase={0} infrastructure-failure: {1}" -f $State.phase, $script:rehearsalInfrastructureError)
        return [pscustomobject]@{ ok = $false; entryCount = [int]$probe.entryCount; activeCount = 0; failedBundles = @(); entries = @(); error = $script:rehearsalInfrastructureError }
    }
    $active = @($probe.entries | Where-Object {
            ($_.enabledIsBoolean -eq $true) -and $_.enabled -eq $true -and ([string]$_.fiberPhase) -ceq 'active'
        } | ForEach-Object { [string]$_.moduleName })
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($State.enabledBundles)) {
        if ($active -notcontains [string]$name) { $missing.Add([string]$name) }
    }
    Add-Content -LiteralPath $hostLog -Value ("probe phase={0} ok={1} entries={2} active={3} missing={4}" -f $State.phase, $probe.ok, $probe.entryCount, $probe.activeCount, ($missing -join ','))
    return [pscustomobject]@{ ok = [bool]$probe.ok -and $missing.Count -eq 0; entryCount = $probe.entryCount; activeCount = $probe.activeCount; failedBundles = @($missing.ToArray()); entries = @($probe.entries); error = $probe.error }
}
$rollbackCore = { param([hashtable]$State) return [pscustomobject]@{ ok = $true } }
$detectConcurrent = { param([hashtable]$State) return [pscustomobject]@{ detected = $false; foreign = $false } }

$activation = $null
$failure = $null
$sessionSmoke = $null
if ($blockingLoader.Count -eq 0) {
    try {
        $activation = Invoke-AutoUpgradeLiveStagedActivation -ConfigText $dump.stdout -Bundles @($rehearsable) -BatchSize $BatchSize `
            -CommitEnabledSet $commitSet -StopHost $stopHost -StartHost $startHost -ProbeHost $probeHost `
            -RollbackCore $rollbackCore -DetectConcurrentHost $detectConcurrent
        # pluginInventory/list proves the host plane only: a preset that cannot compose fails
        # session/create while every fiber still reports active. Ask the live host for one
        # session before calling the roster ready.
        if ([string]$activation.terminal -in @('committed', 'committed-degraded') -and $null -ne $script:hostState) {
            $sessionSmoke = Invoke-AutoUpgradeHostSessionProbe -Url $script:hostState.url -Cwd $rehearsalHome -TimeoutSeconds $ProbeTimeoutSeconds
            Add-Content -LiteralPath $hostLog -Value ("session ok={0} sessionId={1}" -f $sessionSmoke.ok, $sessionSmoke.sessionId)
        }
    } catch {
        $failure = $_.Exception.Message
    } finally {
        $null = Stop-RehearseHost -HostState $script:hostState -Node $node -CoreRoot $core.path
        $script:hostState = $null
    }
}

$committed = @()
$failed = @()
$terminal = 'failed'
$reason = 'REHEARSAL_EXCEPTION'
$errorText = $failure
if ($null -ne $activation) {
    $committed = @($activation.committedEnabledBundles | ForEach-Object { [string]$_ })
    $failed = @($activation.failedBundles | ForEach-Object { [string]$_ })
    $terminal = [string]$activation.terminal
    $reason = [string]$activation.reasonCode
    $errorText = [string](Get-RehearseOptional -Object $activation -Name 'error')
}
if ($blockingLoader.Count -gt 0) {
    $committed = @()
    $failed = @()
    $terminal = 'attention'
    $reason = 'LOADER_ENTRY_UNRESOLVED'
    $details = @($blockingLoader | Select-Object -First 5 | ForEach-Object { "$($_.name) [$($_.scope)]: $($_.reason)" })
    $errorText = "loader references cannot be resolved against $($core.name)@$($core.version): " + ($details -join '; ')
}
if ($null -ne $sessionSmoke -and -not [bool]$sessionSmoke.ok) {
    $terminal = 'attention'
    $reason = 'PRESET_SESSION_FAILED'
    $errorText = "session smoke failed: $($sessionSmoke.error)"
}
if ($null -ne $script:rehearsalInfrastructureError) {
    $terminal = 'attention'
    $reason = 'PROBE_INFRASTRUCTURE_FAILED'
    $committed = @()
    $failed = @()
    $errorText = [string]$script:rehearsalInfrastructureError
}

$externalState = $null
try {
    $externalState = Compare-AutoUpgradeExternalState -Before $externalBefore -After (Get-AutoUpgradeExternalStateSnapshot)
    if ([bool]$externalState.changed) {
        $terminal = 'attention'
        $reason = 'EXTERNAL_STATE_TOUCHED'
        $errorText = 'rehearsal host changed production daemon state: ' + (@($externalState.changes | ForEach-Object { [string]$_.path }) -join ', ')
        Add-Content -LiteralPath $hostLog -Value ("external state touched: {0}" -f (@($externalState.changes | ForEach-Object { [string]$_.path }) -join ','))
    }
} catch {
    $terminal = 'attention'
    $reason = 'EXTERNAL_STATE_UNVERIFIED'
    $errorText = "production daemon state could not be compared: $($_.Exception.Message)"
}

$sourceIdentityAfter = Get-RehearseSourceIdentity -ProfilePath $sourceProfilePath
foreach ($name in @('manifestSha256', 'patchSha256', 'nodeModulesSha256', 'rosterSha256')) {
    if ([string]$sourceIdentityBefore[$name] -cne [string]$sourceIdentityAfter[$name]) {
        $terminal = 'attention'
        $reason = 'SOURCE_PROFILE_DRIFT'
        $committed = @()
        $failed = @()
        $errorText = "rehearsal source profile changed during the run: $name"
        break
    }
}

$planBundles = [System.Collections.Generic.List[object]]::new()
foreach ($name in @($testBundles)) {
    $version = $null
    $manifest = Join-Path (Join-Path $sourceModules $name) 'package.json'
    if (Test-Path -LiteralPath $manifest -PathType Leaf) { try { $version = [string](Get-JsonFile -Path $manifest).version } catch { } }
    if (-not $version) {
        $dependencies = $null
        if ($sourceManifest -is [System.Collections.IDictionary] -and $sourceManifest.Contains('dependencies')) { $dependencies = $sourceManifest['dependencies'] }
        if ($null -ne $dependencies -and $dependencies.Contains([string]$name)) {
            $version = ([string]$dependencies[[string]$name]) -replace '^[^0-9]*', ''
        }
    }
    $skippedInfo = $skipped | Where-Object { [string]$_.bundle -eq [string]$name } | Select-Object -First 1
    $isolatableNames = @((Get-AutoUpgradeIsolatableBundles -Bundles @($name)).bundles)
    if ($isolatableNames.Count -eq 0) {
        $decision = 'keep'
        $reasonText = 'platform keep-list bundle; the activation engine never disables it'
    } elseif ($null -ne $skippedInfo) {
        $decision = 'disable'
        $reasonText = "incompatible with target core: $($skippedInfo.reason)"
    } elseif ($committed -contains [string]$name) {
        $decision = 'enable'
        $reasonText = 'verified active in the target-core rehearsal'
    } elseif ($failed -contains [string]$name) {
        $decision = 'disable'
        $reasonText = 'probe failed during staged activation'
    } else {
        $decision = 'disable'
        $reasonText = 'not verified active in the target-core rehearsal'
    }
    $planBundles.Add([pscustomobject][ordered]@{ name = [string]$name; version = $version; decision = $decision; reason = $reasonText })
}

# A third-party bundle may provide a service a built-in preset injects (billion-context provides
# biliBasicCompactionPolicy for preset-standard/ptc/minimal/cordis). Staging it off parks every
# preset in `pending (waiting for service: ...)`, and the resume session then cannot be created.
# Raise that here, while the roster is still being planned, instead of at preparation time.
$serviceDemands = @(Get-AutoUpgradeServiceDemands -ProfilePath $sourceProfilePath -Bundles @($testBundles))
$serviceNames = @($serviceDemands | ForEach-Object { [string]$_.services } | Sort-Object -Unique)
$stagedCandidates = @($planBundles | Where-Object { $_.decision -eq 'disable' } | ForEach-Object { [string]$_.name } |
        Where-Object { @((Get-AutoUpgradeIsolatableBundles -Bundles @($_)).bundles).Count -gt 0 })
$serviceProviders = @(Resolve-AutoUpgradeServiceProviders -ProfilePath $sourceProfilePath -Bundles $stagedCandidates -Services $serviceNames)
$stagedPlan = Resolve-AutoUpgradeStagedDisableSet -Candidates $stagedCandidates -Demands $serviceDemands -Providers $serviceProviders
$keptEnabled = @($stagedPlan.keptEnabled)
if ($keptEnabled.Count -gt 0) {
    foreach ($kept in $keptEnabled) {
        $decision = $planBundles | Where-Object { [string]$_.name -eq [string]$kept.name } | Select-Object -First 1
        if ($null -ne $decision) {
            $decision.decision = 'keep'
            $decision.reason = "kept enabled: provides $(@($kept.services) -join ', ') injected by $(@($kept.rows) -join ', '); disabling it would leave those presets pending"
        }
        if ($committed -notcontains [string]$kept.name) {
            $terminal = 'attention'
            $reason = 'PRESET_SERVICE_DEPENDENCY_CONFLICT'
            $errorText = "bundle '$(kept.name)' provides $(@($kept.services) -join ', ') required by $(@($kept.rows) -join ', ') but was not verified active; staging it off locks every preset, keeping it breaks first boot"
        }
    }
}
# Staging set after the service rule: what preparation will actually disable.
$stagedBundleNames = @($planBundles | Where-Object { $_.decision -eq 'disable' } | ForEach-Object { [string]$_.name })

$plan = [pscustomobject][ordered]@{
    schemaVersion        = 1
    kind                 = 'desktop-roster-rehearsal'
    generatedAt          = (Get-Date).ToUniversalTime().ToString('o')
    sourceProfile        = $SourceProfile
    rehearsalProfile     = $Profile
    workDirectory        = $work
    isolatedHome         = $rehearsalHome
    sourceProfilePath    = $sourceProfilePath
    sourceIdentity       = [pscustomobject]$sourceIdentityBefore
    targetCoreVersion    = [string]$core.version
    targetCorePath       = [string]$core.path
    node                 = $node
    batchSize            = $BatchSize
    requestedBundles     = @($testBundles)
    rehearsableBundles   = @($rehearsable)
    incompatibleBundles  = @($skipped | ForEach-Object { [pscustomobject][ordered]@{ name = [string]$_.bundle; reason = [string]$_.reason } })
    keptEnabled          = @($keptEnabled | ForEach-Object { [pscustomobject][ordered]@{ name = [string]$_.name; reason = [string]$_.reason; services = @($_.services); rows = @($_.rows) } })
    stagedDisableBundles = @($stagedBundleNames)
    skippedByComposition = @($skippedNames)
    loaderRisks          = @($loader.references | Where-Object { -not $_.ok } | ForEach-Object {
            [pscustomobject][ordered]@{
                name     = [string]$_.name
                scope    = [string]$_.scope
                file     = [string]$_.file
                line     = [int]$_.line
                blocking = [bool]$_.blocking
                reason   = [string]$_.reason
            }
        })
    loaderBlockingRisks  = @($blockingLoader | ForEach-Object {
            [pscustomobject][ordered]@{
                name   = [string]$_.name
                scope  = [string]$_.scope
                file   = [string]$_.file
                line   = [int]$_.line
                reason = [string]$_.reason
            }
        })
    sessionSmoke         = $sessionSmoke
    sandbox              = [ordered]@{
        root = $sandbox.root
        environment = [ordered]@{
            XDG_STATE_HOME  = [string]$sandbox.environment['XDG_STATE_HOME']
            XDG_DATA_HOME   = [string]$sandbox.environment['XDG_DATA_HOME']
            XDG_CACHE_HOME  = [string]$sandbox.environment['XDG_CACHE_HOME']
            XDG_CONFIG_HOME = [string]$sandbox.environment['XDG_CONFIG_HOME']
            TEMP            = [string]$sandbox.environment['TEMP']
            TMP             = [string]$sandbox.environment['TMP']
        }
    }
    externalState        = $externalState
    terminal             = $terminal
    reasonCode           = $reason
    error                = $errorText
    committedEnabledBundles = @($committed)
    failedBundles        = @($failed)
    bundles              = @($planBundles.ToArray())
    evidence             = [ordered]@{
        dumpStdout = (Join-Path $work 'dump.stdout.log')
        dumpStderr = (Join-Path $work 'dump.stderr.log')
        hostLog    = $hostLog
        originalPatch = if (Test-Path -LiteralPath $originalPatch -PathType Leaf) { $originalPatch } else { $null }
        rehearsedPatch = (Join-Path $profilePath 'cordis.patch.yml')
    }
}
if ([string]::IsNullOrWhiteSpace($OutputPath)) { $OutputPath = Join-Path $WorkRoot ("$stamp-roster-plan.json") }
$plan | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $OutputPath -Encoding UTF8
$markdownPath = [System.IO.Path]::ChangeExtension($OutputPath, '.md')
$markdown = [System.Collections.Generic.List[string]]::new()
$markdown.Add("# Desktop 插件预演报告（$SourceProfile -> $Profile）")
$markdown.Add('')
$markdown.Add("- 目标核心：``$($core.name)@$($core.version)``（``$($core.path)``）")
$markdown.Add("- 来源 profile：``$sourceProfilePath``（只读，未修改）")
$markdown.Add("- 隔离预演目录：``$work``")
$markdown.Add("- 结果：``$terminal`` / ``$reason``；已启用 $($committed.Count) 个，失败 $($failed.Count) 个，跳过 $($skippedNames.Count) 个")
$markdown.Add('')
$markdown.Add('| 插件 | 当前版本 | 结论 | 说明 |')
$markdown.Add('| --- | --- | --- | --- |')
foreach ($bundle in @($planBundles.ToArray())) {
    $markdown.Add("| ``$($bundle.name)`` | $($bundle.version) | $($bundle.decision) | $($bundle.reason) |")
}
$markdown.Add('')
if ($skippedNames.Count -gt 0) {
    $markdown.Add('## 目标核心自动跳过（不兼容，需人工决定升级或保持停用）')
    $markdown.Add('')
    foreach ($item in @($skipped)) { $markdown.Add("- ``$($item.bundle)``：$($item.reason)") }
    $markdown.Add('')
}
$loaderProblems = @($loader.references | Where-Object { -not $_.ok })
if ($loaderProblems.Count -gt 0) {
    $markdown.Add('## 加载器引用风险（针对目标核心静态解析）')
    $markdown.Add('')
    foreach ($item in @($loaderProblems)) {
        $severity = if ([bool]$item.blocking) { '阻断' } else { '提示' }
        $markdown.Add("- [$severity] ``$($item.name)``（$($item.scope)，$([System.IO.Path]::GetFileName([string]$item.file)):$($item.line)）：$($item.reason)")
    }
    $markdown.Add('')
}
if ($null -ne $sessionSmoke) {
    $markdown.Add("- 会话冒烟（``session/create``）：ok=$($sessionSmoke.ok)，sessionId=$($sessionSmoke.sessionId)，耗时 $($sessionSmoke.durationMs) ms")
    $markdown.Add('')
}
$markdown.Add('## 证据')
$markdown.Add('')
$markdown.Add("- dump 标准输出：``$(Join-Path $work 'dump.stdout.log')``")
$markdown.Add("- dump 标准错误（含跳过原因）：``$(Join-Path $work 'dump.stderr.log')``")
$markdown.Add("- 阶段日志：``$hostLog``")
$markdown.Add('')
$markdown.Add('本报告由隔离预演生成，未写入来源 profile；Desktop 本体升级仍由用户点击应用更新完成。')
$markdown -join [Environment]::NewLine | Set-Content -LiteralPath $markdownPath -Encoding UTF8
$latestPlan = Join-Path $WorkRoot 'desktop-roster-plan.latest.json'
$plan | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $latestPlan -Encoding UTF8
[pscustomobject][ordered]@{
    ok           = ($terminal -in @('committed', 'committed-degraded')) -and [string]::IsNullOrWhiteSpace($errorText)
    plan         = $OutputPath
    markdown     = $markdownPath
    work         = $work
    targetCore   = "$($core.version) @ $($core.path)"
    terminal     = $terminal
    reasonCode   = $reason
    committed    = @($committed)
    failed       = @($failed)
    incompatible = @($skippedNames)
} | ConvertTo-Json -Depth 8
