# Agent-facing pieces of the self-promotion chain: a hidden start, a port-owner
# decision, and the preflight an agent must pass before anything is stopped.
#
# The decisions mirror the human-facing `RestartDSH.bat` + VBS launcher that has
# worked for months: pin the command, redirect the host's output to a log, wait
# for the announced URL, and never touch a process on the port that is not really
# a DSH Web host. A menu cannot be used by an agent, so the same rules live here
# as functions plus exit codes.

if (-not ('AutoUpgrade.DetachedHost' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace AutoUpgrade
{
    public static class DetachedHost
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct STARTUPINFO
        {
            public int cb;
            public string lpReserved;
            public string lpDesktop;
            public string lpTitle;
            public int dwX;
            public int dwY;
            public int dwXSize;
            public int dwYSize;
            public int dwXCountChars;
            public int dwYCountChars;
            public int dwFillAttribute;
            public int dwFlags;
            public short wShowWindow;
            public short cbReserved2;
            public IntPtr lpReserved2;
            public IntPtr hStdInput;
            public IntPtr hStdOutput;
            public IntPtr hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct PROCESS_INFORMATION
        {
            public IntPtr hProcess;
            public IntPtr hThread;
            public int dwProcessId;
            public int dwThreadId;
        }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern bool CreateProcessW(
            string lpApplicationName, string lpCommandLine, IntPtr lpProcessAttributes,
            IntPtr lpThreadAttributes, bool bInheritHandles, uint dwCreationFlags,
            IntPtr lpEnvironment, string lpCurrentDirectory, ref STARTUPINFO lpStartupInfo,
            out PROCESS_INFORMATION lpProcessInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr handle);

        public const uint CREATE_NO_WINDOW = 0x08000000;
        public const uint CREATE_BREAKAWAY_FROM_JOB = 0x01000000;
        public const uint CREATE_NEW_PROCESS_GROUP = 0x00000200;
        public const int ERROR_ACCESS_DENIED = 5;

        public static int Start(string commandLine, string workingDirectory, bool breakaway)
        {
            // One hidden console for the whole tree (cmd -> pwsh -> dsh). A detached tree has no
            // console at all, and the child pwsh then allocates a *visible* one - that is the
            // window operators saw after a restart. No handle is inherited either: the wrapper
            // opens its own log, and inheriting the caller's pipes would deadlock the caller.
            var si = new STARTUPINFO();
            si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
            uint flags = CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP;
            if (breakaway) { flags |= CREATE_BREAKAWAY_FROM_JOB; }
            PROCESS_INFORMATION pi;
            var ok = CreateProcessW(null, commandLine, IntPtr.Zero, IntPtr.Zero, false, flags,
                IntPtr.Zero, workingDirectory, ref si, out pi);
            if (!ok)
            {
                var error = Marshal.GetLastWin32Error();
                if (breakaway && error == ERROR_ACCESS_DENIED) { return -1; }
                throw new Win32Exception(error, "CreateProcessW failed with error " + error);
            }
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            return pi.dwProcessId;
        }
    }
}
'@
}

function Start-AutoUpgradeDetachedProcess {
    <#
    .SYNOPSIS  Start a command line outside this session, with no visible window.
    .DESCRIPTION  CREATE_NO_WINDOW only. Detaching the console would make the child interpreter
                  create its own visible console, which is the popup this path exists to avoid.
                  Returns the new pid; -1 means a breakaway attempt was denied by a job object and
                  the caller should retry without it.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$CommandLine,
        [string]$WorkingDirectory,
        [switch]$Breakaway
    )
    $working = if ([string]::IsNullOrWhiteSpace($WorkingDirectory)) { (Get-Location).Path } else { [System.IO.Path]::GetFullPath($WorkingDirectory) }
    return [AutoUpgrade.DetachedHost]::Start($CommandLine, $working, [bool]$Breakaway)
}

function Get-AutoUpgradePortOwner {
    <#
    .SYNOPSIS  Decide what is listening on a port: no host, our DSH web host, or a foreign process.
    .DESCRIPTION  A restart may only stop a process this chain owns. The classification is the
                  same three-way decision the human restart script makes: a listener is a DSH web
                  host only when its command line runs bin.js, is not the desktop host, and either
                  carries no --profile (the default web profile) or carries ours.
    #>
    param(
        [Parameter(Mandatory = $true)][int]$Port,
        [string]$Profile = 'web',
        [object[]]$Connections,
        [object[]]$Processes
    )
    $result = [ordered]@{ state = 'none'; pid = 0; commandLine = $null; profile = $null }
    try {
        if ($null -eq $Connections) {
            $Connections = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop)
        }
    } catch {
        $Connections = @()
    }
    $listeners = @($Connections | Where-Object { $null -ne $_ })
    if ($listeners.Count -eq 0) { return [pscustomobject]$result }

    $ownerPid = [int]$listeners[0].OwningProcess
    $result.pid = $ownerPid
    $process = $null
    if ($null -ne $Processes) {
        $process = @($Processes | Where-Object { [int]$_.ProcessId -eq $ownerPid }) | Select-Object -First 1
    } else {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId=$ownerPid" -ErrorAction SilentlyContinue
    }
    if ($null -eq $process) { $result.state = 'foreign'; return [pscustomobject]$result }

    $commandLine = [string]$process.CommandLine
    $result.commandLine = $commandLine
    $isWebHost = ($commandLine -match '(?i)dsh') -and ($commandLine -match '(?i)bin\.js') -and
                 ($commandLine -notmatch '(?i)dsh-desktop-host')
    if (-not $isWebHost) { $result.state = 'foreign'; return [pscustomobject]$result }

    $ownerProfile = 'web'
    if ($commandLine -match '(?i)--profile[=\s]+"?([^\s"]+)"?') { $ownerProfile = $Matches[1] }
    $result.profile = $ownerProfile
    if (-not [string]::Equals($ownerProfile, $Profile, [System.StringComparison]::OrdinalIgnoreCase)) {
        $result.state = 'foreign'
        return [pscustomobject]$result
    }
    $result.state = 'running'
    return [pscustomobject]$result
}

function Get-AutoUpgradeSelfPromoteRecord {
    <#
    .SYNOPSIS  Read one transaction record, or $null when it does not exist.
    .DESCRIPTION  Kept separate from the promotion decision so a missing record is a refusal
                  (reported by the caller) instead of an exception in the middle of a restart.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TxnId
    )
    $path = Join-Path ([System.IO.Path]::GetFullPath($DshHome)) ("auto-upgrade\tx\$TxnId.json")
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable)
}

function Test-AutoUpgradeSelfPromotion {
    <#
    .SYNOPSIS  Everything that must hold before a promotion may stop the host.
    .DESCRIPTION  Returns a list of machine-readable problems (empty means go). Each check has a
                  stable code so a caller can decide whether to retry, wait for the operator, or
                  stop entirely. Stopping a host is destructive, so an unclear port owner is a
                  refusal - never a guess.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowNull()][object]$Record,
        [Parameter(Mandatory = $true)][AllowNull()][object]$PortOwner,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$RestartScript
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Record) {
        $problems.Add('transaction-missing: the transaction record does not exist')
        return @($problems)
    }
    $recordProfile = [string](Get-SelfPromoteField -Object $Record -Name 'profile')
    if (-not [string]::IsNullOrWhiteSpace($recordProfile) -and
        -not [string]::Equals($recordProfile, $Profile, [System.StringComparison]::OrdinalIgnoreCase)) {
        $problems.Add("profile-mismatch: the record belongs to profile '$recordProfile', not '$Profile'")
    }
    $phase = [string](Get-SelfPromoteField -Object $Record -Name 'phase')
    if ($phase -cne 'verified') {
        $problems.Add("transaction-not-promotable: phase '$phase' cannot be promoted; run Verify until it is 'verified'")
    }
    $state = [string](Get-SelfPromoteField -Object $PortOwner -Name 'state')
    if ($state -eq 'foreign') {
        $ownerPid = [int](Get-SelfPromoteField -Object $PortOwner -Name 'pid')
        $problems.Add("foreign-port-owner: the listener (pid $ownerPid) is not this profile's DSH web host; refusing to stop it")
    }
    if (-not (Test-Path -LiteralPath $RestartScript -PathType Leaf)) {
        $problems.Add("restart-script-missing: $RestartScript")
    }
    return @($problems)
}

function Get-SelfPromoteField {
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

Export-ModuleMember -Function Start-AutoUpgradeDetachedProcess, Get-AutoUpgradePortOwner, Get-AutoUpgradeSelfPromoteRecord, Test-AutoUpgradeSelfPromotion