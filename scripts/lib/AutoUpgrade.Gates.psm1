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
        warnings   = 0
        note       = $null
        url        = $null
        status     = $null
        marker     = $false
        durationMs = 0
        error      = $null
        stderrTail = $null
    }
}

function Resolve-DshCommand {
    param([string]$DshCommand)
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) { return $DshCommand }
    $cmd = Get-Command dsh -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { throw 'dsh command not found; pass -DshCommand explicitly' }
    $source = $cmd.Source
    # Start-Process cannot launch a .ps1 shim ("not a valid Win32 application"); the npm
    # install ships dsh.cmd / dsh.exe next to it, so prefer those.
    if ($source -match '\.ps1$') {
        foreach ($ext in @('.cmd', '.exe', '.bat')) {
            $candidate = [System.IO.Path]::ChangeExtension($source, $ext)
            if (Test-Path -LiteralPath $candidate) { return $candidate }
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
        [hashtable]$Environment = @{}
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
        $proc = Start-Process -FilePath $FilePath -ArgumentList $Arguments `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr `
            -PassThru -WindowStyle Hidden -ErrorAction Stop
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
    $exe = Resolve-DshCommand -DshCommand $DshCommand
    $report = New-GateReport -Gate 'dump-default'
    $run = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--profile', $Profile, '--dump-default-config') `
        -TimeoutMs $TimeoutMs -Environment @{ DSH_HOME = $DshHome }
    $report.durationMs = $run.durationMs
    $report.exitCode = $run.exitCode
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
    .SYNOPSIS  Boot an isolated profile on port 0, probe it, kill the tree.
    #>
    param(
        [string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [int]$TimeoutMs = 60000,
        [int]$ProbeTimeoutSeconds = 10
    )
    $exe = Resolve-DshCommand -DshCommand $DshCommand
    $report = New-GateReport -Gate 'start'
    $stdout = [System.IO.Path]::GetTempFileName()
    $stderr = [System.IO.Path]::GetTempFileName()
    $previousHome = $env:DSH_HOME
    $previousTelemetry = $env:DSH_TELEMETRY_DISABLED
    $started = Get-Date
    $proc = $null
    try {
        $env:DSH_HOME = $DshHome
        $env:DSH_TELEMETRY_DISABLED = '1'
        $proc = Start-Process -FilePath $exe -ArgumentList @('--profile', $Profile, '--port', '0', '--no-open') `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru -WindowStyle Hidden -ErrorAction Stop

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
            $report.error = if ($proc.HasExited) { 'boot exited before printing a server URL' } else { "boot did not print a server URL within $TimeoutMs ms" }
            return $report
        }
        $report.url = $url

        try {
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -SkipHttpErrorCheck -TimeoutSec $ProbeTimeoutSeconds
            $report.status = [int]$resp.StatusCode
            $report.marker = ($resp.Content -match '__DSH_BOOT__')
            $report.ok = ($resp.StatusCode -eq 200 -or $resp.StatusCode -eq 401)
            if (-not $report.ok) { $report.error = "probe returned HTTP $($resp.StatusCode)" }
        } catch {
            $report.error = "probe failed: $($_.Exception.Message)"
        }
        return $report
    } finally {
        if ($null -ne $proc -and -not $proc.HasExited) {
            try { $proc.Kill($true) } catch { }
            $null = $proc.WaitForExit(5000)
        }
        $report.durationMs = [int]((Get-Date) - $started).TotalMilliseconds
        if (Test-Path -LiteralPath $stderr) {
            $text = Get-Content -LiteralPath $stderr -Raw -ErrorAction SilentlyContinue
            $report.stderrTail = if ($text) { ($text -split "`n" | Select-Object -Last 5) -join "`n" } else { '' }
        }
        $env:DSH_HOME = $previousHome
        $env:DSH_TELEMETRY_DISABLED = $previousTelemetry
        Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function @('Invoke-DumpGate', 'Invoke-BootGate')
