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
    }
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

function Invoke-ProcessWithTimeout {
    <#
    .SYNOPSIS  Run a command with output redirected to temp files; kill the tree on timeout.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 30000,
        [hashtable]$Environment = @{},
        [string]$WorkingDirectory
    )

    $stdout = [System.IO.Path]::GetTempFileName()
    $stderr = [System.IO.Path]::GetTempFileName()
    $saved = @{}
    foreach ($key in $Environment.Keys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, [string]$Environment[$key])
    }
    $started = Get-Date
    $proc = $null
    try {
        $startArgs = @{
            FilePath               = $FilePath
            ArgumentList           = $Arguments
            RedirectStandardOutput = $stdout
            RedirectStandardError  = $stderr
            PassThru               = $true
            WindowStyle            = 'Hidden'
            ErrorAction            = 'Stop'
        }
        if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
            $startArgs.WorkingDirectory = $WorkingDirectory
        }
        $proc = Start-Process @startArgs
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill($true) } catch { }
            $null = $proc.WaitForExit(5000)
            return [pscustomobject]@{ exitCode = $null; timedOut = $true; stdout = (Get-Content $stdout -Raw -ErrorAction SilentlyContinue); stderr = (Get-Content $stderr -Raw -ErrorAction SilentlyContinue); durationMs = [int]((Get-Date) - $started).TotalMilliseconds }
        }
        return [pscustomobject]@{
            exitCode   = $proc.ExitCode
            timedOut   = $false
            stdout     = (Get-Content $stdout -Raw -ErrorAction SilentlyContinue)
            stderr     = (Get-Content $stderr -Raw -ErrorAction SilentlyContinue)
            durationMs = [int]((Get-Date) - $started).TotalMilliseconds
        }
    } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
        Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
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
    } catch {
        $report.error = $_.Exception.Message
        $report.note = $report.error
        return $report
    }
    try {
        $run = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--profile', $Profile, '--dump-default-config') `
            -TimeoutMs $TimeoutMs -Environment @{ DSH_HOME = $DshHome }
    } catch {
        $report.error = "dump gate could not start: $($_.Exception.Message)"
        $report.note = $report.error
        return $report
    }
    $report.durationMs = $run.durationMs
    $report.exitCode = $run.exitCode
    $report.timedOut = [bool]$run.timedOut
    $report.stderrTail = if ($run.stderr) { ($run.stderr -split "`n" | Select-Object -Last 5) -join "`n" } else { '' }
    if ($run.timedOut) { $report.error = "dump gate timed out after $TimeoutMs ms"; return $report }
    if ($null -ne $run.stdout -or $null -ne $run.stderr) {
        # Warnings may land on either stream depending on the loader's logging path.
        $combined = [string]$run.stdout + "`n" + [string]$run.stderr
        $report.warnings = [regex]::Matches($combined, 'patch:\s*entry\s+\S+\s+not found').Count
    }
    if ($run.exitCode -ne 0) {
        $first = if ($run.stderr) { ($run.stderr -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1) } else { $null }
        $report.error = "dump gate exited with $($run.exitCode)"
        if ($first) { $report.note = $first.Trim() }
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
    $stdout = [System.IO.Path]::GetTempFileName()
    $stderr = [System.IO.Path]::GetTempFileName()
    $previousHome = $env:DSH_HOME
    $previousTelemetry = $env:DSH_TELEMETRY_DISABLED
    $started = Get-Date
    $proc = $null
    try {
        try {
            $exe = Resolve-DshCommand -DshCommand $DshCommand
        } catch {
            $report.error = $_.Exception.Message
            return $report
        }
        $env:DSH_HOME = $DshHome
        $env:DSH_TELEMETRY_DISABLED = '1'
        try {
            $proc = Start-Process -FilePath $exe -ArgumentList @('--profile', $Profile, '--port', '0', '--no-open') `
                -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru -WindowStyle Hidden -ErrorAction Stop
        } catch {
            $report.error = "boot process could not start: $($_.Exception.Message)"
            return $report
        }

        $url = $null
        $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 250
            if (Test-Path -LiteralPath $stdout) {
                $text = Get-Content -LiteralPath $stdout -Raw -ErrorAction SilentlyContinue
                if ($text -match 'dsh web:\s*(http://127\.0\.0\.1:\d+)') { $url = $Matches[1]; break }
            }
            if ($proc.HasExited) { break }
        }
        if ($null -eq $url) {
            $report.timedOut = -not $proc.HasExited
            $report.error = if ($proc.HasExited) { 'boot exited before printing a server URL' } else { "boot did not print a server URL within $TimeoutMs ms" }
            return $report
        }
        $report.url = $url

        try {
            $resp = Invoke-WebRequest -Uri $url -SkipHttpErrorCheck -TimeoutSec $ProbeTimeoutSeconds
            $report.status = [int]$resp.StatusCode
            $report.marker = ($resp.Content -match '__DSH_BOOT__')
        } catch {
            $report.error = "probe failed: $($_.Exception.Message)"
            return $report
        }
        if ($report.status -ne 200 -and $report.status -ne 401) {
            $report.error = "probe returned HTTP $($report.status)"
            return $report
        }

        # A loader can fail after the HTTP surface is already serving. Give the tree time
        # to settle, then require both a live process and no fatal activation log.
        if ($SettleSeconds -gt 0) {
            Start-Sleep -Seconds $SettleSeconds
            if ($proc.HasExited) {
                $report.error = 'boot exited during the settle window'
                return $report
            }
        }

        $stdoutText = if (Test-Path -LiteralPath $stdout) { Get-Content -LiteralPath $stdout -Raw -ErrorAction SilentlyContinue } else { '' }
        $stderrText = if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Raw -ErrorAction SilentlyContinue } else { '' }
        $combined = [string]$stdoutText + "`n" + [string]$stderrText
        if ($combined -match '(?im)(fatal load failure|did not activate|fatal error)') {
            $report.error = "fatal activation log: $($Matches[1])"
            return $report
        }
        if ($report.status -eq 200 -and -not $report.marker) {
            $report.error = 'HTTP 200 without the __DSH_BOOT__ marker'
            return $report
        }
        $report.ok = $true
        return $report
    } finally {
        if ($null -ne $proc -and -not $proc.HasExited) {
            try { $proc.Kill($true) } catch { }
            $null = $proc.WaitForExit(5000)
        }
        $report.durationMs = [int]((Get-Date) - $started).TotalMilliseconds
        if (Test-Path -LiteralPath $stdout) {
            $text = Get-Content -LiteralPath $stdout -Raw -ErrorAction SilentlyContinue
            $report.stdoutTail = if ($text) { ($text -split "`n" | Select-Object -Last 5) -join "`n" } else { '' }
        }
        if (Test-Path -LiteralPath $stderr) {
            $text = Get-Content -LiteralPath $stderr -Raw -ErrorAction SilentlyContinue
            $report.stderrTail = if ($text) { ($text -split "`n" | Select-Object -Last 5) -join "`n" } else { '' }
        }
        $env:DSH_HOME = $previousHome
        $env:DSH_TELEMETRY_DISABLED = $previousTelemetry
        Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function @('ConvertTo-GateEvidence', 'Resolve-DshCommand', 'Invoke-ProcessWithTimeout', 'Invoke-DumpGate', 'Invoke-BootGate')
