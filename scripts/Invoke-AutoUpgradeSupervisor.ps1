# T6-R1 external supervisor entry point.
#
# This launcher exits after detaching the worker. The worker imports
# AutoUpgrade.Supervisor.psm1 and owns queue/<txnId>/job.json. It never accepts
# web tokens/cookies and persists intervention evidence for the next scan.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$QueueRoot,
    [Parameter(Mandatory = $true)][string]$TxnId,
    [string]$WorkerId = ('supervisor-' + [guid]::NewGuid().ToString('n')),
    [string]$Profile = 'web',
    [string]$DshHome,
    [string]$Kind = 'noop',
    [string]$FixtureMode,
    [switch]$Start,
    [switch]$Resume,
    [switch]$Once,
    [switch]$Confirm,
    [switch]$Worker
)

$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot 'lib\AutoUpgrade.Supervisor.psm1'
Import-Module $modulePath -Force

function Invoke-SupervisorWorker {
    param([switch]$SingleStep)

    $null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId $TxnId -Profile $Profile -Kind $Kind -Payload @{ fixtureMode = $FixtureMode }
    $handler = {
        param($Context)
        if ($Kind -eq 'noop' -and $FixtureMode -eq 'heartbeat') {
            return @{ outcome = 'continue'; checkpoint = @{ fixture = 'heartbeat' }; lastStep = 'heartbeat'; nextAction = 'CONTINUE' }
        }
        if ($Kind -eq 'noop') {
            return @{ outcome = 'success'; checkpoint = @{ fixture = 'noop' }; lastStep = 'noop'; nextAction = 'NONE' }
        }
        return @{
            outcome = 'permanent'
            error = "supervisor kind '$Kind' is not implemented by this worker"
            lastStep = 'dispatch'
            failedBundles = @()
        }
    }.GetNewClosure()

    if ($Kind -eq 'noop' -and $FixtureMode -eq 'heartbeat') {
        # The detached heartbeat fixture is deliberately long-lived: killing the
        # launcher/model must not stop it. The test owns the stop signal.
        while ($true) {
            $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId $TxnId -WorkerId $WorkerId -Handler $handler
            Start-Sleep -Seconds 1
        }
    }
    if ($SingleStep) {
        $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId $TxnId -WorkerId $WorkerId -Handler $handler
        return
    }
    while ($true) {
        $job = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId $TxnId -WorkerId $WorkerId -Handler $handler
        if ([bool]$job.terminal) { return }
        if ([string]$job.nextAction -eq 'INTERVENTION') { return }
        if ($Once) { return }
        Start-Sleep -Seconds 1
    }
}

function ConvertTo-SupervisorArgument {
    param([string]$Value)
    if ($Value -match '[\s"]') { return '"' + $Value.Replace('"', '\"') + '"' }
    return $Value
}

if ($Worker) {
    Invoke-SupervisorWorker -SingleStep:([bool]$Once)
    exit 0
}

if (-not $Confirm) {
    Write-Error 'supervisor: -Confirm is required before starting or resuming a worker' -ErrorAction Stop
    exit 3
}
if ($Start -and $Resume) {
    Write-Error 'supervisor: -Start and -Resume are mutually exclusive' -ErrorAction Stop
    exit 3
}
if (-not $Start -and -not $Resume) {
    Write-Error 'supervisor: specify -Start or -Resume' -ErrorAction Stop
    exit 3
}

if ($Resume) {
    $jobPath = Join-Path (Join-Path (Join-Path ([System.IO.Path]::GetFullPath($QueueRoot)) 'queue') $TxnId) 'job.json'
    if (-not (Test-Path -LiteralPath $jobPath -PathType Leaf)) {
        Write-Error "supervisor: cannot resume missing job '$TxnId'" -ErrorAction Stop
        exit 1
    }
    Invoke-SupervisorWorker -SingleStep:([bool]$Once)
    exit 0
}

$null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId $TxnId -Profile $Profile -Kind $Kind -Payload @{ fixtureMode = $FixtureMode }
$childArgs = @(
    '-NoProfile', '-File', $PSCommandPath,
    '-Worker', '-Confirm',
    '-QueueRoot', $QueueRoot,
    '-TxnId', $TxnId,
    '-WorkerId', $WorkerId,
    '-Profile', $Profile,
    '-Kind', $Kind
)
if ($Once) { $childArgs += '-Once' }
if ($DshHome) { $childArgs += @('-DshHome', $DshHome) }
if ($FixtureMode) { $childArgs += @('-FixtureMode', $FixtureMode) }
$argumentLine = ($childArgs | ForEach-Object { ConvertTo-SupervisorArgument -Value $_ }) -join ' '

# Win32_Process.Create is intentional: Start-Process children stay in the caller's
# Windows job, so a launcher invoked with -Wait would wait for the long-lived worker.
# The supervisor must outlive the model/host that asked for it.
$commandLine = "pwsh $argumentLine"
$startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
$created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine               = $commandLine
    CurrentDirectory          = $PSScriptRoot
    ProcessStartupInformation = $startup
}
if ([int]$created.ReturnValue -ne 0) {
    Write-Error "supervisor: failed to create detached worker (Win32_Process.Create=$($created.ReturnValue))" -ErrorAction Stop
    exit 1
}
$deadline = [datetime]::UtcNow.AddSeconds(10)
$jobPath = Join-Path (Join-Path (Join-Path ([System.IO.Path]::GetFullPath($QueueRoot)) 'queue') $TxnId) 'job.json'
while ([datetime]::UtcNow -lt $deadline) {
    if (Test-Path -LiteralPath $jobPath -PathType Leaf) {
        try {
            $job = Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json
            if ([int]$job.workerPid -gt 0) { exit 0 }
        } catch { }
    }
    if ([int]$created.ProcessId -gt 0 -and -not (Get-Process -Id ([int]$created.ProcessId) -ErrorAction SilentlyContinue)) {
        Write-Error 'supervisor: detached worker exited before persisting its workerPid' -ErrorAction Stop
        exit 1
    }
    Start-Sleep -Milliseconds 100
}
Write-Error 'supervisor: detached worker did not persist a workerPid within 10 seconds' -ErrorAction Stop
exit 1
