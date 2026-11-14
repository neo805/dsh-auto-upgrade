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

function Stop-WebHostAdapterProcess {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            $null = Start-Process -FilePath 'taskkill.exe' -ArgumentList @('/PID', [string]$Process.Id, '/T', '/F') -NoNewWindow -Wait -PassThru
            $null = $Process.WaitForExit(10000)
        }
    } catch { }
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
        Stdout        = Join-Path $liveDir 'stdout.log'
        Stderr        = Join-Path $liveDir 'stderr.log'
    }
    $bundlesList = @($Bundles)

    $stopHost = {
        param($Context)
        AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
        $state.Process = $null
        $state.Url = $null
        return [pscustomobject]@{ ok = $true; pid = 0 }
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
        AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
        $state.Process = $null
        $state.Url = $null
        Remove-Item -LiteralPath $state.Stdout, $state.Stderr -Force -ErrorAction SilentlyContinue
        $previousHome = $env:DSH_HOME
        $previousProfile = $env:DSH_PROFILE
        try {
            $env:DSH_HOME = $dshHomeFull
            $env:DSH_PROFILE = $Profile
            $arguments = @('--profile', $Profile, '--port', '0', '--no-open')
            $process = Start-Process -FilePath $DshCommand -ArgumentList $arguments -PassThru -NoNewWindow `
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
                            return [pscustomobject]@{ ok = $true; pid = [int]$process.Id; url = $state.Url }
                        }
                    }
                }
                if ($process.HasExited) { break }
                Start-Sleep -Milliseconds 200
            }
            $tail = if (Test-Path -LiteralPath $state.Stderr) { (Get-Content -LiteralPath $state.Stderr -Tail 8) -join ' ' } else { '' }
            AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
            $state.Process = $null
            return [pscustomobject]@{ ok = $false; pid = 0; error = "web host did not print a token URL: $tail" }
        } finally {
            if ($null -eq $previousHome) { Remove-Item -Path Env:DSH_HOME -ErrorAction SilentlyContinue } else { $env:DSH_HOME = $previousHome }
            if ($null -eq $previousProfile) { Remove-Item -Path Env:DSH_PROFILE -ErrorAction SilentlyContinue } else { $env:DSH_PROFILE = $previousProfile }
        }
    }.GetNewClosure()

    $probeHost = {
        param($Context)
        if ([string]::IsNullOrWhiteSpace([string]$state.Url)) {
            return [pscustomobject]@{ ok = $false; error = 'web host has no token URL'; failedBundles = @() }
        }
        $probe = AutoUpgrade.HostProbe\Invoke-AutoUpgradeHostRpcProbe -Url $state.Url -TimeoutSeconds ([Math]::Min($TimeoutSeconds, 30))
        $probeResult = $null
        if (-not [bool]$probe.ok) {
            $probeResult = [pscustomobject]@{ ok = $false; error = [string]$probe.error; failedBundles = @() }
        } else {
            $entries = @($probe.entries)
            $active = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($entry in $entries) {
                if ([bool]$entry.enabled -or [string]$entry.fiberPhase -eq 'active') {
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
        # Every probe owns a short-lived normal host. Stopping it here prevents a
        # detached supervisor from orphaning a host after the job is terminal.
        AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
        $state.Process = $null
        $state.Url = $null
        return $probeResult
    }.GetNewClosure()

    $rollbackCore = {
        param($Context)
        AutoUpgrade.WebHostAdapter\Stop-WebHostAdapterProcess -Process $state.Process
        $state.Process = $null
        if ($state.HasPrevious) {
            $null = AutoUpgrade.ProfileActivation\Restore-AutoUpgradeProfileActivationPatch -ProfilePath $targetProfile -PreviousText $state.PreviousText
        }
        return [pscustomobject]@{ ok = $true }
    }.GetNewClosure()

    $detectConcurrentHost = {
        param($Context)
        $processes = @(AutoUpgrade.WebHostAdapter\Get-WebHostAdapterProcesses -Profile $Profile)
        $detected = $processes.Count -gt 0
        return [pscustomobject]@{
            detected            = $detected
            foreign             = $detected
            ownedByRollout      = $false
            commandLine         = if ($detected) { [string]$processes[0].CommandLine } else { '' }
            startTime           = if ($detected) { [string]$processes[0].CreationDate } else { '' }
            expectedCommandLine = ''
            expectedStartTime   = ''
        }
    }.GetNewClosure()

    return [pscustomobject]@{
        StopHost            = $stopHost
        CommitEnabledSet    = $commitEnabledSet
        StartHost           = $startHost
        ProbeHost           = $probeHost
        RollbackCore        = $rollbackCore
        DetectConcurrentHost = $detectConcurrentHost
        TargetProfilePath   = $targetProfile
        LiveDirectory       = $liveDir
    }
}

Export-ModuleMember -Function New-AutoUpgradeWebHostAdapter, Get-WebHostAdapterOptional, Stop-WebHostAdapterProcess, Get-WebHostAdapterProcesses, Copy-WebHostAdapterProfile
