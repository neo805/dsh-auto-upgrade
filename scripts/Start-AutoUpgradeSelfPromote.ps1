#requires -Version 7.0
<#
.SYNOPSIS
    Promote a verified plugin transaction to live and restart the Web host, silently.
.DESCRIPTION
    This is the agent-facing counterpart of the human restart script. A model driving an upgrade
    cannot click a menu and must not invent its own promote helper: the last real run worked only
    because the model wrote one ad hoc, killing whatever owned the port. Here the whole chain is
    fixed and inspectable:

      1. preflight  - the record must be `verified`, the profile must match, and the listener on
                      the port must be this profile's own DSH web host (a foreign process is a
                      refusal, never a guess)
      2. detach     - the worker starts with CREATE_NO_WINDOW, so stopping the host cannot take
                      the worker down with it and nothing appears on screen
      3. stop host  - taskkill /T /F on the exact pid, then wait for the port to be released
      4. switch     - Invoke-AutoUpgradeSwitch.ps1 -Confirm -Postcheck (two renames + evidence)
      5. commit     - only when the postcheck attestation is `passed`
      6. restart    - Start-AutoUpgradeWebHost.ps1 (one hidden console, no Start-Process, no
                      cmd /c start, no browser window)

    The worker appends to `promote.log` and writes `promote-result.json`; the parent prints a JSON
    line immediately (or the final result with -Wait). Exit codes: 0 ok, 2 promotion failed,
    3 preflight refusal, 4 the worker did not finish in time.
.PARAMETER DshHome
    Harness home that owns `auto-upgrade\tx\<TxnId>.json`.
.PARAMETER TxnId
    The transaction to promote.
.PARAMETER Profile
    Profile the transaction belongs to.
.PARAMETER Port
    Loopback port the Web host listens on.
.PARAMETER StartDelaySeconds
    Let the caller answer the last message before the host disappears.
.PARAMETER TimeoutSeconds
    How long -Wait waits for the worker result.
.PARAMETER Wait
    Block until the worker finishes, then print its result and exit with the matching code.
.PARAMETER Worker
    Internal: run the chain in this process (the parent starts a detached worker with this flag).
.PARAMETER OutputPath
    Also write the emitted JSON here.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [Parameter(Mandatory = $true)][string]$TxnId,
    [string]$Profile = 'web',
    [int]$Port = 3080,
    [int]$StartDelaySeconds = 0,
    [int]$TimeoutSeconds = 300,
    [switch]$Wait,
    [switch]$Worker,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$moduleRoot = Join-Path $PSScriptRoot 'lib'
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.SelfPromote.psm1') -Force

function Get-PromoteHome {
    param([string]$Value)
    if (-not [string]::IsNullOrWhiteSpace($Value)) { return [System.IO.Path]::GetFullPath($Value) }
    if (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) { return [System.IO.Path]::GetFullPath($env:DSH_HOME) }
    return [System.IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.dsh'))
}

function Write-PromoteResult {
    param([System.Collections.IDictionary]$Result, [string]$Path)
    $json = ConvertTo-Json -Compress -Depth 8 -InputObject $Result
    if (-not [string]::IsNullOrWhiteSpace($Path)) { Set-Content -LiteralPath $Path -Value $json -Encoding utf8 }
    Write-Output $json
}

function Read-SwitchJson {
    param([object]$Raw, [int]$ExitCode)
    $text = ($Raw | Out-String).Trim()
    $line = $text -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1
    $json = $null
    if ($null -ne $line) { try { $json = $line | ConvertFrom-Json -AsHashtable } catch { $json = $null } }
    return [pscustomobject]@{ exitCode = $ExitCode; json = $json; text = $text }
}

$homePath = Get-PromoteHome -Value $DshHome
$resultPath = Join-Path $homePath "auto-upgrade\promote-$TxnId.json"
$logPath = Join-Path $homePath "auto-upgrade\promote-$TxnId.log"

if (-not $Worker) {
    $record = Get-AutoUpgradeSelfPromoteRecord -DshHome $homePath -TxnId $TxnId
    $owner = Get-AutoUpgradePortOwner -Port $Port -Profile $Profile
    $restartScript = Join-Path $PSScriptRoot 'Start-AutoUpgradeWebHost.ps1'
    $problems = @(Test-AutoUpgradeSelfPromotion -Record $record -PortOwner $owner -Profile $Profile -RestartScript $restartScript)
    if ($problems.Count -gt 0) {
        $code = ([string]$problems[0] -split ':')[0]
        $refusal = [ordered]@{
            ok = $false; stage = 'preflight'; code = $code; problems = $problems
            txnId = $TxnId; profile = $Profile; port = $Port
            portOwner = [ordered]@{ state = $owner.state; pid = $owner.pid; profile = $owner.profile }
        }
        Write-PromoteResult -Result $refusal -Path $OutputPath
        exit 3
    }

    foreach ($stale in @($resultPath, $logPath)) {
        if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Force -ErrorAction SilentlyContinue }
    }
    $workerArgs = @(
        '-NoProfile', '-File', ('"' + $PSCommandPath + '"'),
        '-Worker', '-DshHome', ('"' + $homePath + '"'), '-TxnId', $TxnId,
        '-Profile', $Profile, '-Port', [string]$Port, '-StartDelaySeconds', [string]$StartDelaySeconds
    ) -join ' '
    # Use the interpreter that is running this script, not whatever `pwsh` PATH resolves to.
    $pwshPath = (Get-Process -Id $PID).Path
    $commandLine = '"{0}" {1}' -f $pwshPath, $workerArgs
    $workerPid = Start-AutoUpgradeDetachedProcess -CommandLine $commandLine -WorkingDirectory $PSScriptRoot -Breakaway
    if ($workerPid -eq -1) {
        $workerPid = Start-AutoUpgradeDetachedProcess -CommandLine $commandLine -WorkingDirectory $PSScriptRoot
    }

    $detached = [ordered]@{
        ok = $true; stage = 'detached'; code = 'worker-detached'
        txnId = $TxnId; profile = $Profile; port = $Port; workerPid = $workerPid
        stoppedPid = [int]$owner.pid; result = $resultPath; log = $logPath
        note = 'the host restart runs in the detached worker; this page goes away with the host'
    }
    if (-not $Wait) {
        Write-PromoteResult -Result $detached -Path $OutputPath
        exit 0
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $resultPath -PathType Leaf) {
            $final = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json -AsHashtable
            Write-PromoteResult -Result $final -Path $OutputPath
            if ([bool]$final.ok) { exit 0 }
            exit 2
        }
        Start-Sleep -Milliseconds 500
    }
    $detached.stage = 'timeout'
    $detached.code = 'worker-timeout'
    Write-PromoteResult -Result $detached -Path $OutputPath
    exit 4
}

# ---- worker: runs detached, survives the host it stops -------------------
$pwshPath = (Get-Process -Id $PID).Path
$summary = [ordered]@{
    ok = $false; stage = 'start'; code = $null; txnId = $TxnId; profile = $Profile; port = $Port
    stoppedPid = 0; portFree = $false; switchExit = $null; switchPhase = $null; attestation = $null
    commitExit = $null; commitPhase = $null; hostPid = $null; hostUrl = $null; waitedMs = 0; error = $null
}
$started = [DateTime]::UtcNow
function Write-PromoteLog {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date).ToString('o'), $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding utf8
}

function Test-PortFree {
    param([int]$LocalPort)
    $probe = Get-AutoUpgradePortOwner -Port $LocalPort -Profile $Profile
    return ($probe.state -eq 'none')
}

try {
    Write-PromoteLog "worker start: txn=$TxnId profile=$Profile port=$Port delay=${StartDelaySeconds}s"
    if ($StartDelaySeconds -gt 0) { Start-Sleep -Seconds $StartDelaySeconds }

    # ---- stop the host ------------------------------------------------
    $summary.stage = 'stop-host'
    $owner = Get-AutoUpgradePortOwner -Port $Port -Profile $Profile
    Write-PromoteLog "port $Port owner state=$($owner.state) pid=$($owner.pid)"
    if ($owner.state -eq 'foreign') {
        throw "foreign-port-owner: pid $($owner.pid) is not this profile's DSH web host"
    }
    if ($owner.state -eq 'running') {
        $summary.stoppedPid = [int]$owner.pid
        & taskkill.exe /PID ([string]$owner.pid) /T /F 2>&1 | ForEach-Object { Write-PromoteLog "  taskkill: $_" }
    }
    $freeDeadline = [DateTime]::UtcNow.AddSeconds(30)
    while ([DateTime]::UtcNow -lt $freeDeadline) {
        if (Test-PortFree -LocalPort $Port) { break }
        Start-Sleep -Milliseconds 300
    }
    $summary.portFree = Test-PortFree -LocalPort $Port
    Write-PromoteLog "port $Port free=$($summary.portFree)"
    if (-not $summary.portFree) { throw "port $Port is still bound after 30s; refusing to switch" }

    # ---- switch + postcheck -------------------------------------------
    $summary.stage = 'switch'
    $switchScript = Join-Path $PSScriptRoot 'Invoke-AutoUpgradeSwitch.ps1'
    $rawSwitch = & $pwshPath -NoProfile -File $switchScript -DshHome $homePath -TxnId $TxnId -Confirm -Postcheck 2>&1
    $switch = Read-SwitchJson -Raw $rawSwitch -ExitCode $LASTEXITCODE
    $summary.switchExit = $switch.exitCode
    foreach ($chunk in ($rawSwitch | ForEach-Object { [string]$_ })) { if (-not [string]::IsNullOrWhiteSpace($chunk)) { Write-PromoteLog "  switch: $chunk" } }
    if ($null -ne $switch.json) {
        $summary.switchPhase = [string]$switch.json.phase
        if ($null -ne $switch.json.attestation) { $summary.attestation = [string]$switch.json.attestation.status }
    }
    $gateOk = ($switch.exitCode -eq 0) -and ($null -ne $switch.json) -and
              ([bool]$switch.json.ok) -and ($summary.switchPhase -eq 'promoted') -and
              ($summary.attestation -eq 'passed')
    Write-PromoteLog "switch ok=$gateOk phase=$($summary.switchPhase) attestation=$($summary.attestation)"
    if (-not $gateOk) { throw "switch-postcheck did not pass (exit=$($switch.exitCode) phase=$($summary.switchPhase) attestation=$($summary.attestation))" }

    # ---- commit -------------------------------------------------------
    $summary.stage = 'commit'
    $rawCommit = & $pwshPath -NoProfile -File $switchScript -DshHome $homePath -TxnId $TxnId -Commit 2>&1
    $commit = Read-SwitchJson -Raw $rawCommit -ExitCode $LASTEXITCODE
    $summary.commitExit = $commit.exitCode
    foreach ($chunk in ($rawCommit | ForEach-Object { [string]$_ })) { if (-not [string]::IsNullOrWhiteSpace($chunk)) { Write-PromoteLog "  commit: $chunk" } }
    if ($null -ne $commit.json) { $summary.commitPhase = [string]$commit.json.phase }
    Write-PromoteLog "commit exit=$($commit.exitCode) phase=$($summary.commitPhase)"
    if (-not (($commit.exitCode -eq 0) -and ($null -ne $commit.json) -and [bool]$commit.json.ok)) {
        throw "commit failed (exit=$($commit.exitCode) phase=$($summary.commitPhase))"
    }
    $summary.stage = 'restart'
}
catch {
    $summary.error = $_.Exception.Message
    $summary.code = ([string]$summary.error -split ':')[0]
    Write-PromoteLog "ERROR at stage $($summary.stage): $($summary.error)"
}
finally {
    # ---- restart, always: a stopped host must come back ---------------
    try {
        Write-PromoteLog "restart on port $Port"
        $launcher = Join-Path $PSScriptRoot 'Start-AutoUpgradeWebHost.ps1'
        $rawHost = & $pwshPath -NoProfile -File $launcher -DshHome $homePath -Profile $Profile -Port $Port -TimeoutSeconds 150 2>&1
        $hostRun = Read-SwitchJson -Raw $rawHost -ExitCode $LASTEXITCODE
        foreach ($chunk in ($rawHost | ForEach-Object { [string]$_ })) { if (-not [string]::IsNullOrWhiteSpace($chunk)) { Write-PromoteLog "  restart: $chunk" } }
        if ($null -ne $hostRun.json) {
            $summary.hostPid = $hostRun.json.pid
            $summary.hostUrl = $hostRun.json.url
        }
        if ($hostRun.exitCode -ne 0) { Write-PromoteLog "restart exit=$($hostRun.exitCode) (host may still be starting)" }
    }
    catch {
        Write-PromoteLog "restart threw: $($_.Exception.Message)"
        if ([string]::IsNullOrWhiteSpace([string]$summary.error)) { $summary.error = "restart: $($_.Exception.Message)"; $summary.code = 'restart-failed' }
    }
    $summary.ok = ($summary.commitPhase -eq 'committed') -and ($null -ne $summary.hostPid) -and ([string]::IsNullOrWhiteSpace([string]$summary.error))
    if ($summary.ok) { $summary.code = 'promoted' }
    elseif ([string]::IsNullOrWhiteSpace([string]$summary.code)) { $summary.code = 'promotion-failed' }
    $summary.waitedMs = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
    $summary.stage = if ($summary.ok) { 'done' } else { $summary.stage }
    Write-PromoteLog "worker done: ok=$($summary.ok) code=$($summary.code)"
    Write-PromoteResult -Result $summary -Path $resultPath | Out-Null
}
if ($summary.ok) { exit 0 }
exit 2