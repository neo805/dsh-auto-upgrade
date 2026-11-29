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
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.HostProbe.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Sandbox.psm1')

$script:DefaultTimeoutMs = 30000
$script:MaxCaptureLineChars = 1048576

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
        reason     = $null
        stdoutTail = $null
        stderrTail = $null
        hostExecutable = $null
        degraded   = $false
        reasonCode = $null
        targetBundle = $null
        targetStatus = $null
        skippedBundles = @()
        startupLogs = @()
        failingEntries = @()
        refusalClass = $null
        activationDiagnostics = @()
        hostProbe  = $null
        sandbox    = $null
        daemonHealth = $null
        externalState = $null
    }
}

function New-AutoUpgradeGateReport {
    <#
    .SYNOPSIS  Build a complete gate report for a gate that never ran.
    .DESCRIPTION  A real rc.5 run aborted on a headless profile: the verify script hand-built a
                  skip object, evidence conversion read `failingEntries` under strict mode and
                  threw. Gate reports must always come from one factory so a new evidence field
                  cannot be forgotten at a call site.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Gate,
        [AllowNull()][string]$Status,
        [AllowNull()][Nullable[bool]]$Ok,
        [AllowNull()][string]$Reason
    )
    $report = New-GateReport -Gate $Gate
    if (-not [string]::IsNullOrEmpty($Status)) { $report.status = $Status }
    if ($null -ne $Ok) { $report.ok = [bool]$Ok }
    if (-not [string]::IsNullOrEmpty($Reason)) { $report.reason = $Reason }
    return $report
}

function Complete-AutoUpgradeGateReport {
    <#
    .SYNOPSIS  Fill any missing optional field on a gate report before it is read.
    .DESCRIPTION  Persisted evidence and third-party callers may hand over an older, thinner
                  object. Reading it under Set-StrictMode -Version Latest throws on the first
                  absent property, which loses a whole verification run over a defaultable
                  value. Present values always win; only gaps are filled.
    #>
    param([AllowNull()]$Gate)
    if ($null -eq $Gate) { return $null }
    $complete = New-GateReport -Gate ([string]$Gate.gate)
    foreach ($property in $Gate.PSObject.Properties) {
        if ($null -eq $complete.PSObject.Properties[$property.Name]) {
            $complete | Add-Member -NotePropertyName $property.Name -NotePropertyValue $property.Value -Force
        } else {
            $complete.($property.Name) = $property.Value
        }
    }
    return $complete
}
function ConvertTo-AutoUpgradeActivationText {
    <#
    .SYNOPSIS  Strip terminal escapes and control bytes from one host output line.
    .DESCRIPTION  A host that writes colour codes must not push raw ESC bytes into the
                  persisted evidence, and a stray CR must not split one diagnostic in two.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Line)
    if ([string]::IsNullOrEmpty($Line)) { return '' }
    $text = [regex]::Replace($Line, "$([char]27)\[[0-9;?]*[A-Za-z]", '')
    $builder = [System.Text.StringBuilder]::new($text.Length)
    foreach ($character in $text.ToCharArray()) {
        if ([char]::IsControl($character) -and $character -ne "`t") { continue }
        $null = $builder.Append($character)
    }
    return $builder.ToString().Trim()
}

function Resolve-AutoUpgradeRefusalClass {
    <#
    .SYNOPSIS  Classify why a bundle refused to load.
    .DESCRIPTION  A bundle that carries its own runtime-contract whitelist rejects the
                  candidate core from inside its own code; a bundle whose engines/peer
                  declaration excludes the core is rejected by the host before it runs.
                  They share a symptom but have different fixes, so they stay separate.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return 'runtime-error' }
    if ($Message -match '(?i)unsupported\s+(?:dsh\s+)?runtime|contract-verified|refusing to load|runtime\s+contract') {
        return 'runtime-contract'
    }
    if ($Message -match '(?i)\bengines(?:\.dsh)?\b|peer[ -]?dependen|incompatible with dsh') {
        return 'declaration'
    }
    return 'runtime-error'
}

function Test-AutoUpgradeActivationDiagnosticLine {
    param([AllowEmptyString()][AllowNull()][string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return $false }
    if ($Line -match '(?i)did not activate') { return $true }
    if ($Line -match '(?i)refusing to load') { return $true }
    return ($Line -match '^[A-Za-z0-9_.@/\-]+\s+\([^()\s]+\):\s*(?:Error|Warning):')
}

function ConvertFrom-AutoUpgradeActivationLog {
    <#
    .SYNOPSIS  Recover the failing entries, their packages and the refusal class from host output.
    .DESCRIPTION  The host prints one counted warning and one line per dead entry:
                      dsh: warning: 1 entry did not activate
                      effort-router (dsh-effort-router): Error: ... Refusing to load.
                  Anything that does not match those exact shapes is ignored, so a plugin's
                  own words cannot invent an entry that the host never reported.
    #>
    param([AllowNull()][AllowEmptyCollection()][string[]]$Lines = @())
    $entriesNotActivated = 0
    $failures = [System.Collections.Generic.List[object]]::new()
    foreach ($raw in @($Lines)) {
        if ($null -eq $raw) { continue }
        $line = ConvertTo-AutoUpgradeActivationText -Line ([string]$raw)
        if ($line.Length -eq 0) { continue }
        $counted = [regex]::Match($line, '(?i)dsh:\s+warning:\s+(?<count>\d+)\s+entr(?:y|ies)\s+did not activate')
        if ($counted.Success) {
            $entriesNotActivated = [Math]::Max($entriesNotActivated, [int]$counted.Groups['count'].Value)
            continue
        }
        $parsed = [regex]::Match($line, '^(?<entry>[A-Za-z0-9_.@/\-]+)\s+\((?<package>[^()\s]+)\):\s*(?<level>Error|Warning):\s*(?<message>.+)$')
        if (-not $parsed.Success) { continue }
        $message = [string]$parsed.Groups['message'].Value.Trim()
        if ($message.Length -gt 400) { $message = $message.Substring(0, 400) }
        $failures.Add([pscustomobject]@{
                entry        = [string]$parsed.Groups['entry'].Value
                package      = [string]$parsed.Groups['package'].Value
                level        = [string]$parsed.Groups['level'].Value
                message      = $message
                refusalClass = Resolve-AutoUpgradeRefusalClass -Message $message
            })
    }
    $classes = @($failures | ForEach-Object { [string]$_.refusalClass })
    $refusalClass = if ($classes -contains 'runtime-contract') {
        'runtime-contract'
    } elseif ($classes -contains 'declaration') {
        'declaration'
    } elseif ($failures.Count -gt 0) {
        'runtime-error'
    } else {
        $null
    }
    $reasonCode = if ($refusalClass -eq 'runtime-contract') {
        'BUNDLE_REFUSED_CONTRACT'
    } elseif ($refusalClass -eq 'declaration') {
        'BUNDLE_REFUSED_DECLARATION'
    } else {
        'STARTUP_FAILED'
    }
    return [pscustomobject]@{
        entriesNotActivated = [int]$entriesNotActivated
        failures            = @($failures)
        refusalClass        = $refusalClass
        reasonCode          = $reasonCode
    }
}

function New-YamlSequenceState {
    return [pscustomobject]@{
        ok          = $true
        reason      = $null
        itemCount   = 0
        seenContent = $false
        documentSeen = $false
    }
}

function Add-YamlSequenceLine {
    <#
    .SYNOPSIS  Feed one complete line to the full-stream YAML shape validator.
    .DESCRIPTION  The same rules work for a whole dump and for incremental capture, so a valid
                  tail can never hide an invalid prefix and the host serializer remains the
                  authority for deeper YAML semantics.
    #>
    param([Parameter(Mandatory = $true)]$State, [AllowEmptyString()][string]$Line)
    if (-not $State.ok) { return }
    $line = $Line.TrimEnd("`r")
    if ($line.Trim().Length -eq 0) { return }
    if ($line.TrimStart().StartsWith('#')) { return }
    if ($line -match '^\s*\t') {
        $State.ok = $false
        $State.reason = 'dump output contains a tab indentation'
        return
    }
    if ($line -eq '---') {
        # Only a single document-start marker before any sequence content is valid. A marker
        # after content starts a second document even when documentSeen was never set; the
        # old documentSeen-only check let `- id: a / --- / - id: b` pass as one sequence.
        if ($State.documentSeen -or $State.seenContent) {
            $State.ok = $false
            $State.reason = 'dump output has a second document'
            return
        }
        $State.documentSeen = $true
        return
    }
    if ($line -match '^-\s' -or $line -eq '-') {
        $State.seenContent = $true
        $State.itemCount++
        return
    }
    if ($line -match '^\s+\S') {
        if (-not $State.seenContent) {
            $State.ok = $false
            $State.reason = 'dump output starts with an indented mapping'
        }
        return
    }
    $State.ok = $false
    $State.reason = "dump output is not a top-level YAML sequence (line: $($line.Substring(0, [Math]::Min(40, $line.Length))))"
}

function Complete-YamlSequenceState {
    param([Parameter(Mandatory = $true)]$State)
    if ($State.ok -and $State.itemCount -eq 0) {
        $State.ok = $false
        $State.reason = 'dump output contains no YAML sequence items'
    }
    return [pscustomobject]@{ ok = [bool]$State.ok; reason = $State.reason; itemCount = [int]$State.itemCount }
}

function ConvertTo-GateEvidence {
    <#
    .SYNOPSIS  Persistable, privacy-safe projection of a gate report (no raw stdout/stderr).
    #>
    param([AllowNull()]$Gate)
    if ($null -eq $Gate) { return $null }
    $Gate = Complete-AutoUpgradeGateReport -Gate $Gate
    return [ordered]@{
        gate       = $Gate.gate
        ok         = [bool]$Gate.ok
        exitCode   = $Gate.exitCode
        timedOut   = [bool]$Gate.timedOut
        warnings   = [int]$Gate.warnings
        note       = if ($Gate.note) { $Gate.note } elseif ($Gate.error) { $Gate.error } elseif ($Gate.reason) { $Gate.reason } else { $null }
        url        = $Gate.url
        status     = $Gate.status
        marker     = [bool]$Gate.marker
        durationMs = [int]$Gate.durationMs
        error      = $Gate.error
        hostExecutable = $Gate.hostExecutable
        degraded   = [bool]$Gate.degraded
        reasonCode = $Gate.reasonCode
        targetBundle = $Gate.targetBundle
        targetStatus = $Gate.targetStatus
        skippedBundles = @($Gate.skippedBundles | ForEach-Object {
                [ordered]@{ name = [string]$_.name; stream = [string]$_.stream }
            })
        startupLogs = @($Gate.startupLogs | ForEach-Object {
                [ordered]@{
                    file         = [string]$_.file
                    status       = [string]$_.status
                    warningCount = [int]$_.warningCount
                    failureCount = [int]$_.failureCount
                }
            })
        failingEntries = @($Gate.failingEntries | ForEach-Object {
                [ordered]@{
                    entry        = [string]$_.entry
                    package      = [string]$_.package
                    level        = [string]$_.level
                    refusalClass = [string]$_.refusalClass
                    message      = [string]$_.message
                }
            })
        refusalClass = $Gate.refusalClass
        activationDiagnostics = @($Gate.activationDiagnostics | ForEach-Object { [string]$_ })
        sandbox = if ($null -ne $Gate.sandbox) {
            [ordered]@{
                name          = [string]$Gate.sandbox.name
                root          = ConvertTo-AutoUpgradeSafeText -Text ([string]$Gate.sandbox.root) -DshHome $env:DSH_HOME
                daemonBundles = @($Gate.sandbox.daemonBundles | ForEach-Object { [string]$_ })
            }
        } else { $null }
        daemonHealth = if ($null -ne $Gate.daemonHealth) {
            [ordered]@{
                ok        = [bool]$Gate.daemonHealth.ok
                reason    = if ($Gate.daemonHealth.reason) { ConvertTo-AutoUpgradeSafeText -Text ([string]$Gate.daemonHealth.reason) -DshHome $env:DSH_HOME } else { $null }
                instances = @($Gate.daemonHealth.instances | ForEach-Object {
                        [ordered]@{
                            bundle   = [string]$_.bundle
                            instance = [string]$_.instance
                            pid      = [int]$_.pid
                            port     = $_.port
                            alive    = [bool]$_.alive
                        }
                    })
            }
        } else { $null }
        externalState = if ($null -ne $Gate.externalState) {
            [ordered]@{
                changed = [bool]$Gate.externalState.changed
                changes = @($Gate.externalState.changes | ForEach-Object {
                        [ordered]@{
                            path   = ConvertTo-AutoUpgradeSafeText -Text ([string]$_.path) -DshHome $env:DSH_HOME
                            reason = [string]$_.reason
                        }
                    })
            }
        } else { $null }
    }
}

function Resolve-GatePatchPaths {
    <#
    .SYNOPSIS  Validate an ordered overlay list before the host process starts.
    .DESCRIPTION  DSH applies repeated `--patch` layers in argument order. A missing or
                  reparse-point overlay is refused here so a gate can never run with a
                  silently different composition than the one the caller intended.
    #>
    param([AllowEmptyCollection()][string[]]$PatchPaths = @())
    $resolved = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in @($PatchPaths)) {
        if ([string]::IsNullOrWhiteSpace([string]$raw)) { throw 'patch overlay path is empty' }
        if (-not (Test-Path -LiteralPath $raw -PathType Leaf)) { throw "patch overlay not found: $raw" }
        $item = Get-Item -LiteralPath $raw -Force
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "patch overlay is a reparse point: $raw"
        }
        $resolved.Add($item.FullName)
    }
    return @($resolved)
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
    # Core and Gates share one executable identity. Start-Process cannot launch a .ps1 shim;
    # the npm install ships dsh.cmd / dsh.exe next to it, so both resolve to that sibling.
    return (Resolve-AutoUpgradeExecutableShim -Path $source)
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

    public sealed class SuspendedProcessStart : IDisposable
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct SECURITY_ATTRIBUTES
        {
            public int nLength;
            public IntPtr lpSecurityDescriptor;
            public bool bInheritHandle;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO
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
        private struct PROCESS_INFORMATION
        {
            public IntPtr hProcess;
            public IntPtr hThread;
            public int dwProcessId;
            public int dwThreadId;
        }

        private const int STARTF_USESTDHANDLES = 0x00000100;
        private const int STD_INPUT_HANDLE = -10;
        private const uint CREATE_SUSPENDED = 0x00000004;
        private const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;
        private const uint HANDLE_FLAG_INHERIT = 0x00000001;

        public IntPtr ProcessHandle { get; private set; }
        public IntPtr StdoutRead { get; private set; }
        public IntPtr StderrRead { get; private set; }
        public int ProcessId { get; private set; }
        private IntPtr threadHandle;
        private bool resumed;

        public static SuspendedProcessStart Create(string applicationName, string commandLine, string workingDirectory, string environmentBlock)
        {
            var start = new SuspendedProcessStart();
            IntPtr stdoutWrite = IntPtr.Zero;
            IntPtr stderrWrite = IntPtr.Zero;
            IntPtr environment = IntPtr.Zero;
            var sa = new SECURITY_ATTRIBUTES();
            sa.nLength = Marshal.SizeOf(sa);
            sa.bInheritHandle = true;
            try
            {
                if (!CreatePipe(out IntPtr stdoutRead, out stdoutWrite, ref sa, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
                start.StdoutRead = stdoutRead;
                if (!CreatePipe(out IntPtr stderrRead, out stderrWrite, ref sa, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
                start.StderrRead = stderrRead;
                if (!SetHandleInformation(start.StdoutRead, HANDLE_FLAG_INHERIT, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (!SetHandleInformation(start.StderrRead, HANDLE_FLAG_INHERIT, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());

                var info = new STARTUPINFO();
                info.cb = Marshal.SizeOf(info);
                info.dwFlags = STARTF_USESTDHANDLES;
                info.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
                info.hStdOutput = stdoutWrite;
                info.hStdError = stderrWrite;
                var processInfo = new PROCESS_INFORMATION();
                environment = Marshal.StringToHGlobalUni(environmentBlock);
                var mutableCommandLine = new System.Text.StringBuilder(commandLine);
                if (!CreateProcessW(applicationName, mutableCommandLine, IntPtr.Zero, IntPtr.Zero, true,
                        CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT, environment,
                        string.IsNullOrWhiteSpace(workingDirectory) ? null : workingDirectory, ref info, out processInfo))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
                start.ProcessHandle = processInfo.hProcess;
                start.threadHandle = processInfo.hThread;
                start.ProcessId = processInfo.dwProcessId;
                return start;
            }
            catch
            {
                start.Dispose();
                throw;
            }
            finally
            {
                if (stdoutWrite != IntPtr.Zero) CloseHandle(stdoutWrite);
                if (stderrWrite != IntPtr.Zero) CloseHandle(stderrWrite);
                if (environment != IntPtr.Zero) Marshal.FreeHGlobal(environment);
            }
        }

        public void Resume()
        {
            if (resumed) return;
            if (threadHandle == IntPtr.Zero) throw new ObjectDisposedException(nameof(SuspendedProcessStart));
            uint previous = ResumeThread(threadHandle);
            if (previous == uint.MaxValue) throw new Win32Exception(Marshal.GetLastWin32Error());
            CloseHandle(threadHandle);
            threadHandle = IntPtr.Zero;
            resumed = true;
        }

        public void DetachReadHandles()
        {
            StdoutRead = IntPtr.Zero;
            StderrRead = IntPtr.Zero;
        }

        public void Dispose()
        {
            if (threadHandle != IntPtr.Zero) { CloseHandle(threadHandle); threadHandle = IntPtr.Zero; }
            if (ProcessHandle != IntPtr.Zero) { CloseHandle(ProcessHandle); ProcessHandle = IntPtr.Zero; }
            if (StdoutRead != IntPtr.Zero) { CloseHandle(StdoutRead); StdoutRead = IntPtr.Zero; }
            if (StderrRead != IntPtr.Zero) { CloseHandle(StderrRead); StderrRead = IntPtr.Zero; }
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CreatePipe(out IntPtr readPipe, out IntPtr writePipe, ref SECURITY_ATTRIBUTES attributes, uint size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr GetStdHandle(int standardHandle);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CreateProcessW(string applicationName, System.Text.StringBuilder commandLine,
            IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint creationFlags,
            IntPtr environment, string currentDirectory, ref STARTUPINFO startupInfo, out PROCESS_INFORMATION processInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint ResumeThread(IntPtr threadHandle);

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

function ConvertTo-ManagedCommandLineArgument {
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $builder = [System.Text.StringBuilder]::new()
    $null = $builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            $null = $builder.Append('\' * (2 * $backslashes + 1))
            $null = $builder.Append('"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) { $null = $builder.Append('\' * $backslashes) }
        $backslashes = 0
        $null = $builder.Append($character)
    }
    if ($backslashes -gt 0) { $null = $builder.Append('\' * (2 * $backslashes)) }
    $null = $builder.Append('"')
    return $builder.ToString()
}

function New-ManagedEnvironmentBlock {
    param([hashtable]$Overrides = @{})
    $environment = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        $environment[[string]$entry.Key] = [string]$entry.Value
    }
    foreach ($key in $Overrides.Keys) {
        if ($null -eq $Overrides[$key]) { $null = $environment.Remove([string]$key) }
        else { $environment[[string]$key] = [string]$Overrides[$key] }
    }
    $entries = @($environment.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" })
    return (($entries -join "`0") + "`0`0")
}

function Start-ManagedProcess {
    <#
    .SYNOPSIS  Start a process with a job object and bounded, streaming pipe capture.
    .DESCRIPTION  On Windows the primary thread is created suspended, the process is assigned
                  to its JobObject while it cannot execute user code, and only then resumed.
                  Output is decoded and classified as it arrives. Only a bounded tail is kept
                  in memory, so a flooding child cannot grow a temp file without limit.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [string]$WorkingDirectory,
        [ValidateSet('dump', 'boot')][string]$CaptureMode = 'boot',
        [ValidateRange(8192, 16777216)][int]$CaptureLimitChars = 8192,
        [switch]$CaptureFull
    )

    $proc = $null
    $job = $null
    $native = $null
    $stdoutStream = $null
    $stderrStream = $null
    $startedProcess = $false
    $assignedBeforeResume = $false
    try {
        if ($IsWindows) {
            $applicationName = $FilePath
            $argumentList = [System.Collections.Generic.List[string]]::new()
            $argumentList.Add((ConvertTo-ManagedCommandLineArgument -Value $FilePath))
            foreach ($argument in $Arguments) {
                $argumentList.Add((ConvertTo-ManagedCommandLineArgument -Value ([string]$argument)))
            }
            $innerCommandLine = $argumentList -join ' '
            $extension = [System.IO.Path]::GetExtension($FilePath)
            if ($extension -in @('.cmd', '.bat')) {
                # CreateProcess cannot execute a batch file directly. Launch it through
                # cmd.exe while preserving the suspended-create contract.
                $applicationName = if ([string]::IsNullOrWhiteSpace($env:ComSpec)) { "$env:SystemRoot\System32\cmd.exe" } else { $env:ComSpec }
                $commandParts = [System.Collections.Generic.List[string]]::new()
                $commandParts.Add((ConvertTo-ManagedCommandLineArgument -Value $applicationName))
                $commandParts.Add('/d')
                $commandParts.Add('/c')
                $commandParts.Add('call')
                $commandParts.Add($innerCommandLine)
                $commandLine = $commandParts -join ' '
            } else {
                $commandLine = $innerCommandLine
            }
            $environmentBlock = New-ManagedEnvironmentBlock -Overrides $Environment
            $native = [AutoUpgrade.SuspendedProcessStart]::Create($applicationName, $commandLine, $WorkingDirectory, $environmentBlock)
            $proc = [System.Diagnostics.Process]::GetProcessById($native.ProcessId)
            $stdoutStream = [System.IO.FileStream]::new([Microsoft.Win32.SafeHandles.SafeFileHandle]::new($native.StdoutRead, $true), [System.IO.FileAccess]::Read, 16384, $false)
            $stderrStream = [System.IO.FileStream]::new([Microsoft.Win32.SafeHandles.SafeFileHandle]::new($native.StderrRead, $true), [System.IO.FileAccess]::Read, 16384, $false)
            $native.DetachReadHandles()
            $job = New-AutoUpgradeJobObject
            try {
                $job.Assign($proc.Handle)
            } catch {
                throw "process job assignment failed: $($_.Exception.Message)"
            }
            $native.Resume()
            $assignedBeforeResume = $true
            $startedProcess = $true
        } else {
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
            $stdoutStream = $proc.StandardOutput.BaseStream
            $stderrStream = $proc.StandardError.BaseStream
        }

        $encoding = [System.Text.UTF8Encoding]::new($false, $false)
        $state = @{
            Mode                = $CaptureMode
            StdoutBuffer        = [byte[]]::new(16384)
            StderrBuffer        = [byte[]]::new(16384)
            StdoutCharBuffer    = [char[]]::new(16384)
            StderrCharBuffer    = [char[]]::new(16384)
            StdoutDecoder       = $encoding.GetDecoder()
            StderrDecoder       = $encoding.GetDecoder()
            StdoutTask          = $null
            StderrTask          = $null
            StdoutEof           = $false
            StderrEof           = $false
            StdoutTail          = ''
            StderrTail          = ''
            StdoutLineCarry     = ''
            StderrLineCarry     = ''
            StdoutWarningCarry  = ''
            StderrWarningCarry  = ''
            CaptureLimitChars   = $CaptureLimitChars
            CaptureFull         = [bool]$CaptureFull
            StdoutFull          = if ($CaptureFull) { [System.Text.StringBuilder]::new() } else { $null }
            StderrFull          = if ($CaptureFull) { [System.Text.StringBuilder]::new() } else { $null }
            Warnings            = 0
            Fatal               = $null
            ActivationLines     = [System.Collections.Generic.List[string]]::new()
            Url                 = $null
            CaptureError        = $null
            SkippedBundles      = [System.Collections.Generic.List[object]]::new()
            YamlState           = if ($CaptureMode -eq 'dump') { New-YamlSequenceState } else { $null }
        }
        $managed = [pscustomobject]@{
            Process      = $proc
            Job          = $job
            State        = $state
            StdoutStream = $stdoutStream
            StderrStream = $stderrStream
            AssignedBeforeResume = $assignedBeforeResume
            Stopped      = $false
            Closed       = $false
        }
        Start-ManagedRead -Managed $managed -Name 'Stdout'
        Start-ManagedRead -Managed $managed -Name 'Stderr'
        return $managed
    } catch {
        if ($startedProcess -and $null -ne $proc) {
            try { if (-not $proc.HasExited) { $proc.Kill($true) } } catch { }
        }
        if ($null -ne $stdoutStream) { try { $stdoutStream.Dispose() } catch { } }
        if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } }
        if ($null -ne $native) { try { $native.Dispose() } catch { } }
        if ($null -ne $proc) { try { $proc.Dispose() } catch { } }
        if ($null -ne $job) { $job.Dispose() }
        throw
    }
}

function Start-ManagedRead {
    param(
        [Parameter(Mandatory = $true)]$Managed,
        [Parameter(Mandatory = $true)][ValidateSet('Stdout', 'Stderr')][string]$Name
    )
    $state = $Managed.State
    $stream = if ($Name -eq 'Stdout') { $Managed.StdoutStream } else { $Managed.StderrStream }
    $buffer = [byte[]]$state["${Name}Buffer"]
    $state["${Name}Task"] = $stream.ReadAsync($buffer, 0, $buffer.Length)
}

function Add-ManagedLine {
    param($Managed, [string]$Name, [string]$Line)
    $state = $Managed.State
    if ($state.Mode -eq 'dump') {
        # Only the exact host diagnostic is an observation. Lookalike text (no `dsh:`
        # prefix, a missing colon separator, or single quotes) must never create one.
        $skip = [regex]::Match($Line, '^dsh:\s+skipping profile bundle "(?<name>[^"]+)":(?:\s|$)')
        if ($skip.Success) {
            $state.SkippedBundles.Add([pscustomobject]@{
                    name   = [string]$skip.Groups['name'].Value
                    stream = $Name.ToLowerInvariant()
                })
            return
        }
        if ($Name -eq 'Stdout') { Add-YamlSequenceLine -State $state.YamlState -Line $Line }
        return
    }
    if ($Name -eq 'Stdout' -and [string]::IsNullOrWhiteSpace([string]$state.Url)) {
        $match = [regex]::Match($Line, 'dsh web:\s*(?<url>http://127\.0\.0\.1:\d+(?:/[^\s\x1b"''<>)]*)?)')
        if ($match.Success) { $state.Url = $match.Groups['url'].Value.Trim() }
    }
    if ($Line -match '(?i)(fatal load failure|did not activate|fatal error)') {
        $state.Fatal = $Matches[1]
    }
    # DSH writes activation failures to stderr, which never reaches the candidate home's
    # logs/ directory. Keep a bounded copy of the diagnostic lines so the gate can name the
    # entry that died instead of reporting the bare phrase.
    if ($Name -eq 'Stderr' -and $state.ActivationLines.Count -lt 40 -and (Test-AutoUpgradeActivationDiagnosticLine -Line $Line)) {
        $state.ActivationLines.Add([string]$Line)
    }
}

function Add-ManagedText {
    param($Managed, [string]$Name, [string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return }
    $state = $Managed.State
    if ($null -ne $state.CaptureError) { return }
    $limit = if ($state.Contains('CaptureLimitChars')) { [int]$state.CaptureLimitChars } else { 8192 }
    $captureFull = $state.Contains('CaptureFull') -and [bool]$state.CaptureFull
    if ($captureFull) {
        $full = $state["${Name}Full"]
        if ($full.Length + $Text.Length -gt $limit) {
            $state.CaptureError = "CONFIG_CAPTURE_TRUNCATED: ${Name} exceeded the $limit-character complete capture budget"
            return
        }
        $null = $full.Append($Text)
    }
    $tailLimit = if ($captureFull -and $limit -gt 8192) { 8192 } else { $limit }
    $state["${Name}Tail"] = Add-BoundedTail -Existing ([string]$state["${Name}Tail"]) -Chunk $Text -MaxChars $tailLimit

    if ($state.Mode -eq 'dump') {
        $warningKey = "${Name}WarningCarry"
        $carry = [string]$state[$warningKey]
        $scan = $carry + $Text
        foreach ($match in [regex]::Matches($scan, 'patch:\s*entry\s+\S+\s+not found')) {
            if ($match.Index + $match.Length -gt $carry.Length) { $state.Warnings++ }
        }
        $state[$warningKey] = if ($scan.Length -gt 2048) { $scan.Substring($scan.Length - 2048) } else { $scan }
    }

    $lineKey = "${Name}LineCarry"
    # Scan only the new chunk and keep the incomplete line in a mutable builder. Splitting
    # the accumulated carry on every chunk made a 1 MiB line quadratic in both divides and
    # string concatenations, even though the logical result was correct.
    $carry = $state[$lineKey]
    if ($carry -isnot [System.Text.StringBuilder]) {
        $carry = [System.Text.StringBuilder]::new([string]$carry)
        $state[$lineKey] = $carry
    }
    $offset = 0
    while ($offset -lt $Text.Length) {
        $newline = $Text.IndexOf("`n", $offset)
        if ($newline -lt 0) {
            $null = $carry.Append($Text.Substring($offset))
            break
        }
        $null = $carry.Append($Text.Substring($offset, $newline - $offset))
        if ($carry.Length -gt $script:MaxCaptureLineChars) {
            $state.CaptureError = "${Name} output line exceeded the $($script:MaxCaptureLineChars)-character capture limit"
            $null = $carry.Clear()
            return
        }
        Add-ManagedLine -Managed $Managed -Name $Name -Line $carry.ToString()
        $null = $carry.Clear()
        $offset = $newline + 1
    }
    if ($carry.Length -gt $script:MaxCaptureLineChars) {
        $state.CaptureError = "${Name} output line exceeded the $($script:MaxCaptureLineChars)-character capture limit"
        $null = $carry.Clear()
    }
}

function Complete-ManagedTextStream {
    param($Managed, [string]$Name)
    $state = $Managed.State
    if ([bool]$state["${Name}Eof"]) { return }
    $charBuffer = [char[]]$state["${Name}CharBuffer"]
    try {
        $flushed = $state["${Name}Decoder"].GetChars([byte[]]::new(0), 0, 0, $charBuffer, 0, $true)
        if ($flushed -gt 0) {
            Add-ManagedText -Managed $Managed -Name $Name -Text ([string]::new($charBuffer, 0, $flushed))
        }
    } catch { }
    $carry = [string]$state["${Name}LineCarry"]
    if ($carry.Length -gt 0) {
        Add-ManagedLine -Managed $Managed -Name $Name -Line $carry
        $state["${Name}LineCarry"] = ''
    }
    $state["${Name}Eof"] = $true
}

function Receive-ManagedStreams {
    <# .SYNOPSIS Drain every completed async read once without blocking. #>
    param([Parameter(Mandatory = $true)]$Managed)
    $state = $Managed.State
    $received = $false
    foreach ($name in @('Stdout', 'Stderr')) {
        if ([bool]$state["${Name}Eof"]) { continue }
        $task = $state["${Name}Task"]
        if ($null -eq $task -or -not $task.IsCompleted) { continue }
        try {
            $count = [int]$task.Result
        } catch {
            $state.CaptureError = "read ${name}: $($_.Exception.Message)"
            Complete-ManagedTextStream -Managed $Managed -Name $name
            continue
        }
        if ($count -le 0) {
            Complete-ManagedTextStream -Managed $Managed -Name $name
            continue
        }
        $received = $true
        $decoder = $state["${Name}Decoder"]
        $bytes = [byte[]]$state["${Name}Buffer"]
        $chars = [char[]]$state["${Name}CharBuffer"]
        try {
            $charCount = $decoder.GetChars($bytes, 0, $count, $chars, 0, $false)
            if ($charCount -gt 0) {
                Add-ManagedText -Managed $Managed -Name $name -Text ([string]::new($chars, 0, $charCount))
            }
        } catch {
            $state.CaptureError = "decode ${name}: $($_.Exception.Message)"
            Complete-ManagedTextStream -Managed $Managed -Name $name
            continue
        }
        Start-ManagedRead -Managed $Managed -Name $name
    }
    return $received
}

function Complete-ManagedCapture {
    <# .SYNOPSIS Drain until both pipes close or the cleanup budget expires. #>
    param([Parameter(Mandatory = $true)]$Managed, [int]$BudgetMs = 2000)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.ElapsedMilliseconds -lt $BudgetMs) {
        $received = Receive-ManagedStreams -Managed $Managed
        if ([bool]$Managed.State.StdoutEof -and [bool]$Managed.State.StderrEof) { return $true }
        if (-not $received) { Start-Sleep -Milliseconds 10 }
    }
    return [bool](([bool]$Managed.State.StdoutEof) -and ([bool]$Managed.State.StderrEof))
}

function Stop-ManagedProcess {
    <# .SYNOPSIS Kill the process tree once, then release the job handle. #>
    param([Parameter(Mandatory = $true)]$Managed)
    if ([bool]$Managed.Stopped) { return }
    $Managed.Stopped = $true
    if ($null -ne $Managed.Process -and -not $Managed.Process.HasExited) {
        try { $Managed.Process.Kill($true) } catch { }
        try { $null = $Managed.Process.WaitForExit(1000) } catch { }
    }
    if ($null -ne $Managed.Job) {
        try { $Managed.Job.Dispose() } catch { }
        $Managed.Job = $null
    }
}

function Close-ManagedProcess {
    param([Parameter(Mandatory = $true)]$Managed, [int]$CleanupBudgetMs = 2000)
    if ([bool]$Managed.Closed) { return $true }
    Stop-ManagedProcess -Managed $Managed
    $complete = Complete-ManagedCapture -Managed $Managed -BudgetMs $CleanupBudgetMs
    foreach ($stream in @($Managed.StdoutStream, $Managed.StderrStream)) {
        if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
    }
    # ExitCode and all captured state are already materialized by the callers. Releasing the
    # Process here prevents repeated in-process gate calls from waiting for finalizers.
    if ($null -ne $Managed.Process) { try { $Managed.Process.Dispose() } catch { } }
    $Managed.Closed = $true
    return $complete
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

function Invoke-ProcessWithTimeout {
    <#
    .SYNOPSIS  Run a command with a monotonic deadline and bounded streaming capture.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 30000,
        [hashtable]$Environment = @{},
        [string]$WorkingDirectory,
        [ValidateSet('dump', 'boot')][string]$CaptureMode = 'boot',
        [int]$CleanupBudgetMs = 2000,
        [ValidateRange(8192, 16777216)][int]$CaptureLimitChars = 8192,
        [switch]$CaptureFull
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $managed = $null
    try {
        $managed = Start-ManagedProcess -FilePath $FilePath -Arguments $Arguments -Environment $Environment `
            -WorkingDirectory $WorkingDirectory -CaptureMode $CaptureMode -CaptureLimitChars $CaptureLimitChars -CaptureFull:$CaptureFull
        $timedOut = $false
        while ($watch.ElapsedMilliseconds -lt $TimeoutMs) {
            $received = Receive-ManagedStreams -Managed $managed
            if ($managed.Process.HasExited) { break }
            if (-not $received) { Start-Sleep -Milliseconds 20 }
        }
        if (-not $managed.Process.HasExited) {
            $timedOut = $true
        }
        Stop-ManagedProcess -Managed $managed
        $drained = Complete-ManagedCapture -Managed $managed -BudgetMs $CleanupBudgetMs
        $state = $managed.State
        $shape = if ($CaptureMode -eq 'dump') { Complete-YamlSequenceState -State $state.YamlState } else { $null }
        $exitCode = $null
        if (-not $timedOut) {
            try { $exitCode = $managed.Process.ExitCode } catch { }
        }
        $result = [pscustomobject]@{
            exitCode       = $exitCode
            timedOut       = $timedOut
            cleanupTimedOut = -not $drained
            stdout         = [string]$state.StdoutTail
            stderr         = [string]$state.StderrTail
            stdoutFull     = if ([bool]$state.CaptureFull) { [string]$state.StdoutFull } else { $null }
            stderrFull     = if ([bool]$state.CaptureFull) { [string]$state.StderrFull } else { $null }
            stdoutTail     = [string]$state.StdoutTail
            stderrTail     = [string]$state.StderrTail
            warnings       = [int]$state.Warnings
            yamlOk         = if ($null -ne $shape) { [bool]$shape.ok } else { $null }
            yamlReason     = if ($null -ne $shape) { $shape.reason } else { $null }
            yamlItemCount  = if ($null -ne $shape) { [int]$shape.itemCount } else { 0 }
            captureError   = $state.CaptureError
            skippedBundles = @($state.SkippedBundles)
            durationMs     = [int]$watch.ElapsedMilliseconds
        }
        $null = Close-ManagedProcess -Managed $managed -CleanupBudgetMs 0
        return $result
    } finally {
        if ($null -ne $managed -and -not [bool]$managed.Closed) {
            $null = Close-ManagedProcess -Managed $managed -CleanupBudgetMs $CleanupBudgetMs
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
        [string]$TargetBundle,
        [switch]$RequireNoSkippedBundles,
        [int]$TimeoutMs = $script:DefaultTimeoutMs
    )
    $report = New-GateReport -Gate 'dump-default'
    # --dump-default-config prints the bundle layers and takes no --patch.
    # Silent overlays are boot-time only.
    try {
        $exe = Resolve-DshCommand -DshCommand $DshCommand
        $report.hostExecutable = $exe
    } catch {
        $report.error = $_.Exception.Message
        $report.note = $report.error
        return $report
    }
    $arguments = @('--profile', $Profile, '--dump-default-config')
    try {
        $run = Invoke-ProcessWithTimeout -FilePath $exe -Arguments $arguments `
            -TimeoutMs $TimeoutMs -Environment @{ DSH_HOME = $DshHome } -CaptureMode 'dump'
    } catch {
        $report.error = "dump gate could not start: $($_.Exception.Message)"
        $report.note = $report.error
        return $report
    }
    $report.durationMs = $run.durationMs
    $report.exitCode = $run.exitCode
    $report.timedOut = [bool]$run.timedOut
    $report.warnings = [int]$run.warnings
    $report.skippedBundles = @($run.skippedBundles | ForEach-Object {
            [pscustomobject]@{ name = [string]$_.name; stream = [string]$_.stream }
        })
    $report.targetBundle = if ([string]::IsNullOrWhiteSpace($TargetBundle)) { $null } else { $TargetBundle }
    if (-not [string]::IsNullOrWhiteSpace($TargetBundle)) {
        $targetSkipped = @($report.skippedBundles | Where-Object { [string]$_.name -ceq $TargetBundle }).Count -gt 0
        $report.targetStatus = if ($targetSkipped) { 'skipped' } else { 'not-skipped' }
    } else {
        $report.targetStatus = $null
    }
    if ($null -ne $report.targetStatus -and $report.targetStatus -eq 'skipped') {
        $report.reasonCode = 'TARGET_BUNDLE_SKIPPED'
        $report.error = "dump skipped target bundle '$TargetBundle'"
        $report.note = $report.error
        $report.ok = $false
    } elseif ($RequireNoSkippedBundles -and @($report.skippedBundles).Count -gt 0) {
        $names = @($report.skippedBundles | ForEach-Object { [string]$_.name }) -join ', '
        $report.reasonCode = 'CORE_BUNDLE_SKIPPED'
        $report.error = "dump skipped deployed bundle(s) under the candidate core: $names"
        $report.note = $report.error
        $report.ok = $false
    } elseif (@($report.skippedBundles).Count -gt 0) {
        $report.reasonCode = 'NON_TARGET_BUNDLE_SKIPPED'
        $report.degraded = $true
    }
    $report.stderrTail = Get-TailLines -Text $run.stderr -Count 5
    if ($run.timedOut) { $report.error = "dump gate timed out after $TimeoutMs ms"; return $report }
    if ($run.captureError) { $report.error = "dump capture failed: $($run.captureError)"; return $report }
    if ($run.cleanupTimedOut) { $report.error = 'dump output did not close within the cleanup budget'; return $report }
    if ($run.exitCode -ne 0) {
        $first = if ($run.stderr) { ($run.stderr -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1) } else { $null }
        $report.error = "dump gate exited with $($run.exitCode)"
        if ($first) { $report.note = $first.Trim() }
        return $report
    }
    if (-not [bool]$run.yamlOk) {
        $report.error = [string]$run.yamlReason
        $report.note = [string]$run.yamlReason
        return $report
    }
    if ($report.targetStatus -ne 'skipped' -and [string]$report.reasonCode -ne 'CORE_BUNDLE_SKIPPED') { $report.ok = $true }
    return $report
}

function Get-AutoUpgradeConfigText {
    <#
    .SYNOPSIS  Read the merged profile config (`--dump-config`) with a capture budget large enough for entry maps.
    #>
    param(
        [string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [int]$TimeoutMs = 60000,
        [ValidateRange(8192, 16777216)][int]$CaptureLimitChars = 16777216
    )
    $executable = Resolve-DshCommand -DshCommand $DshCommand
    $run = Invoke-ProcessWithTimeout -FilePath $executable `
        -Arguments @('--profile', $Profile, '--dump-config') `
        -Environment @{ DSH_HOME = $DshHome; DSH_TELEMETRY_DISABLED = '1' } `
        -TimeoutMs $TimeoutMs -CaptureMode 'dump' -CaptureLimitChars $CaptureLimitChars -CaptureFull
    if ([bool]$run.timedOut) { throw "config dump timed out after $TimeoutMs ms" }
    if (-not [string]::IsNullOrWhiteSpace([string]$run.captureError)) { throw "config dump: $($run.captureError)" }
    if ($null -eq $run.exitCode -or [int]$run.exitCode -ne 0) { throw "config dump exited with $($run.exitCode)" }
    if (-not [bool]$run.yamlOk) { throw "config dump: $($run.yamlReason)" }
    if ([string]::IsNullOrWhiteSpace([string]$run.stdoutFull)) { throw 'config dump produced no stdout' }
    return [string]$run.stdoutFull
}

function ConvertTo-GateEvidenceUrl {
    <# .SYNOPSIS Keep only scheme/host/port; any startup token or path stays out of evidence. #>
    param([AllowNull()][string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    try {
        $uri = [uri]$Url
        return $uri.GetComponents([System.UriComponents]::SchemeAndServer, [System.UriFormat]::UriEscaped)
    } catch {
        return $null
    }
}

function Test-TokenBearingStartupUrl {
    <# .SYNOPSIS True when the in-memory startup URL carries a token query parameter. #>
    param([AllowNull()][string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    try {
        $query = ([uri]$Url).Query
    } catch {
        return $false
    }
    return [regex]::IsMatch($query, '(?:^\?|&)token=', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Get-AutoUpgradeStartupLogCursor {
    <#
    .SYNOPSIS  Snapshot log lengths and leading bytes before a boot.
    .DESCRIPTION  The cursor is in-memory only. A leading-byte hash distinguishes a rotated
                  file from an append, without reading or retaining the historical body.
    #>
    param([Parameter(Mandatory = $true)][string]$DshHome)
    $result = [System.Collections.Generic.List[object]]::new()
    $logDir = Join-Path $DshHome 'logs'
    if (-not (Test-Path -LiteralPath $logDir -PathType Container)) { return @() }
    $files = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($file in $files) {
        $prefixLength = 0
        $prefixHash = $null
        try {
            $prefixLength = [int][Math]::Min(64L, [long]$file.Length)
            $stream = [System.IO.File]::Open($file.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                if ($prefixLength -gt 0) {
                    $buffer = [byte[]]::new($prefixLength)
                    $read = 0
                    while ($read -lt $prefixLength) {
                        $count = $stream.Read($buffer, $read, $prefixLength - $read)
                        if ($count -le 0) { break }
                        $read += $count
                    }
                    if ($read -ne $prefixLength) { $prefixLength = -1; $prefixHash = $null }
                    else { $prefixHash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($buffer)) }
                }
            } finally {
                $stream.Dispose()
            }
        } catch {
            $prefixLength = -1
            $prefixHash = $null
        }
        $result.Add([pscustomobject]@{
                file          = [System.IO.Path]::GetFileName($file.Name)
                length        = [long]$file.Length
                prefixLength  = $prefixLength
                prefixSha256  = $prefixHash
            })
    }
    return @($result)
}

function Test-AutoUpgradeStartupLogPrefix {
    <# .SYNOPSIS True only when the current file still starts with the cursor's bytes. #>
    param([Parameter(Mandatory = $true)]$File, [Parameter(Mandatory = $true)]$Cursor)
    if ([int]$Cursor.prefixLength -lt 0) { return $false }
    if ([long]$File.Length -lt [long]$Cursor.length) { return $false }
    $prefixLength = [int]$Cursor.prefixLength
    if ($prefixLength -eq 0) { return $true }
    try {
        $stream = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $buffer = [byte[]]::new($prefixLength)
            $read = 0
            while ($read -lt $prefixLength) {
                $count = $stream.Read($buffer, $read, $prefixLength - $read)
                if ($count -le 0) { break }
                $read += $count
            }
            if ($read -ne $prefixLength) { return $false }
            $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($buffer))
            return [string]::Equals($hash, [string]$Cursor.prefixSha256, [System.StringComparison]::OrdinalIgnoreCase)
        } finally {
            $stream.Dispose()
        }
    } catch {
        return $false
    }
}

function Get-AutoUpgradeStartupLogEvidence {
    <#
    .SYNOPSIS  Summarize only the startup-log bytes written by this boot.
    .DESCRIPTION  Only basename, classification and counters leave this function. A cursor
                  captured before boot makes historical failures and warnings invisible; new,
                  truncated and rotated files are read from byte zero so current evidence is
                  never skipped. Warning lines are non-fatal; a startup failure fails the gate.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [AllowNull()][object[]]$Cursor = @()
    )
    $result = [System.Collections.Generic.List[object]]::new()
    $baseline = @{}
    foreach ($entry in @($Cursor)) {
        if ($null -ne $entry -and -not [string]::IsNullOrWhiteSpace([string]$entry.file)) {
            $baseline[[string]$entry.file] = $entry
        }
    }
    $logDir = Join-Path $DshHome 'logs'
    if (-not (Test-Path -LiteralPath $logDir -PathType Container)) { return @() }
    $files = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($file in $files) {
        $name = [System.IO.Path]::GetFileName($file.Name)
        $start = 0L
        $cursorEntry = $baseline[$name]
        if ($null -ne $cursorEntry -and (Test-AutoUpgradeStartupLogPrefix -File $file -Cursor $cursorEntry)) {
            $start = [long]$cursorEntry.length
        }
        if ($start -ge [long]$file.Length) { continue }
        $warnings = 0
        $failures = 0
        try {
            $stream = [System.IO.File]::Open($file.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $null = $stream.Seek($start, [System.IO.SeekOrigin]::Begin)
                $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8, $true, 4096, $true)
                try {
                    while ($null -ne ($line = $reader.ReadLine())) {
                        $text = [string]$line
                        if ($text -match '(?i)\b(startup failed|fatal load failure)\b') {
                            $failures++
                        } elseif ($text -match '(?i)\b(startup warning|did not activate|warning:)\b') {
                            $warnings++
                        }
                    }
                } finally {
                    $reader.Dispose()
                }
            } finally {
                if ($null -ne $stream) { $stream.Dispose() }
            }
        } catch {
            continue
        }
        $status = if ($failures -gt 0) { 'failed' } elseif ($warnings -gt 0) { 'warning' } else { 'info' }
        $result.Add([pscustomobject]@{
                file         = $name
                status       = $status
                warningCount = $warnings
                failureCount = $failures
            })
    }
    return @($result)
}

function Invoke-BootGate {
    <#
    .SYNOPSIS  Boot an isolated profile on port 0, settle, probe it, inspect fatal logs, kill the tree.
    .DESCRIPTION  The full token URL is used only in memory for the HTTP probe; the evidence URL
                  is reduced to scheme/host/port. All waiting uses one monotonic deadline and a
                  bounded cleanup budget.
    #>
    param(
        [string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [int]$TimeoutMs = 60000,
        [int]$ProbeTimeoutSeconds = 10,
        [ValidateRange(0, 120)][int]$SettleSeconds = 15,
        [int]$CleanupBudgetMs = 2000,
        [AllowEmptyCollection()][string[]]$PatchPaths = @(),
        [switch]$HostProbe,
        [string]$SandboxRoot,
        [switch]$RequireDaemonIsolation
    )
    $report = New-GateReport -Gate 'start'
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $managed = $null
    $stoppedAndDrained = $false
    $sandbox = $null
    $externalBefore = $null
    try {
        try {
            $resolvedPatches = @(Resolve-GatePatchPaths -PatchPaths $PatchPaths)
        } catch {
            $report.error = $_.Exception.Message
            return $report
        }
        try {
            $exe = Resolve-DshCommand -DshCommand $DshCommand
            $report.hostExecutable = $exe
        } catch {
            $report.error = $_.Exception.Message
            return $report
        }

        # Daemon plugins keep their instance registry outside the profile. A candidate boot
        # that can reach it may rotate the production instance (the billion-context incident:
        # the candidate's native attach shut the running proxy down). Verification hosts are
        # therefore sandboxed; the production handover is the commit-time restart, not a gate.
        $profilePath = Join-Path (Join-Path $DshHome 'profiles') $Profile
        $daemonBundles = @(Test-AutoUpgradeProfileDaemonBundles -ProfilePath $profilePath)
        if ($daemonBundles.Count -gt 0 -and [string]::IsNullOrWhiteSpace($SandboxRoot) -and $RequireDaemonIsolation) {
            $report.reasonCode = 'DAEMON_ISOLATION_UNPROVEN'
            $report.error = "DAEMON_ISOLATION_UNPROVEN: profile '$Profile' declares daemon bundle(s) $($daemonBundles -join ', ') but the gate was not given a sandbox"
            return $report
        }
        if (-not [string]::IsNullOrWhiteSpace($SandboxRoot)) {
            $sandbox = New-AutoUpgradeHostSandbox -Root $SandboxRoot -Name ('boot-' + (Get-Date).ToString('HHmmssfff') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $report.sandbox = [ordered]@{
                name          = [string]$sandbox.name
                root          = [string]$sandbox.root
                daemonBundles = @($daemonBundles)
            }
        }
        if ($null -ne $sandbox -or $daemonBundles.Count -gt 0) {
            $externalBefore = Get-AutoUpgradeExternalStateSnapshot
        }

        $arguments = @('--profile', $Profile)
        foreach ($patchPath in $resolvedPatches) { $arguments += @('--patch', $patchPath) }
        $arguments += @('--port', '0', '--no-open')
        # Snapshot before the side effect. Historical log lines must never decide this boot.
        $logCursor = @(Get-AutoUpgradeStartupLogCursor -DshHome $DshHome)
        $environment = @{ DSH_HOME = $DshHome; DSH_TELEMETRY_DISABLED = '1' }
        if ($null -ne $sandbox) {
            foreach ($key in @($sandbox.environment.Keys)) {
                $environment[[string]$key] = [string]$sandbox.environment[$key]
            }
        }
        try {
            $managed = Start-ManagedProcess -FilePath $exe -Arguments $arguments `
                -Environment $environment -CaptureMode 'boot'
        } catch {
            $report.error = "boot process could not start: $($_.Exception.Message)"
            return $report
        }

        $fullUrl = $null
        while ($watch.ElapsedMilliseconds -lt $TimeoutMs) {
            $null = Receive-ManagedStreams -Managed $managed
            $fullUrl = [string]$managed.State.Url
            if (-not [string]::IsNullOrWhiteSpace($fullUrl)) { break }
            if ($managed.Process.HasExited) { break }
            Start-Sleep -Milliseconds 25
        }
        if ([string]::IsNullOrWhiteSpace($fullUrl)) {
            $report.timedOut = -not $managed.Process.HasExited
            $report.error = if ($managed.Process.HasExited) { 'boot exited before printing a server URL' } else { "boot did not print a server URL within $TimeoutMs ms" }
            return $report
        }
        $report.url = ConvertTo-GateEvidenceUrl -Url $fullUrl
        $startupHasToken = Test-TokenBearingStartupUrl -Url $fullUrl

        $remainingMs = [int][Math]::Max(0, ($TimeoutMs - $watch.ElapsedMilliseconds))
        if ($remainingMs -le 0) {
            $report.timedOut = $true
            $report.error = "boot budget of $TimeoutMs ms was exhausted before the HTTP probe"
            return $report
        }
        $probeSeconds = [Math]::Max(1, [Math]::Min($ProbeTimeoutSeconds, [int][Math]::Ceiling($remainingMs / 1000.0)))
        try {
            $resp = Invoke-WebRequest -Uri $fullUrl -SkipHttpErrorCheck -TimeoutSec $probeSeconds
            $report.status = [int]$resp.StatusCode
            $report.marker = ($resp.Content -match '__DSH_BOOT__')
        } catch {
            $report.timedOut = $watch.ElapsedMilliseconds -ge $TimeoutMs
            $safeProbeError = ConvertTo-AutoUpgradeSafeText -Text $_.Exception.Message -DshHome $DshHome
            $report.error = if ($report.timedOut) { "boot budget of $TimeoutMs ms was exhausted during the HTTP probe" } else { "probe failed: $safeProbeError" }
            return $report
        }
        if ($report.status -ne 200 -and $report.status -ne 401) {
            $report.error = "probe returned HTTP $($report.status)"
            return $report
        }
        if ($report.status -eq 401 -and $startupHasToken) {
            # A token-bearing startup URL proves the host expected an authenticated request.
            # Treating its 401 as "alive" would bless a broken authentication path as health.
            $report.error = 'probe returned HTTP 401 for a token-bearing startup URL'
            return $report
        }
        if ($watch.ElapsedMilliseconds -ge $TimeoutMs) {
            $report.timedOut = $true
            $report.error = "boot budget of $TimeoutMs ms was exhausted during the HTTP probe"
            return $report
        }

        # A loader can fail after the HTTP surface is already serving. Keep draining while
        # the tree settles; the same monotonic budget covers URL discovery, probe and settle.
        $settleUntilMs = [Math]::Min([long]$TimeoutMs, [long]($watch.ElapsedMilliseconds + ($SettleSeconds * 1000)))
        while ($watch.ElapsedMilliseconds -lt $settleUntilMs) {
            if ($managed.Process.HasExited) {
                $report.error = 'boot exited during the settle window'
                return $report
            }
            $null = Receive-ManagedStreams -Managed $managed
            Start-Sleep -Milliseconds 25
        }
        if ($watch.ElapsedMilliseconds -ge $TimeoutMs -and ($SettleSeconds * 1000) -gt 0) {
            $report.timedOut = $true
            $report.error = "boot budget of $TimeoutMs ms was exhausted during the settle window"
            return $report
        }

        # SettleSeconds=0 still needs one bounded liveness window for late exits. This window
        # also drains output, so a continuously writing host cannot extend it indefinitely.
        # 500 ms is deliberately generous: a host that exits shortly after its probe must be
        # reported as unhealthy even on a loaded machine, where process teardown can take a
        # few hundred milliseconds.
        if ($SettleSeconds -eq 0) {
            $lateUntil = [Math]::Min([long]$TimeoutMs, [long]($watch.ElapsedMilliseconds + 500))
            while ($watch.ElapsedMilliseconds -lt $lateUntil -and -not $managed.Process.HasExited) {
                $null = Receive-ManagedStreams -Managed $managed
                Start-Sleep -Milliseconds 20
            }
        }
        if ($managed.Process.HasExited) {
            $report.error = 'boot exited before its evidence could settle'
            return $report
        }

        if ($null -ne $sandbox -and $daemonBundles.Count -gt 0) {
            # A sandboxed daemon that fails fast leaves a healthy web host behind. Requiring a
            # live instance inside the sandbox proves the candidate daemon actually runs there.
            $healthBudget = [int][Math]::Max(1000, [Math]::Min(5000, ($TimeoutMs - $watch.ElapsedMilliseconds)))
            $daemonHealth = Wait-AutoUpgradeSandboxDaemonHealth -StateRoot ([string]$sandbox.paths.state) `
                -BundleNames @($daemonBundles) -TimeoutMs $healthBudget
            $report.daemonHealth = $daemonHealth
            if (-not $daemonHealth.ok) {
                $report.reasonCode = 'DAEMON_NOT_HEALTHY'
                $report.error = "sandboxed daemon did not become healthy: $($daemonHealth.reason)"
                return $report
            }
        }

        if ($HostProbe) {
            # The token URL is the only handle to the live peer. Attach to the same process
            # before cleanup so inventory describes the candidate that actually booted.
            $probeAllowanceMs = [int][Math]::Max(1, ($TimeoutMs - $watch.ElapsedMilliseconds))
            $probe = Invoke-AutoUpgradeHostRpcProbe -Url $fullUrl `
                -TimeoutSeconds ([Math]::Max(1, [Math]::Min($ProbeTimeoutSeconds, [int][Math]::Ceiling($probeAllowanceMs / 1000.0))))
            $report.hostProbe = $probe
            if (-not [bool]$probe.ok) {
                $report.error = "host RPC probe failed: $($probe.error)"
                return $report
            }
            if ($watch.ElapsedMilliseconds -ge $TimeoutMs) {
                $report.timedOut = $true
                $report.error = "boot budget of $TimeoutMs ms was exhausted during the host RPC probe"
                return $report
            }
        }

        Stop-ManagedProcess -Managed $managed
        $drained = Complete-ManagedCapture -Managed $managed -BudgetMs $CleanupBudgetMs
        $stoppedAndDrained = $true
        $state = $managed.State
        $report.stdoutTail = Get-TailLines -Text ([string]$state.StdoutTail) -Count 5
        $report.stderrTail = Get-TailLines -Text ([string]$state.StderrTail) -Count 5
        if (-not $drained) {
            $report.timedOut = $true
            $report.error = 'boot output did not close within the cleanup budget'
            return $report
        }
        if ($state.CaptureError) {
            $report.error = "boot capture failed: $($state.CaptureError)"
            return $report
        }
        $report.startupLogs = @(Get-AutoUpgradeStartupLogEvidence -DshHome $DshHome -Cursor $logCursor)
        $startupFailures = @($report.startupLogs | Where-Object { [int]$_.failureCount -gt 0 })
        if ($startupFailures.Count -gt 0) {
            $report.error = 'host startup log recorded a failure'
            $report.reasonCode = 'STARTUP_FAILED'
            return $report
        } else {
            $startupWarnings = @($report.startupLogs | Where-Object { [int]$_.warningCount -gt 0 })
            if ($startupWarnings.Count -gt 0) { $report.degraded = $true }
        }
        if ($state.Fatal) {
            # Preserve the historical `fatal activation log:` prefix while replacing the bare
            # phrase with the entries, packages and refusal classes the host actually printed.
            $activation = ConvertFrom-AutoUpgradeActivationLog -Lines @($state.ActivationLines)
            $report.failingEntries = @($activation.failures | ForEach-Object {
                    [pscustomobject]@{
                        entry        = [string]$_.entry
                        package      = [string]$_.package
                        level        = [string]$_.level
                        refusalClass = [string]$_.refusalClass
                        message      = ConvertTo-AutoUpgradeSafeText -Text ([string]$_.message) -DshHome $DshHome
                    }
                })
            $report.refusalClass = $activation.refusalClass
            $report.activationDiagnostics = @($state.ActivationLines | Select-Object -First 12 | ForEach-Object {
                    ConvertTo-AutoUpgradeSafeText -Text (ConvertTo-AutoUpgradeActivationText -Line $_) -DshHome $DshHome
                })
            $countText = if ($activation.entriesNotActivated -gt 0) { " ($($activation.entriesNotActivated) entry)" } else { '' }
            $detailText = if ($report.failingEntries.Count -gt 0) {
                '; ' + (@($report.failingEntries | ForEach-Object { "$($_.entry) ($($_.package)) $($_.refusalClass): $($_.message)" }) -join ' | ')
            } else { '' }
            $report.error = "fatal activation log: $($state.Fatal)$countText$detailText"
            if ($report.failingEntries.Count -gt 0) { $report.reasonCode = [string]$activation.reasonCode }
            return $report
        }
        if ($report.status -eq 200 -and -not $report.marker) {
            $report.error = 'HTTP 200 without the __DSH_BOOT__ marker'
            return $report
        }
        $report.ok = $true
        return $report
    } finally {
        if ($null -ne $managed) {
            if (-not $stoppedAndDrained) {
                $null = Close-ManagedProcess -Managed $managed -CleanupBudgetMs $CleanupBudgetMs
            } elseif (-not [bool]$managed.Closed) {
                $null = Close-ManagedProcess -Managed $managed -CleanupBudgetMs 0
            }
            $state = $managed.State
            if ([string]::IsNullOrEmpty($report.stdoutTail)) { $report.stdoutTail = Get-TailLines -Text ([string]$state.StdoutTail) -Count 5 }
            if ([string]::IsNullOrEmpty($report.stderrTail)) { $report.stderrTail = Get-TailLines -Text ([string]$state.StderrTail) -Count 5 }
        }
        if ($null -ne $externalBefore) {
            # The candidate is stopped at this point; any rotation artifact that moved while it
            # ran belongs to the candidate, because the verification environment was sandboxed.
            try {
                $externalAfter = Get-AutoUpgradeExternalStateSnapshot
                $comparison = Compare-AutoUpgradeExternalState -Before $externalBefore -After $externalAfter
                $report.externalState = $comparison
                if ([bool]$comparison.changed) {
                    $report.ok = $false
                    $report.reasonCode = 'EXTERNAL_STATE_TOUCHED'
                    $report.error = 'verification host changed production daemon state: ' + (@($comparison.changes | ForEach-Object { [string]$_.path }) -join ', ')
                }
            } catch {
                $report.ok = $false
                $report.reasonCode = 'EXTERNAL_STATE_UNVERIFIED'
                $report.error = "production daemon state could not be compared: $($_.Exception.Message)"
            }
        }
        $report.durationMs = [int]$watch.ElapsedMilliseconds
    }
}

Export-ModuleMember -Function @('New-AutoUpgradeGateReport', 'ConvertTo-GateEvidence', 'ConvertFrom-AutoUpgradeActivationLog', 'Resolve-AutoUpgradeRefusalClass', 'Resolve-DshCommand', 'Invoke-ProcessWithTimeout', 'Invoke-DumpGate', 'Invoke-BootGate', 'Get-AutoUpgradeConfigText')
