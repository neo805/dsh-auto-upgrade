#requires -Version 7.0
<#
.SYNOPSIS
    Candidate gates: the bundle-layer dump gate and the isolated boot gate.

.DESCRIPTION
    Gate 1 runs `--dump-default-config`, which composes the bundle layers only and
    never parses the user patch layer — a broken profile cannot block it, so it stays
    usable as the escape hatch it is meant to be.

    Gate 2 boots an isolated profile on an OS-chosen port, waits for the printed
    `dsh web: http://127.0.0.1:<port>` line, probes HTTP, then kills the whole process
    tree. A 401 counts as alive: the Web surface authenticates by cookie, so a bare
    probe is expected to be rejected while the server is perfectly healthy.

    Both gates accept an explicit command so tests can substitute a stub.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

$script:DefaultTimeoutMs = 30000
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false, $false)

function New-GateReport {
    param([string]$Gate)
    return [pscustomobject]@{
        gate       = $Gate
        ok         = $false
        exitCode   = $null
        timedOut   = $false
        warnings   = 0
        note       = $null
        url        = $null
        status     = $null
        marker     = $false
        durationMs = 0
        error      = $null
        stdoutTail = $null
        stderrTail = $null
        hostExecutable = $null
    }
}

function Test-YamlTopLevelSequence {
    <#
    .SYNOPSIS  Validate the dump's top-level YAML shape without inventing a second YAML parser.
    .DESCRIPTION  The host serializer owns YAML semantics; this gate catches the failure mode
                  that matters: empty output, a scalar/mapping, or garbage that is not a
                  non-empty top-level sequence. Nested continuation lines are accepted.
    #>
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return [pscustomobject]@{ ok = $false; reason = 'dump gate produced no YAML'; itemCount = 0 }
    }
    $lines = @($Text -split "`n")
    $items = 0
    $seenContent = $false
    foreach ($rawLine in $lines) {
        $line = $rawLine.TrimEnd("`r")
        if ($line.Trim().Length -eq 0) { continue }
        if ($line.TrimStart().StartsWith('#')) { continue }
        if ($line -match '^\s*\t') {
            return [pscustomobject]@{ ok = $false; reason = 'dump output contains a tab indentation'; itemCount = $items }
        }
        if ($line -eq '---') {
            if ($seenContent) { return [pscustomobject]@{ ok = $false; reason = 'dump output has a second document'; itemCount = $items } }
            continue
        }
        if ($line -match '^-\s' -or $line -eq '-') {
            $seenContent = $true
            $items++
            continue
        }
        if ($line -match '^\s+\S') {
            if (-not $seenContent) { return [pscustomobject]@{ ok = $false; reason = 'dump output starts with an indented mapping'; itemCount = $items } }
            continue
        }
        return [pscustomobject]@{ ok = $false; reason = "dump output is not a top-level YAML sequence (line: $($line.Substring(0, [Math]::Min(40, $line.Length))))"; itemCount = $items }
    }
    if ($items -eq 0) {
        return [pscustomobject]@{ ok = $false; reason = 'dump output contains no YAML sequence items'; itemCount = 0 }
    }
    return [pscustomobject]@{ ok = $true; reason = $null; itemCount = $items }
}

function ConvertTo-GateEvidence {
    <#
    .SYNOPSIS  Persistable, privacy-safe projection of a gate report (no raw stdout/stderr).
    #>
    param([AllowNull()]$Gate)
    if ($null -eq $Gate) { return $null }
    return [ordered]@{
        gate       = $Gate.gate
        ok         = [bool]$Gate.ok
        exitCode   = $Gate.exitCode
        timedOut   = [bool]$Gate.timedOut
        warnings   = [int]$Gate.warnings
        note       = if ($Gate.note) { $Gate.note } elseif ($Gate.error) { $Gate.error } else { $null }
        url        = $Gate.url
        status     = $Gate.status
        marker     = [bool]$Gate.marker
        durationMs = [int]$Gate.durationMs
        error      = $Gate.error
        hostExecutable = $Gate.hostExecutable
    }
}

function Resolve-DshCommand {
    param([string]$DshCommand)
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) {
        if (-not (Test-Path -LiteralPath $DshCommand -PathType Leaf)) { throw "dsh command not found: $DshCommand" }
        $source = (Resolve-Path -LiteralPath $DshCommand).Path
    } else {
        $cmd = Get-Command dsh -ErrorAction SilentlyContinue
        if ($null -eq $cmd -or -not $cmd.Source) { throw 'dsh command not found; pass -DshCommand explicitly' }
        $source = $cmd.Source
    }
    # Start-Process cannot launch a .ps1 shim ("not a valid Win32 application"); the npm
    # install ships dsh.cmd / dsh.exe next to it, so prefer those for explicit and
    # resolved commands alike.
    if ($source -match '\.ps1$') {
        foreach ($ext in @('.cmd', '.exe', '.bat')) {
            $candidate = [System.IO.Path]::ChangeExtension($source, $ext)
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        }
        throw "dsh resolved to a PowerShell script with no executable shim: $source"
    }
    return $source
}

if (-not ('AutoUpgrade.JobObject' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace AutoUpgrade
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    public sealed class JobObject : IDisposable
    {
        private const int JobObjectExtendedLimitInformation = 9;
        private const uint JobObjectLimitKillOnJobClose = 0x00002000;
        private IntPtr handle;

        public JobObject()
        {
            handle = CreateJobObject(IntPtr.Zero, null);
            if (handle == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());

            var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            info.BasicLimitInformation.LimitFlags = JobObjectLimitKillOnJobClose;
            int length = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
            IntPtr buffer = Marshal.AllocHGlobal(length);
            try
            {
                Marshal.StructureToPtr(info, buffer, false);
                if (!SetInformationJobObject(handle, JobObjectExtendedLimitInformation, buffer, (uint)length))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }

        public void Assign(IntPtr processHandle)
        {
            if (handle == IntPtr.Zero) throw new ObjectDisposedException(nameof(JobObject));
            if (!AssignProcessToJobObject(handle, processHandle))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }

        public void Dispose()
        {
            if (handle != IntPtr.Zero)
            {
                CloseHandle(handle);
                handle = IntPtr.Zero;
            }
        }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr info, uint length);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);
    }
}
'@
}

function New-AutoUpgradeJobObject {
    if (-not $IsWindows) { throw 'process job objects are supported on Windows only' }
    return [AutoUpgrade.JobObject]::new()
}

function Start-ManagedProcess {
    <#
    .SYNOPSIS  Start a process with per-process environment, captured files and a job object.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [string]$WorkingDirectory
    )

    $stdout = [System.IO.Path]::GetTempFileName()
    $stderr = [System.IO.Path]::GetTempFileName()
    $proc = $null
    $job = $null
    $stdoutStream = $null
    $stderrStream = $null
    $stdoutTask = $null
    $stderrTask = $null
    $startedProcess = $false
    try {
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = $FilePath
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        foreach ($argument in $Arguments) { $startInfo.ArgumentList.Add([string]$argument) }
        foreach ($key in $Environment.Keys) {
            $startInfo.Environment[[string]$key] = [string]$Environment[$key]
        }
        if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
            $startInfo.WorkingDirectory = $WorkingDirectory
        }

        $proc = [System.Diagnostics.Process]::new()
        $proc.StartInfo = $startInfo
        if (-not $proc.Start()) { throw 'process failed to start' }
        $startedProcess = $true

        $job = New-AutoUpgradeJobObject
        try {
            if (-not $proc.HasExited) { $job.Assign($proc.Handle) }
        } catch {
            throw "process job assignment failed: $($_.Exception.Message)"
        }

        # An unbuffered async file makes each child write visible to the incremental boot
        # reader without waiting for the CopyToAsync task to finish.
        $stdoutStream = [System.IO.FileStream]::new($stdout, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite, 1, [System.IO.FileOptions]::Asynchronous)
        $stderrStream = [System.IO.FileStream]::new($stderr, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite, 1, [System.IO.FileOptions]::Asynchronous)
        $stdoutTask = $proc.StandardOutput.BaseStream.CopyToAsync($stdoutStream)
        $stderrTask = $proc.StandardError.BaseStream.CopyToAsync($stderrStream)

        return [pscustomobject]@{
            Process      = $proc
            Job          = $job
            StdoutPath   = $stdout
            StderrPath   = $stderr
            StdoutStream = $stdoutStream
            StderrStream = $stderrStream
            StdoutTask   = $stdoutTask
            StderrTask   = $stderrTask
        }
    } catch {
        if ($startedProcess -and $null -ne $proc) {
            try { if (-not $proc.HasExited) { $proc.Kill($true) } } catch { }
        }
        if ($null -ne $job) { $job.Dispose() }
        foreach ($stream in @($stdoutStream, $stderrStream)) {
            if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
        }
        foreach ($path in @($stdout, $stderr)) {
            if (-not [string]::IsNullOrWhiteSpace($path)) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        }
        throw
    }
}

function Close-ManagedProcess {
    param([Parameter(Mandatory = $true)]$Managed)
    if ($null -ne $Managed.Process -and -not $Managed.Process.HasExited) {
        try { $Managed.Process.Kill($true) } catch { }
        try { $null = $Managed.Process.WaitForExit(5000) } catch { }
    }
    if ($null -ne $Managed.Job) { try { $Managed.Job.Dispose() } catch { } }
    foreach ($task in @($Managed.StdoutTask, $Managed.StderrTask)) {
        if ($null -ne $task) { try { $null = $task.Wait(5000) } catch { } }
    }
    foreach ($stream in @($Managed.StdoutStream, $Managed.StderrStream)) {
        if ($null -ne $stream) { try { $stream.Flush() } catch { }; try { $stream.Dispose() } catch { } }
    }
}

function Read-TextFileTail {
    param([string]$Path, [int]$MaxBytes = 262144)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $length = [long]$stream.Length
        if ($length -le 0) { return '' }
        $count = [int][Math]::Min([long]$MaxBytes, $length)
        $null = $stream.Seek($length - $count, [System.IO.SeekOrigin]::Begin)
        $buffer = [byte[]]::new($count)
        $read = 0
        while ($read -lt $count) {
            $chunk = $stream.Read($buffer, $read, $count - $read)
            if ($chunk -le 0) { break }
            $read += $chunk
        }
        return $script:Utf8NoBom.GetString($buffer, 0, $read)
    } catch {
        return ''
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

function Read-NewTextFileChunk {
    param([string]$Path, [ref]$Offset, [int]$MaxBytes = 262144)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $length = [long]$stream.Length
        if ($Offset.Value -ge $length) { return '' }
        $count = [int][Math]::Min([long]$MaxBytes, $length - [long]$Offset.Value)
        $null = $stream.Seek([long]$Offset.Value, [System.IO.SeekOrigin]::Begin)
        $buffer = [byte[]]::new($count)
        $read = 0
        while ($read -lt $count) {
            $chunk = $stream.Read($buffer, $read, $count - $read)
            if ($chunk -le 0) { break }
            $read += $chunk
        }
        $Offset.Value = [long]$Offset.Value + $read
        return $script:Utf8NoBom.GetString($buffer, 0, $read)
    } catch {
        return ''
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

function Add-BoundedTail {
    param([string]$Existing, [string]$Chunk, [int]$MaxChars = 8192)
    $text = [string]$Existing + [string]$Chunk
    if ($text.Length -le $MaxChars) { return $text }
    return $text.Substring($text.Length - $MaxChars)
}

function Get-TailLines {
    param([string]$Text, [int]$Count = 5)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    return (($Text -split "`n" | Select-Object -Last $Count) -join "`n")
}

function Read-BootLogState {
    <#
    .SYNOPSIS  Incrementally drain both child streams into one bounded log state.
    .DESCRIPTION  One implementation is used by URL discovery, the settle window and the
                  final drain, so fatal detection and UTF-8 chunk carry cannot drift apart.
    #>
    param(
        [Parameter(Mandatory = $true)]$Managed,
        [Parameter(Mandatory = $true)][hashtable]$State
    )
    foreach ($streamName in @('Stdout', 'Stderr')) {
        $path = if ($streamName -eq 'Stdout') { $Managed.StdoutPath } else { $Managed.StderrPath }
        $offsetKey = "${streamName}Offset"
        $tailKey = "${streamName}Tail"
        $carryKey = "${streamName}Carry"
        $offset = [long]$State[$offsetKey]
        $chunk = Read-NewTextFileChunk -Path $path -Offset ([ref]$offset)
        $State[$offsetKey] = $offset
        if ([string]::IsNullOrEmpty($chunk)) { continue }
        $State[$tailKey] = Add-BoundedTail -Existing ([string]$State[$tailKey]) -Chunk $chunk
        $scan = [string]$State[$carryKey] + $chunk
        if ($scan -match '(?im)(fatal load failure|did not activate|fatal error)') {
            $State['Fatal'] = $Matches[1]
        }
        $State[$carryKey] = if ($scan.Length -gt 1024) { $scan.Substring($scan.Length - 1024) } else { $scan }
    }
}

function Invoke-ProcessWithTimeout {
    <#
    .SYNOPSIS  Run a command with per-process environment and kill its job on timeout/exit.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 30000,
        [hashtable]$Environment = @{},
        [string]$WorkingDirectory,
        [ValidateRange(4096, 16777216)][int]$MaxCaptureBytes = 1048576
    )

    $started = Get-Date
    $managed = $null
    try {
        $managed = Start-ManagedProcess -FilePath $FilePath -Arguments $Arguments -Environment $Environment -WorkingDirectory $WorkingDirectory
        $timedOut = $false
        if (-not $managed.Process.WaitForExit($TimeoutMs)) {
            $timedOut = $true
            Close-ManagedProcess -Managed $managed
        } else {
            $managed.Process.WaitForExit()
            # Closing the job kills any child the launcher left behind before output closes.
            if ($null -ne $managed.Job) { $managed.Job.Dispose(); $managed.Job = $null }
        }
        foreach ($task in @($managed.StdoutTask, $managed.StderrTask)) {
            if ($null -ne $task) { try { $null = $task.Wait(5000) } catch { } }
        }
        $stdout = Read-TextFileTail -Path $managed.StdoutPath -MaxBytes $MaxCaptureBytes
        $stderr = Read-TextFileTail -Path $managed.StderrPath -MaxBytes $MaxCaptureBytes
        return [pscustomobject]@{
            exitCode   = if ($timedOut) { $null } else { $managed.Process.ExitCode }
            timedOut   = $timedOut
            stdout     = $stdout
            stderr     = $stderr
            durationMs = [int]((Get-Date) - $started).TotalMilliseconds
        }
    } finally {
        if ($null -ne $managed) {
            Close-ManagedProcess -Managed $managed
            Remove-Item -LiteralPath $managed.StdoutPath, $managed.StderrPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-DumpGate {
    <#
    .SYNOPSIS  Bundle-layer gate: exit code plus `patch: entry … not found` warnings.
    #>
    param(
        [string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [int]$TimeoutMs = $script:DefaultTimeoutMs
    )
    $report = New-GateReport -Gate 'dump-default'
    try {
        $exe = Resolve-DshCommand -DshCommand $DshCommand
        $report.hostExecutable = $exe
    } catch {
        $report.error = $_.Exception.Message
        $report.note = $report.error
        return $report
    }
    try {
        $run = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--profile', $Profile, '--dump-default-config') `
            -TimeoutMs $TimeoutMs -Environment @{ DSH_HOME = $DshHome } -MaxCaptureBytes 16777216
    } catch {
        $report.error = "dump gate could not start: $($_.Exception.Message)"
        $report.note = $report.error
        return $report
    }
    $report.durationMs = $run.durationMs
    $report.exitCode = $run.exitCode
    $report.timedOut = [bool]$run.timedOut
    $report.stderrTail = Get-TailLines -Text $run.stderr -Count 5
    if ($run.timedOut) { $report.error = "dump gate timed out after $TimeoutMs ms"; return $report }
    $combined = [string]$run.stdout + "`n" + [string]$run.stderr
    if ($combined.Trim().Length -gt 0) {
        # Warnings may land on either stream depending on the loader's logging path.
        $report.warnings = [regex]::Matches($combined, 'patch:\s*entry\s+\S+\s+not found').Count
    }
    if ($run.exitCode -ne 0) {
        $first = if ($run.stderr) { ($run.stderr -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1) } else { $null }
        $report.error = "dump gate exited with $($run.exitCode)"
        if ($first) { $report.note = $first.Trim() }
        return $report
    }
    $shape = Test-YamlTopLevelSequence -Text ([string]$run.stdout)
    if (-not $shape.ok) {
        $report.error = $shape.reason
        $report.note = $shape.reason
        return $report
    }
    $report.ok = $true
    return $report
}

function Invoke-BootGate {
    <#
    .SYNOPSIS  Boot an isolated profile on port 0, settle, probe it, inspect fatal logs, kill the tree.
    #>
    param(
        [string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [int]$TimeoutMs = 60000,
        [int]$ProbeTimeoutSeconds = 10,
        [ValidateRange(0, 120)][int]$SettleSeconds = 15
    )
    $report = New-GateReport -Gate 'start'
    $started = Get-Date
    $deadline = $started.AddMilliseconds($TimeoutMs)
    $managed = $null
    $log = @{
        StdoutOffset = [long]0; StderrOffset = [long]0
        StdoutTail   = ''; StderrTail = ''
        StdoutCarry  = ''; StderrCarry = ''
        Fatal        = $null
    }
    try {
        try {
            $exe = Resolve-DshCommand -DshCommand $DshCommand
            $report.hostExecutable = $exe
        } catch {
            $report.error = $_.Exception.Message
            return $report
        }
        try {
            $managed = Start-ManagedProcess -FilePath $exe -Arguments @('--profile', $Profile, '--port', '0', '--no-open') `
                -Environment @{ DSH_HOME = $DshHome; DSH_TELEMETRY_DISABLED = '1' }
        } catch {
            $report.error = "boot process could not start: $($_.Exception.Message)"
            return $report
        }

        $url = $null
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 250
            Read-BootLogState -Managed $managed -State $log
            if ($log.StdoutCarry -match 'dsh web:\s*(http://127\.0\.0\.1:\d+)') { $url = $Matches[1] }
            if ($url) { break }
            if ($managed.Process.HasExited) { break }
        }
        if ($null -eq $url) {
            $report.timedOut = -not $managed.Process.HasExited
            $report.error = if ($managed.Process.HasExited) { 'boot exited before printing a server URL' } else { "boot did not print a server URL within $TimeoutMs ms" }
            return $report
        }
        $report.url = $url

        $remainingMs = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
        if ($remainingMs -le 0) {
            $report.timedOut = $true
            $report.error = "boot budget of $TimeoutMs ms was exhausted before the HTTP probe"
            return $report
        }
        $probeSeconds = [Math]::Max(1, [Math]::Min($ProbeTimeoutSeconds, [int][Math]::Ceiling($remainingMs / 1000.0)))
        try {
            $resp = Invoke-WebRequest -Uri $url -SkipHttpErrorCheck -TimeoutSec $probeSeconds
            $report.status = [int]$resp.StatusCode
            $report.marker = ($resp.Content -match '__DSH_BOOT__')
        } catch {
            $report.timedOut = (Get-Date) -ge $deadline
            $report.error = if ($report.timedOut) { "boot budget of $TimeoutMs ms was exhausted during the HTTP probe" } else { "probe failed: $($_.Exception.Message)" }
            return $report
        }
        if ($report.status -ne 200 -and $report.status -ne 401) {
            $report.error = "probe returned HTTP $($report.status)"
            return $report
        }

        # A loader can fail after the HTTP surface is already serving. Give the tree time
        # to settle, then require both a live process and no fatal activation log.
        $settleUntil = (Get-Date).AddSeconds($SettleSeconds)
        while ((Get-Date) -lt $settleUntil) {
            if ((Get-Date) -ge $deadline) {
                $report.timedOut = $true
                $report.error = "boot budget of $TimeoutMs ms was exhausted during the settle window"
                return $report
            }
            if ($managed.Process.HasExited) {
                $report.error = 'boot exited during the settle window'
                return $report
            }
            Read-BootLogState -Managed $managed -State $log
            Start-Sleep -Milliseconds 250
        }

        # Drain bytes written after the last poll without re-reading the whole log.
        do {
            $before = "$($log.StdoutOffset)|$($log.StderrOffset)"
            Read-BootLogState -Managed $managed -State $log
            $after = "$($log.StdoutOffset)|$($log.StderrOffset)"
        } while ($before -ne $after)

        # SettleSeconds=0 is a supported input, so liveness cannot rely on that loop.
        if (-not $managed.Process.HasExited) { $null = $managed.Process.WaitForExit(200) }
        if ($managed.Process.HasExited) {
            $report.error = 'boot exited before its evidence could settle'
            return $report
        }
        $report.stdoutTail = Get-TailLines -Text ([string]$log.StdoutTail) -Count 5
        $report.stderrTail = Get-TailLines -Text ([string]$log.StderrTail) -Count 5
        if ($log.Fatal) {
            $report.error = "fatal activation log: $($log.Fatal)"
            return $report
        }
        if ($report.status -eq 200 -and -not $report.marker) {
            $report.error = 'HTTP 200 without the __DSH_BOOT__ marker'
            return $report
        }
        $report.ok = $true
        return $report
    } finally {
        $report.durationMs = [int]((Get-Date) - $started).TotalMilliseconds
        if ($null -ne $managed) {
            Close-ManagedProcess -Managed $managed
            if ([string]::IsNullOrEmpty($report.stdoutTail)) { $report.stdoutTail = Get-TailLines -Text (Read-TextFileTail -Path $managed.StdoutPath) -Count 5 }
            if ([string]::IsNullOrEmpty($report.stderrTail)) { $report.stderrTail = Get-TailLines -Text (Read-TextFileTail -Path $managed.StderrPath) -Count 5 }
            Remove-Item -LiteralPath $managed.StdoutPath, $managed.StderrPath -Force -ErrorAction SilentlyContinue
        }
    }
}

Export-ModuleMember -Function @('ConvertTo-GateEvidence', 'Resolve-DshCommand', 'Invoke-ProcessWithTimeout', 'Invoke-DumpGate', 'Invoke-BootGate')
