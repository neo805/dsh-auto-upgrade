# Normal Web-host adapter for the durable live-activation supervisor.
# It starts one real DSH Web host at a time, commits the verified enabled set to
# the profile before each start, and attaches the existing RPC probe to the
# host it owns. It never kills a host it did not start by PID.

$script:WebHostAdapterModuleRoot = $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.HostProbe.psm1') -Force -Global
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.ProfileActivation.psm1') -Force -Global

function Get-WebHostAdapterOptional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Copy-WebHostAdapterProfile {
    param([string]$Source, [string]$Destination)
    if ([string]::IsNullOrWhiteSpace($Source) -or -not (Test-Path -LiteralPath $Source -PathType Container)) {
        throw "web host adapter: fixture profile '$Source' does not exist"
    }
    if ([System.IO.Path]::GetFullPath($Source).TrimEnd('\') -eq [System.IO.Path]::GetFullPath($Destination).TrimEnd('\')) {
        return
    }
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    Copy-Item -Path (Join-Path $Source '*') -Destination $Destination -Recurse -Force
}

function Redact-WebHostAdapterText {
    <# .SYNOPSIS Remove credentials and user absolute paths before text can be persisted. #>
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $value = $Text
    $value = [regex]::Replace($value, '(?i)\b(token|access_token|refresh_token|secret|password|passwd|api[_-]?key)=([^&\s"'']+)', '$1=REDACTED')
    $value = [regex]::Replace($value, '(?i)(Cookie:\s*)[^\r\n]*', '$1[REDACTED]')
    $value = [regex]::Replace($value, '(?i)(Bearer\s+)\S+', '$1[REDACTED]')
    $value = [regex]::Replace($value, '[A-Za-z]:\\[^\s"'')]*', '$DSH_HOME')
    return $value
}

function Stop-WebHostAdapterProcess {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return [pscustomobject]@{ ok = $true; pid = 0 } }
    try {
        if (-not $Process.HasExited) {
            $kill = Start-Process -FilePath 'taskkill.exe' -ArgumentList @('/PID', [string]$Process.Id, '/T', '/F') -NoNewWindow -Wait -PassThru
            $null = $Process.WaitForExit(10000)
            $exitCode = if ($null -ne $kill -and $null -ne $kill.ExitCode) { [int]$kill.ExitCode } else { 0 }
            if ($exitCode -ne 0) {
                return [pscustomobject]@{ ok = $false; pid = [int]$Process.Id; error = "stop was not verified: taskkill exited $exitCode" }
            }
        }
        if (-not $Process.HasExited) {
            return [pscustomobject]@{ ok = $false; pid = [int]$Process.Id; error = 'stop was not verified: process is still running' }
        }
        Remove-WebHostAdapterOwnedHost -ProcessId ([int]$Process.Id)
        return [pscustomobject]@{ ok = $true; pid = [int]$Process.Id }
    } catch {
        return [pscustomobject]@{ ok = $false; pid = [int]$Process.Id; error = (Redact-WebHostAdapterText -Text $_.Exception.Message) }
    }
}

function Get-WebHostAdapterProcesses {
    param([string]$Profile, [AllowNull()][object[]]$Processes)
    $pattern = '(?i)(?:--profile[=\s]+|\\profiles\\)' + [regex]::Escape($Profile) + '(?:[\\\s"]|$)'
    $source = if ($null -ne $Processes) { $Processes } else { @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue) }
    return @($source | Where-Object {
        $command = [string]$_.CommandLine
        $_.ProcessId -ne $PID -and $command -and $command -match $pattern -and
        $command -notmatch '(?i)Invoke-AutoUpgradeSupervisor\.ps1' -and
        ($command -match '(?i)(?:\\|/)bin\.js' -or $command -match '(?i)(?:^|[\\\s"])dsh(?:\.cmd|\.exe)?"?(?:\s|$)')
    })
}

function Get-WebHostAdapterOwnedProcessTree {
    <#
    .SYNOPSIS  Snapshot the process ids that belong to one started host.
    .DESCRIPTION  `dsh.cmd` is a wrapper: the process this adapter starts is a shell whose
                  child is the node listener. Detection enumerates listeners by profile, so
                  without the tree the adapter's own listener looks like a foreign host.
    #>
    param([int]$RootProcessId)
    $ids = [System.Collections.Generic.HashSet[int]]::new()
    if ($RootProcessId -le 0) { return @() }
    $null = $ids.Add($RootProcessId)
    $source = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    for ($depth = 0; $depth -lt 4; $depth++) {
        $added = $false
        foreach ($process in $source) {
            if ($ids.Contains([int]$process.ParentProcessId) -and -not $ids.Contains([int]$process.ProcessId)) {
                $null = $ids.Add([int]$process.ProcessId)
                $added = $true
            }
        }
        if (-not $added) { break }
    }
    return @($ids)
}

function Get-WebHostAdapterRegistryPath {
    return (Join-Path ([System.IO.Path]::GetTempPath()) 'dsh-auto-upgrade-owned-hosts.json')
}

function Get-WebHostAdapterProcessStamp {
    param([AllowNull()][object]$Process)
    if ($null -eq $Process) { return '' }
    $created = Get-WebHostAdapterOptional -Object $Process -Name 'CreationDate'
    if ($null -eq $created) { return '' }
    return ([datetime]$created).ToUniversalTime().ToString('yyyyMMddHHmmss')
}

function Read-WebHostAdapterOwnedHosts {
    $path = Get-WebHostAdapterRegistryPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
    try { $parsed = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { return @() }
    return @($parsed | Where-Object { $null -ne $_ -and $null -ne (Get-WebHostAdapterOptional -Object $_ -Name 'pid') })
}

function Write-WebHostAdapterOwnedHosts {
    param([AllowNull()][object[]]$Entries)
    $path = Get-WebHostAdapterRegistryPath
    $temp = "$path.$PID.tmp"
    $payload = if ($null -eq $Entries -or @($Entries).Count -eq 0) { '[]' } else { @($Entries) | ConvertTo-Json -Depth 6 -Compress }
    Set-Content -LiteralPath $temp -Value $payload -Encoding UTF8
    Move-Item -LiteralPath $temp -Destination $path -Force
}

function Invoke-WebHostAdapterRegistryLock {
    param([Parameter(Mandatory = $true)][scriptblock]$Action)
    $mutex = $null
    try {
        $mutex = [System.Threading.Mutex]::new($false, 'Local\DSHAU-OwnedHostRegistry')
        if (-not $mutex.WaitOne(10000)) { throw 'web host adapter: owned-host registry lock timed out' }
        & $Action
    } finally {
        if ($null -ne $mutex) {
            try { $mutex.ReleaseMutex() } catch { }
            $mutex.Dispose()
        }
    }
}

function Test-WebHostAdapterOwnedHostEntryLive {
    param([Parameter(Mandatory = $true)][object]$Entry)
    $pidValue = [int](Get-WebHostAdapterOptional -Object $Entry -Name 'pid')
    if ($pidValue -le 0) { return $false }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$pidValue" -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $false }
    return (Test-WebHostAdapterOwnedHostProcess -Process $process -Entries @($Entry))
}

function Add-WebHostAdapterOwnedHost {
    <# .SYNOPSIS  Persist the rollout-owned host identity (PID + command line + start time). #>
    param([int]$ProcessId, [AllowNull()][string]$CommandLine, [AllowNull()][string]$StartTime, [string]$Profile, [string]$DshHome)
    if ($ProcessId -le 0) { return }
    Invoke-WebHostAdapterRegistryLock {
        # Drop entries whose process is gone (or whose PID was reused): the registry
        # is a live ownership map, not an append-only log.
        $entries = @(Read-WebHostAdapterOwnedHosts | Where-Object {
            [int](Get-WebHostAdapterOptional -Object $_ -Name 'pid') -ne $ProcessId -and
            (Test-WebHostAdapterOwnedHostEntryLive -Entry $_)
        })
        $entries += [pscustomobject]@{
            pid          = $ProcessId
            commandLine  = [string]$CommandLine
            startTime    = [string]$StartTime
            profile      = [string]$Profile
            dshHome      = [string]$DshHome
            owner        = 'auto-upgrade'
            registeredAt = [DateTime]::UtcNow.ToString('o')
        }
        Write-WebHostAdapterOwnedHosts -Entries $entries
    }
}

function Remove-WebHostAdapterOwnedHost {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return }
    try {
        Invoke-WebHostAdapterRegistryLock {
            $entries = @(Read-WebHostAdapterOwnedHosts | Where-Object {
                [int](Get-WebHostAdapterOptional -Object $_ -Name 'pid') -ne $ProcessId -and
                (Test-WebHostAdapterOwnedHostEntryLive -Entry $_)
            })
            Write-WebHostAdapterOwnedHosts -Entries $entries
        }
    } catch { }
}

function Test-WebHostAdapterOwnedHostProcess {
    param([Parameter(Mandatory = $true)][object]$Process, [AllowNull()][object[]]$Entries)
    $pidValue = [int]$Process.ProcessId
    $command = [string]$Process.CommandLine
    $stamp = Get-WebHostAdapterProcessStamp -Process $Process
    foreach ($entry in @($Entries)) {
        if ([int](Get-WebHostAdapterOptional -Object $entry -Name 'pid') -ne $pidValue) { continue }
        $entryCommand = [string](Get-WebHostAdapterOptional -Object $entry -Name 'commandLine')
        if ($entryCommand -and $command -and $entryCommand -cne $command) { continue }
        $entryStamp = [string](Get-WebHostAdapterOptional -Object $entry -Name 'startTime')
        if ($entryStamp -and $stamp -and $entryStamp -cne $stamp) { continue }
        return $true
    }
    return $false
}

function Stop-WebHostAdapterStaleOwnedHosts {
    <#
    .SYNOPSIS  Stop rollout-owned hosts left behind by an earlier adapter instance.
    .DESCRIPTION  A worker can die between StartHost and StopHost. The registry is the durable
                  record of such hosts, so a resumed worker must reclaim them before starting its
                  own: otherwise every resume leaves another listener on the same profile. Only an
                  entry whose pid, command line and start time still match is killed; anything else
                  is dropped from the registry by the stop path without being touched.
                  The supervisor profile lease guarantees that no second transaction is running a
                  handler for this profile, so a live rollout-owned host here is a leftover.
    #>
    param([Parameter(Mandatory = $true)][string]$DshHome, [Parameter(Mandatory = $true)][string]$Profile)
    $fullHome = [System.IO.Path]::GetFullPath($DshHome)
    $targets = @(Read-WebHostAdapterOwnedHosts | Where-Object {
            $entryHome = [string](Get-WebHostAdapterOptional -Object $_ -Name 'dshHome')
            $entryProfile = [string](Get-WebHostAdapterOptional -Object $_ -Name 'profile')
            if ([string]::IsNullOrWhiteSpace($entryHome) -or [string]::IsNullOrWhiteSpace($entryProfile)) { return $false }
            if ($entryProfile -cne $Profile) { return $false }
            $homeMatches = try {
                [string]::Equals([System.IO.Path]::GetFullPath($entryHome), $fullHome, [System.StringComparison]::OrdinalIgnoreCase)
            } catch { $false }
            return ($homeMatches -and (Test-WebHostAdapterOwnedHostEntryLive -Entry $_))
        })
    $stopped = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $targets) {
        $processId = [int](Get-WebHostAdapterOptional -Object $entry -Name 'pid')
        if ($processId -le 0 -or $processId -eq $PID) { continue }
        try {
            $process = Get-Process -Id $processId -ErrorAction Stop
        } catch {
            Remove-WebHostAdapterOwnedHost -ProcessId $processId
            continue
        }
        $result = Stop-WebHostAdapterProcess -Process $process
        $stopped.Add([pscustomobject]@{
                pid   = $processId
                ok    = [bool](Get-WebHostAdapterOptional -Object $result -Name 'ok')
                error = [string](Get-WebHostAdapterOptional -Object $result -Name 'error')
            })
    }
    return @($stopped)
}

function Resolve-AutoUpgradeWebHostCommand {
    <#
    .SYNOPSIS  Normalize a dsh command to something CreateProcess can launch.
    .DESCRIPTION  PowerShell's command table returns `dsh.ps1` first on this machine. Handing a
                  .ps1 path to Start-Process goes through ShellExecute and raises the Windows
                  "choose an app" dialog when .ps1 has no association — which is exactly what an
                  operator sees as random popups during an upgrade. Always resolve to the sibling
                  .cmd/.exe first.
    #>
    param([Parameter(Mandatory = $true)][string]$DshCommand)
    $candidate = $DshCommand
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $candidate = (Resolve-Path -LiteralPath $candidate).Path
    } else {
        $found = Get-Command -Name $DshCommand -CommandType Application, ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $found) { throw "dsh command not found: $DshCommand; pass the .cmd/.exe shim explicitly" }
        $candidate = [string]$found.Source
    }
    if ($candidate -notmatch '\.ps1$') { return $candidate }
    foreach ($extension in @('.cmd', '.exe', '.bat')) {
        $sibling = [System.IO.Path]::ChangeExtension($candidate, $extension)
        if (Test-Path -LiteralPath $sibling -PathType Leaf) { return (Resolve-Path -LiteralPath $sibling).Path }
    }
    throw "dsh resolved to a PowerShell script with no executable shim: $candidate"
}
function Register-WebHostAdapterStartedHost {
    <#
    .SYNOPSIS  Mark the host a launcher just started as rollout-owned.
    .DESCRIPTION  A host started by Start-AutoUpgradeWebHost.ps1 is ours: it exists because
    this plugin restarted it. Without the registry entry the next live activation sees a
    matching command line it does not own and refuses with CONCURRENT_HOST_DETECTED, which
    strands every verified core upgrade at phase=promoted. The launcher only knows the
    wrapper pid, so resolve the descendant node host and register that identity instead.
    #>
    param(
        [Parameter(Mandatory = $true)][int]$WrapperProcessId,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$Profile,
        [int]$WaitSeconds = 15
    )
    if ($WrapperProcessId -le 0) { return $null }
    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $WaitSeconds))
    while ((Get-Date) -lt $deadline) {
        $candidates = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
            $_.CommandLine -and
            $_.CommandLine -match 'bin\.js' -and
            $_.CommandLine -match ('--profile\s+"?' + [regex]::Escape($Profile) + '\b')
        })
        if ($candidates.Count -gt 0) {
            $host = $candidates[0]
            $startTime = try { ([Management.ManagementDateTimeConverter]::ToDateTime($host.CreationDate)).ToUniversalTime().ToString('o') } catch { $null }
            if ([string]::IsNullOrWhiteSpace($startTime)) { $startTime = (Get-Process -Id $host.ProcessId -ErrorAction SilentlyContinue).StartTime.ToUniversalTime().ToString('o') }
            Add-WebHostAdapterOwnedHost -ProcessId ([int]$host.ProcessId) -CommandLine ([string]$host.CommandLine) -StartTime $startTime -Profile $Profile -DshHome $DshHome
            return [pscustomobject]@{ pid = [int]$host.ProcessId; commandLine = [string]$host.CommandLine; startTime = $startTime }
        }
        Start-Sleep -Milliseconds 250
    }
    return $null
}
function New-AutoUpgradeWebHostAdapter {
    <#
    .SYNOPSIS  Build the six callbacks consumed by Invoke-AutoUpgradeLiveStagedActivation.
    .DESCRIPTION
      StopHost kills only the process this adapter started. StartHost launches a
      real `dsh --profile <name> --port 0 --no-open` process and waits for its
      token URL. ProbeHost attaches the existing pluginInventory RPC probe and
      checks that every enabled bundle has an active inventory entry. CommitEnabledSet
      writes the managed live `cordis.patch.yml` block and records the original
      bytes for RollbackCore.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ConfigText,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = 90
    )
    $dshHomeFull = [System.IO.Path]::GetFullPath($DshHome)
    $profileFull = [System.IO.Path]::GetFullPath($ProfilePath)
    $targetProfile = Join-Path (Join-Path $dshHomeFull 'profiles') $Profile
    Copy-WebHostAdapterProfile -Source $profileFull -Destination $targetProfile
    $liveDir = Join-Path (Join-Path $dshHomeFull 'auto-upgrade') 'live'
    New-Item -ItemType Directory -Force -Path $liveDir | Out-Null
    $state = @{
        Process       = $null
        Url           = $null
        PreviousText  = $null
        HasPrevious   = $false
        LastProbe     = $null
        Stdout        = Join-Path $liveDir 'stdout.log'
        Stderr        = Join-Path $liveDir 'stderr.log'
    }
    $bundlesList = @($Bundles)

    $stopHost = {
        param($Context)
        $stopped = AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
        if ([bool]$stopped.ok) {
            $state.Process = $null
            $state.Url = $null
            # A previous worker of this profile may have died with its host still running.
            foreach ($stale in @(AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterStaleOwnedHosts -DshHome $dshHomeFull -Profile $Profile)) {
                if (-not [bool]$stale.ok) {
                    return [pscustomobject]@{ ok = $false; pid = [int]$stale.pid; error = "leftover rollout host $($stale.pid) could not be stopped: $($stale.error)" }
                }
            }
        }
        return $stopped
    }.GetNewClosure()

    $commitEnabledSet = {
        param($Context)
        $enabled = @(AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $Context -Name 'enabledBundles')
        $result = AutoUpgrade.ProfileActivation\Set-AutoUpgradeProfileEnabledBundles -ProfilePath $targetProfile -ConfigText $ConfigText -Bundles $bundlesList -EnabledBundles $enabled
        if (-not $state.HasPrevious) {
            $state.PreviousText = $result.previousText
            $state.HasPrevious = $true
        }
        return [pscustomobject]@{ ok = [bool]$result.ok; path = $result.path; disabledEntryIds = @($result.disabledEntryIds) }
    }.GetNewClosure()

    $startHost = {
        param($Context)
        $previousStop = AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
        if (-not [bool]$previousStop.ok) { return [pscustomobject]@{ ok = $false; pid = 0; error = [string]$previousStop.error } }
        $state.Process = $null
        $state.Url = $null
        # A resumed worker starts with no in-memory process, but the registry still names the
        # host its predecessor started. Reclaim those before listening on this profile again.
        foreach ($stale in @(AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterStaleOwnedHosts -DshHome $dshHomeFull -Profile $Profile)) {
            if (-not [bool]$stale.ok) {
                return [pscustomobject]@{ ok = $false; pid = 0; error = "leftover rollout host $($stale.pid) could not be stopped: $($stale.error)" }
            }
        }
        Remove-Item -LiteralPath $state.Stdout, $state.Stderr -Force -ErrorAction SilentlyContinue
        $previousHome = $env:DSH_HOME
        $previousProfile = $env:DSH_PROFILE
        try {
            $env:DSH_HOME = $dshHomeFull
            $env:DSH_PROFILE = $Profile
            $arguments = @('--profile', $Profile, '--port', '0', '--no-open')
            $process = Start-Process -FilePath (Resolve-AutoUpgradeWebHostCommand -DshCommand $DshCommand) -ArgumentList $arguments -PassThru -NoNewWindow `
                -RedirectStandardOutput $state.Stdout -RedirectStandardError $state.Stderr
            $state.Process = $process
            $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
            while ([DateTime]::UtcNow -lt $deadline) {
                if (Test-Path -LiteralPath $state.Stdout) {
                    $match = Select-String -LiteralPath $state.Stdout -Pattern 'http://127\.0\.0\.1:\d+/\?\S+' -ErrorAction SilentlyContinue | Select-Object -First 1
                    if ($null -ne $match) {
                        $urlMatch = [regex]::Match([string]$match.Line, 'http://127\.0\.0\.1:\d+/\?\S+')
                        if ($urlMatch.Success) {
                            $state.Url = $urlMatch.Value
                            $cim = Get-CimInstance Win32_Process -Filter "ProcessId=$($process.Id)" -ErrorAction SilentlyContinue
                            AutoUpgrade.WebHostAdapter\Add-WebHostAdapterOwnedHost -ProcessId ([int]$process.Id) `
                                -CommandLine ([string]$cim.CommandLine) `
                                -StartTime (AutoUpgrade.WebHostAdapter\Get-WebHostAdapterProcessStamp -Process $cim) `
                                -Profile $Profile -DshHome $dshHomeFull
                            return [pscustomobject]@{ ok = $true; pid = [int]$process.Id; port = ([uri]$state.Url).Port }
                        }
                    }
                }
                if ($process.HasExited) { break }
                Start-Sleep -Milliseconds 200
            }
            $tail = if (Test-Path -LiteralPath $state.Stderr) { (Get-Content -LiteralPath $state.Stderr -Tail 8) -join ' ' } else { '' }
            $null = AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
            $state.Process = $null
            return [pscustomobject]@{ ok = $false; pid = 0; error = (AutoUpgrade.WebHostAdapter\Redact-WebHostAdapterText -Text "web host did not print a token URL: $tail") }
        } finally {
            if ($null -eq $previousHome) { Remove-Item -Path Env:DSH_HOME -ErrorAction SilentlyContinue } else { $env:DSH_HOME = $previousHome }
            if ($null -eq $previousProfile) { Remove-Item -Path Env:DSH_PROFILE -ErrorAction SilentlyContinue } else { $env:DSH_PROFILE = $previousProfile }
        }
    }.GetNewClosure()

    $probeHost = {
        param($Context)
        if ([string]::IsNullOrWhiteSpace([string]$state.Url)) {
            $state.LastProbe = [pscustomobject]@{ entries = @(); result = [pscustomobject]@{ ok = $false; error = 'web host has no token URL' } }
            return [pscustomobject]@{ ok = $false; error = 'web host has no token URL'; failedBundles = @() }
        }
        $probe = AutoUpgrade.HostProbe\Invoke-AutoUpgradeHostRpcProbe -Url $state.Url -TimeoutSeconds ([Math]::Min($TimeoutSeconds, 30))
        $probeResult = $null
        $probeEntries = @()
        if (-not [bool]$probe.ok) {
            $probeResult = [pscustomobject]@{ ok = $false; error = [string]$probe.error; failedBundles = @() }
        } else {
            $entries = @($probe.entries)
            $probeEntries = $entries
            $active = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($entry in $entries) {
                # enabled is a JSON boolean, not a truthy string. An enabled-but-failed entry
                # was loaded but is not serving, and a disabled-but-active leftover is not part
                # of the committed set; neither satisfies activation.
                $isEnabled = $entry.enabled -is [bool] -and [bool]$entry.enabled
                if ($isEnabled -and [string]$entry.fiberPhase -ceq 'active') {
                    $null = $active.Add([string]$entry.moduleName)
                }
            }
            $expected = @(AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $Context -Name 'enabledBundles')
            $missing = [System.Collections.Generic.List[string]]::new()
            foreach ($bundle in $expected) {
                if (-not $active.Contains([string]$bundle)) { $missing.Add([string]$bundle) }
            }
            $probeResult = [pscustomobject]@{
                ok             = ($missing.Count -eq 0)
                entryCount     = [int]$probe.entryCount
                activeCount    = [int]$probe.activeCount
                failedBundles  = @($missing.ToArray())
                error          = if ($missing.Count -eq 0) { '' } else { "enabled bundles are not active: $($missing -join ', ')" }
            }
        }
        # The probe leaves the host it just verified alive: a terminal commit must
        # leave the rollout-owned normal host serving production. The next StartHost
        # or StopHost owns disposal.
        $state.LastProbe = [pscustomobject]@{ entries = @($probeEntries); result = $probeResult }
        return $probeResult
    }.GetNewClosure()

    $finalHostEvidence = {
        param($Context)
        if ($null -eq $state.Process -or $null -eq $state.Url) { return $null }
        $exited = $true
        try { $exited = [bool]$state.Process.HasExited } catch { $exited = $true }
        if ($exited) { return $null }
        $probe = $state.LastProbe
        $result = if ($null -ne $probe) { $probe.result } else { $null }
        $entries = if ($null -ne $probe) { @($probe.entries) } else { @() }
        return [pscustomobject]@{
            processId    = [int]$state.Process.Id
            port         = ([uri]$state.Url).Port
            rpc          = [pscustomobject]@{
                ok         = [bool](AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $result -Name 'ok')
                entryCount = [int](AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $result -Name 'entryCount')
                activeCount = [int](AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $result -Name 'activeCount')
                entries    = @($entries)
            }
        }
    }.GetNewClosure()

    $rollbackCore = {
        param($Context)
        $problems = [System.Collections.Generic.List[string]]::new()
        $stopResult = $null
        try {
            $stopResult = AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
        } catch {
            $problems.Add("stop failed: $($_.Exception.Message)")
        }
        $stopOk = AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $stopResult -Name 'ok'
        if ($null -ne $stopResult -and ($null -eq $stopOk -or -not [bool]$stopOk)) {
            $stopError = [string](AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $stopResult -Name 'error')
            $problems.Add($(if ($stopError) { $stopError } else { 'stop did not report success' }))
        }
        if ($problems.Count -eq 0) {
            $state.Process = $null
            $state.Url = $null
        }
        if ($state.HasPrevious) {
            try {
                $restoreResult = AutoUpgrade.ProfileActivation\Restore-AutoUpgradeProfileActivationPatch -ProfilePath $targetProfile -PreviousText $state.PreviousText
                if ($restoreResult -is [bool]) {
                    if (-not $restoreResult) { $problems.Add('profile activation restore did not report success') }
                } else {
                    $restoreOk = AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $restoreResult -Name 'ok'
                    if ($null -ne $restoreResult -and ($null -eq $restoreOk -or -not [bool]$restoreOk)) {
                        $restoreError = [string](AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOptional -Object $restoreResult -Name 'error')
                        $problems.Add($(if ($restoreError) { $restoreError } else { 'profile activation restore did not report success' }))
                    }
                }
            } catch {
                $problems.Add("profile activation restore failed: $($_.Exception.Message)")
            }
        }
        if ($problems.Count -gt 0) {
            return [pscustomobject]@{ ok = $false; error = ($problems -join '; ') }
        }
        return [pscustomobject]@{ ok = $true }
    }.GetNewClosure()

    $detectConcurrentHost = {
        param($Context)
        $processes = @(AutoUpgrade.WebHostAdapter\Get-WebHostAdapterProcesses -Profile $Profile)
        $ownedEntries = @(AutoUpgrade.WebHostAdapter\Read-WebHostAdapterOwnedHosts)
        $ownPid = if ($null -ne $state.Process) { [int]$state.Process.Id } else { 0 }
        $ownTree = @(AutoUpgrade.WebHostAdapter\Get-WebHostAdapterOwnedProcessTree -RootProcessId $ownPid)
        $foreignProcesses = @($processes | Where-Object {
            -not (AutoUpgrade.WebHostAdapter\Test-WebHostAdapterOwnedHostProcess -Process $_ -Entries $ownedEntries) -and
            $ownTree -notcontains [int]$_.ProcessId
        })
        $ownProcess = @($processes | Where-Object { $ownTree -contains [int]$_.ProcessId }) | Select-Object -First 1
        $detected = $processes.Count -gt 0
        # Report the rollout's own process when it is alive: the decision helper compares
        # the reported command line/start time against the expected own identity, and a
        # neighbouring rollout-owned host must not make our own host look foreign.
        $reported = if ($null -ne $ownProcess) { $ownProcess } elseif ($detected) { $processes[0] } else { $null }
        return [pscustomobject]@{
            detected            = $detected
            foreign             = $foreignProcesses.Count -gt 0
            ownedByRollout      = ($detected -and $foreignProcesses.Count -eq 0)
            commandLine         = if ($null -ne $reported) { [string]$reported.CommandLine } else { '' }
            startTime           = if ($null -ne $reported) { [string]$reported.CreationDate } else { '' }
            expectedCommandLine = if ($null -ne $ownProcess) { [string]$ownProcess.CommandLine } else { '' }
            expectedStartTime   = if ($null -ne $ownProcess) { [string]$ownProcess.CreationDate } else { '' }
        }
    }.GetNewClosure()

    return [pscustomobject]@{
        StopHost            = $stopHost
        CommitEnabledSet    = $commitEnabledSet
        StartHost           = $startHost
        ProbeHost           = $probeHost
        RollbackCore        = $rollbackCore
        DetectConcurrentHost = $detectConcurrentHost
        FinalHostEvidence   = $finalHostEvidence
        TargetProfilePath   = $targetProfile
        LiveDirectory       = $liveDir
    }
}

Export-ModuleMember -Function New-AutoUpgradeWebHostAdapter, Register-WebHostAdapterStartedHost, Resolve-AutoUpgradeWebHostCommand, Get-WebHostAdapterOptional, Stop-WebHostAdapterProcess, Stop-WebHostAdapterStaleOwnedHosts, Get-WebHostAdapterProcesses, Copy-WebHostAdapterProfile, Redact-WebHostAdapterText, Get-WebHostAdapterRegistryPath, Get-WebHostAdapterProcessStamp, Read-WebHostAdapterOwnedHosts, Write-WebHostAdapterOwnedHosts, Add-WebHostAdapterOwnedHost, Remove-WebHostAdapterOwnedHost, Test-WebHostAdapterOwnedHostProcess, Get-WebHostAdapterOwnedProcessTree
