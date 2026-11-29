<#
.SYNOPSIS
    Start a DSH web host detached from the calling console, with no window.
.DESCRIPTION
    `dsh web` is a console application. Starting it through `cmd.exe /c` from a
    console-attached shell gives it a console window: closing that window sends
    CTRL_CLOSE_EVENT and the host dies with it. Upgrading a live profile requires stopping
    the host and starting it again, so the restart must be windowless, must not share the
    caller's console, and must not die because someone closed a stray window.

    This launcher creates the process with CREATE_NO_WINDOW (one hidden console for the whole
    no handles at all: a generated .cmd wrapper runs `pwsh -Command "& '<shim>' ... *> log"`,
    so output capture is PowerShell redirection rather than handle inheritance (inheriting
    the caller's redirected pipes would make the caller block on an EOF that never arrives).
    It picks a free port up front, parses the announced `dsh web: <url>` line, and waits
    until the port accepts a TCP connection.

    Output is JSON: ok, pid, port, url (token redacted), log, waitedMs.
.PARAMETER DshHome
    DSH home that owns the profile (required).
.PARAMETER Profile
    Profile name to start (required).
.PARAMETER Port
    Port to bind; 0 selects a free port up front (default 0).
.PARAMETER DshCommand
    dsh executable or shim. Defaults to resolving `dsh` from PATH to its .cmd/.exe sibling,
    because neither Start-Process nor CreateProcess can launch dsh.ps1 directly.
.PARAMETER TimeoutSeconds
    How long to wait for the host to answer on its port (default 90).
.PARAMETER NoWait
    Return as soon as the process is created; skip the readiness wait.
.PARAMETER OutputPath
    Optional path for the JSON result (also printed).
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$DshHome,
    [Parameter(Mandatory = $true)][string]$Profile,
    [int]$Port = 0,
    [string]$DshCommand,
    [ValidateRange(5, 900)][int]$TimeoutSeconds = 90,
    [switch]$NoWait,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$moduleRoot = Join-Path $PSScriptRoot 'lib'
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.Core.psm1') -Force

function Resolve-HostDshCommand {
    param([string]$Command)
    $candidate = ([string]$Command).Trim()
    if ([string]::IsNullOrWhiteSpace($candidate)) { $candidate = 'dsh' }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Resolve-AutoUpgradeExecutableShim -Path (Resolve-Path -LiteralPath $candidate).Path)
    }
    $cmd = Get-Command $candidate -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd -or [string]::IsNullOrWhiteSpace([string]$cmd.Source)) {
        throw "dsh command not found: $Command; pass -DshCommand with the .cmd/.exe shim"
    }
    return (Resolve-AutoUpgradeExecutableShim -Path ([string]$cmd.Source))
}

function Get-FreeLoopbackPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port }
    finally { $listener.Stop() }
}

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
            // No handle is inherited: the wrapper opens the log itself through PowerShell
            // redirection. bInheritHandles=true would hand the caller's redirected pipes to
            // the child, and the caller would then block on an EOF that never arrives.
            var si = new STARTUPINFO();
            si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
            // CREATE_NO_WINDOW gives the whole tree (cmd -> pwsh -> dsh) one hidden console.
            // A console-less tree makes the child pwsh allocate a *new visible* console - that is
            // the cmd.exe window operators saw on real restarts.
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

$homePath = [System.IO.Path]::GetFullPath($DshHome)
if (-not (Test-Path -LiteralPath $homePath -PathType Container)) {
    throw "DSH home does not exist: $homePath"
}
$logDir = Join-Path $homePath 'auto-upgrade\logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
$logPath = Join-Path $logDir "host-$stamp.log"
$wrapperPath = Join-Path $logDir "host-start-$stamp.cmd"
$resolved = Resolve-HostDshCommand -Command $DshCommand
$portValue = if ($Port -gt 0) { $Port } else { Get-FreeLoopbackPort }

$argv = @('--profile', $Profile, '--port', [string]$portValue, '--no-open')
$shell = if ([string]::IsNullOrWhiteSpace($env:ComSpec)) { 'cmd.exe' } else { $env:ComSpec }
# One quoted token on the launched command line: cmd only has to run the wrapper. The
# wrapper itself hands the real command to pwsh, which opens the log with *> redirection.
$innerCommand = "& '{0}' {1} *> '{2}'" -f $resolved, ($argv -join ' '), $logPath
$wrapperLines = @('@echo off', ('pwsh -NoProfile -Command "{0}"' -f ($innerCommand -replace '"', '""')))
Set-Content -LiteralPath $wrapperPath -Value $wrapperLines -Encoding ascii
$commandLine = '"{0}" /c "{1}"' -f $shell, $wrapperPath

$previousHome = $env:DSH_HOME
try {
    $env:DSH_HOME = $homePath
    $pidValue = [AutoUpgrade.DetachedHost]::Start($commandLine, $homePath, $true)
    if ($pidValue -eq -1) {
        $pidValue = [AutoUpgrade.DetachedHost]::Start($commandLine, $homePath, $false)
    }
} finally {
    if ($null -eq $previousHome) { Remove-Item -Path 'Env:DSH_HOME' -ErrorAction SilentlyContinue }
    else { Set-Item -Path 'Env:DSH_HOME' -Value $previousHome }
}

$url = $null
$started = [DateTime]::UtcNow
$deadline = $started.AddSeconds($TimeoutSeconds)
$alive = $false
if (-not $NoWait) {
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $logPath -PathType Leaf) {
            $match = Select-String -LiteralPath $logPath -Pattern 'dsh web:\s+(http://[^\s"'']+)' -AllMatches | Select-Object -First 1
            if ($null -ne $match) {
                $url = [string]$match.Matches[0].Groups[1].Value
                break
            }
        }
        Start-Sleep -Milliseconds 200
    }
    # The host may bind a different port than requested (it announces the real one), so
    # readiness is probed on the announced port, not on the number we passed in.
    $probePort = $portValue
    if ($null -ne $url) {
        try { $probePort = ([uri]$url).Port } catch { $probePort = $portValue }
    }
    $portValue = $probePort
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $client = [System.Net.Sockets.TcpClient]::new()
            $connect = $client.ConnectAsync('127.0.0.1', $probePort)
            if ($connect.Wait(500)) { $alive = $client.Connected }
            $client.Dispose()
        } catch { $alive = $false }
        if ($alive) { break }
        Start-Sleep -Milliseconds 200
    }
}

$redacted = if ($null -ne $url) { ($url -replace 'token=[^&]+', 'token=<redacted>') } else { $null }
$result = [ordered]@{
    ok       = [bool]($NoWait -or ($alive -and $null -ne $url))
    pid      = $pidValue
    port     = $portValue
    url      = $redacted
    log      = $logPath
    wrapper  = $wrapperPath
    waitedMs = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
}
$json = ConvertTo-Json -Compress -Depth 4 -InputObject $result
if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    Set-Content -LiteralPath $OutputPath -Value $json -Encoding utf8
}
Write-Output $json
if (-not $NoWait -and -not $result.ok) { exit 2 }
exit 0
