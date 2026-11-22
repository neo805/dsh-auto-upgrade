#Requires -Version 7.4
# Expected ownership contract for durable Supervisor execution. These tests use only
# controlled pwsh workers and file-backed fake adapters; they never invoke DSH or a real upgrade.
#
# Expected side-effect API (not present in the N8 implementation):
#   Invoke-AutoUpgradeSupervisorAction -QueueRoot <path> -TxnId <id>
#     -WorkerId <id> -FencingToken <n> -IdempotencyKey <stable-key> -Action <scriptblock>
# It must reject stale fencing before invoking Action and pass the same idempotency key to
# recovery. The fake adapter deduplicates external effects by that key.
# Run: pwsh -File test/ps/SupervisorOwnership.Next.Tests.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.Supervisor.psm1'
Import-Module $modulePath -Force -ErrorAction Stop

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-supervisor-ownership-' + [guid]::NewGuid().ToString('n'))
$null = New-Item -ItemType Directory -Force -Path $tmp
$processes = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()

function Get-OwnershipJobPath {
    param([Parameter(Mandatory = $true)][string]$QueueRoot, [Parameter(Mandatory = $true)][string]$TxnId)
    return (Join-Path $QueueRoot "queue\$TxnId\job.json")
}

function Wait-OwnershipFile {
    param([Parameter(Mandatory = $true)][string]$Path, [int]$TimeoutMs = 10000)
    $deadline = [datetime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([datetime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return (Test-Path -LiteralPath $Path -PathType Leaf)
}

function Stop-OwnershipProcess {
    param([AllowNull()][System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    if (-not $Process.HasExited) {
        Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
        $null = $Process.WaitForExit(5000)
    }
}

function Write-OwnershipEvent {
    param(
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$Type,
        [Parameter(Mandatory = $true)][string]$WorkerId,
        [Parameter(Mandatory = $true)][string]$IdempotencyKey
    )
    $line = @{ type = $Type; workerId = $WorkerId; idempotencyKey = $IdempotencyKey } | ConvertTo-Json -Compress
    [System.IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Invoke-OwnershipFakeAdapter {
    param(
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$WorkerId,
        [Parameter(Mandatory = $true)][string]$IdempotencyKey
    )
    Write-OwnershipEvent -LogPath $LogPath -Type 'attempt' -WorkerId $WorkerId -IdempotencyKey $IdempotencyKey
    $receipt = Join-Path ([System.IO.Path]::GetDirectoryName($LogPath)) ("receipt-" + $IdempotencyKey)
    if (Test-Path -LiteralPath $receipt -PathType Leaf) {
        Write-OwnershipEvent -LogPath $LogPath -Type 'deduplicated' -WorkerId $WorkerId -IdempotencyKey $IdempotencyKey
        return @{ ok = $true; duplicate = $true }
    }
    Write-OwnershipEvent -LogPath $LogPath -Type 'external-effect' -WorkerId $WorkerId -IdempotencyKey $IdempotencyKey
    [System.IO.File]::WriteAllText($receipt, $IdempotencyKey, [System.Text.UTF8Encoding]::new($false))
    return @{ ok = $true; duplicate = $false }
}

function Read-OwnershipEvents {
    param([Parameter(Mandatory = $true)][string]$LogPath)
    if (-not (Test-Path -LiteralPath $LogPath -PathType Leaf)) { return @() }
    return @([System.IO.File]::ReadAllLines($LogPath) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Invoke-OwnershipBlock {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][scriptblock]$Body)
    Write-Host "`n--- $Name ---" -ForegroundColor Cyan
    try { & $Body }
    catch { Assert-True $false "unhandled $Name error: $($_.Exception.Message)`n$($_.ScriptStackTrace)" }
}

function Test-OwnershipActionApi {
    $command = Get-Command 'Invoke-AutoUpgradeSupervisorAction' -ErrorAction SilentlyContinue
    Assert-True ($null -ne $command) 'ownership API: Invoke-AutoUpgradeSupervisorAction must be exported for fenced, idempotent adapter side effects'
    return ($null -ne $command)
}

try {
    Invoke-OwnershipBlock 'a live blocked owner excludes a second handler and all of its side effects' {
        $queueRoot = Join-Path $tmp 'live-owner-queue'
        $control = Join-Path $tmp 'live-owner-control'
        $null = New-Item -ItemType Directory -Force -Path $queueRoot, $control
        $logPath = Join-Path $control 'adapter.jsonl'
        $workerPath = Join-Path $control 'owner-a.ps1'
        @'
param([string]$ModulePath, [string]$QueueRoot, [string]$Now, [string]$Control, [string]$LogPath)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module $ModulePath -Force -ErrorAction Stop
function Write-WorkerEvent([string]$Type, [string]$WorkerId, [string]$Key) {
    $line = @{ type = $Type; workerId = $WorkerId; idempotencyKey = $Key } | ConvertTo-Json -Compress
    [System.IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}
$null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId 'TXN-LIVE-OWNER' -Profile 'web' -Kind 'core-rollout' -Payload @{} -Now ([datetime]$Now)
$handler = {
    param($context)
    Write-WorkerEvent 'handler-enter' $context.workerId ('handler-' + $context.workerId)
    $release = Join-Path $Control 'release-a'
    $deadline = [datetime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path -LiteralPath $release) -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    return @{ outcome = 'success'; checkpoint = 'late-A'; lastStep = 'A'; nextAction = 'NONE' }
}.GetNewClosure()
$null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId 'TXN-LIVE-OWNER' -WorkerId 'owner-A' -Now ([datetime]$Now) -Handler $handler
'@ | Set-Content -LiteralPath $workerPath -Encoding UTF8
        $t0 = [datetime]::UtcNow
        $ownerA = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-File', $workerPath,
            '-ModulePath', $modulePath, '-QueueRoot', $queueRoot, '-Now', $t0.ToString('o'), '-Control', $control, '-LogPath', $logPath) `
            -RedirectStandardOutput (Join-Path $control 'a.stdout') -RedirectStandardError (Join-Path $control 'a.stderr') -PassThru -NoNewWindow
        $processes.Add($ownerA)
        try {
            $entered = @()
            $deadline = [datetime]::UtcNow.AddSeconds(10)
            while ([datetime]::UtcNow -lt $deadline) {
                $entered = @(Read-OwnershipEvents -LogPath $logPath | Where-Object { $_.type -eq 'handler-enter' -and $_.workerId -eq 'owner-A' })
                if ($entered.Count -gt 0) { break }
                Start-Sleep -Milliseconds 50
            }
            $stderr = if (Test-Path -LiteralPath (Join-Path $control 'a.stderr')) { Get-Content -LiteralPath (Join-Path $control 'a.stderr') -Raw } else { '' }
            Assert-True ($entered.Count -eq 1) "live owner: A entered its handler (stderr: $stderr)"
            Assert-True (-not $ownerA.HasExited) 'live owner: A is still alive before the lease-expired recovery attempt'

            $leaseBError = $null
            try {
                $handlerB = {
                    param($context)
                    Write-OwnershipEvent -LogPath $logPath -Type 'handler-enter' -WorkerId $context.workerId -IdempotencyKey 'handler-owner-B'
                    $null = Invoke-OwnershipFakeAdapter -LogPath $logPath -WorkerId $context.workerId -IdempotencyKey 'commit-owner-B'
                    return @{ outcome = 'continue'; checkpoint = 'B'; lastStep = 'B'; nextAction = 'CONTINUE' }
                }.GetNewClosure()
                $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $queueRoot -TxnId 'TXN-LIVE-OWNER' `
                    -WorkerId 'owner-B' -Now $t0.AddSeconds(61) -Handler $handlerB
            } catch {
                $leaseBError = $_.Exception.Message
            }
            $events = @(Read-OwnershipEvents -LogPath $logPath)
            Assert-Equal 0 @($events | Where-Object { $_.type -eq 'handler-enter' -and $_.workerId -eq 'owner-B' }).Count `
                "live owner: B must wait or reject while A is alive; lease expiry alone cannot admit its handler (error: $leaseBError)"
            Assert-Equal 0 @($events | Where-Object { $_.workerId -eq 'owner-B' -and $_.type -in @('attempt', 'external-effect') }).Count `
                'live owner: rejected/waiting B produces zero fake-adapter side effects'
        } finally {
            Set-Content -LiteralPath (Join-Path $control 'release-a') -Value 'release' -Encoding ASCII
            $null = $ownerA.WaitForExit(5000)
            Stop-OwnershipProcess -Process $ownerA
        }
    }

    Invoke-OwnershipBlock 'stale owner fencing is checked before the adapter action' {
        if (-not (Test-OwnershipActionApi)) { return }
        $queueRoot = Join-Path $tmp 'fencing-queue'
        $logPath = Join-Path $tmp 'fencing-adapter.jsonl'
        $t0 = [datetime]::UtcNow
        $null = New-AutoUpgradeSupervisorJob -QueueRoot $queueRoot -TxnId 'TXN-FENCING' -Profile 'web' -Kind 'core-rollout' -Payload @{} -Now $t0
        $captured = [pscustomobject]@{ context = $null }
        $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $queueRoot -TxnId 'TXN-FENCING' -WorkerId 'owner-A' -Now $t0 -Handler {
            param($context)
            $captured.context = $context
            return @{ outcome = 'continue'; checkpoint = 'A'; lastStep = 'A'; nextAction = 'CONTINUE' }
        }.GetNewClosure()

        # Force a successor reservation in the durable fixture. The old context is now stale.
        $jobPath = Get-OwnershipJobPath -QueueRoot $queueRoot -TxnId 'TXN-FENCING'
        $job = Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json
        $job.workerId = 'owner-B'
        $job.fencingToken = [int]$job.fencingToken + 1
        [System.IO.File]::WriteAllText($jobPath, ($job | ConvertTo-Json -Depth 20), [System.Text.UTF8Encoding]::new($false))

        $old = $captured.context
        $staleError = $null
        try {
            $action = { Invoke-OwnershipFakeAdapter -LogPath $logPath -WorkerId 'owner-A' -IdempotencyKey 'commit-core' }.GetNewClosure()
            $null = Invoke-AutoUpgradeSupervisorAction -QueueRoot $queueRoot -TxnId 'TXN-FENCING' -WorkerId $old.workerId `
                -FencingToken ([long]$old.fencingToken) -IdempotencyKey 'commit-core' -Action $action
        } catch {
            $staleError = $_.Exception.Message
        }
        Assert-Match $staleError '(?i)fenc|owner|stale|lease' 'fencing: stale owner action is rejected before invocation'
        Assert-Equal 0 @(Read-OwnershipEvents -LogPath $logPath).Count 'fencing: rejected stale owner has zero adapter attempts and effects'
    }

    Invoke-OwnershipBlock 'dead owner recovery reuses the idempotency key without a duplicate effect' {
        if (-not (Test-OwnershipActionApi)) { return }
        $queueRoot = Join-Path $tmp 'dead-owner-queue'
        $control = Join-Path $tmp 'dead-owner-control'
        $null = New-Item -ItemType Directory -Force -Path $queueRoot, $control
        $logPath = Join-Path $control 'adapter.jsonl'
        $workerPath = Join-Path $control 'dead-owner-a.ps1'
        @'
param([string]$ModulePath, [string]$QueueRoot, [string]$Now, [string]$Control, [string]$LogPath)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module $ModulePath -Force -ErrorAction Stop
function Write-WorkerEvent([string]$Type, [string]$Key) {
    $line = @{ type = $Type; workerId = 'owner-A'; idempotencyKey = $Key } | ConvertTo-Json -Compress
    [System.IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}
$null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId 'TXN-DEAD-OWNER' -Profile 'web' -Kind 'core-rollout' -Payload @{} -Now ([datetime]$Now)
$handler = {
    param($context)
    $action = {
        Write-WorkerEvent 'attempt' 'commit-core'
        $receipt = Join-Path $Control 'receipt-commit-core'
        if (Test-Path -LiteralPath $receipt -PathType Leaf) {
            Write-WorkerEvent 'deduplicated' 'commit-core'
            return @{ ok = $true; duplicate = $true }
        }
        Write-WorkerEvent 'external-effect' 'commit-core'
        [System.IO.File]::WriteAllText($receipt, 'commit-core', [System.Text.UTF8Encoding]::new($false))
        return @{ ok = $true; duplicate = $false }
    }.GetNewClosure()
    $null = Invoke-AutoUpgradeSupervisorAction -QueueRoot $QueueRoot -TxnId 'TXN-DEAD-OWNER' -WorkerId $context.workerId `
        -FencingToken ([long]$context.fencingToken) -IdempotencyKey 'commit-core' -Action $action
    [System.IO.File]::WriteAllText((Join-Path $Control 'a-action-complete'), 'done', [System.Text.UTF8Encoding]::new($false))
    $deadline = [datetime]::UtcNow.AddSeconds(30)
    while ([datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    return @{ outcome = 'success'; checkpoint = 'A'; lastStep = 'A'; nextAction = 'NONE' }
}.GetNewClosure()
$null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId 'TXN-DEAD-OWNER' -WorkerId 'owner-A' -Now ([datetime]$Now) -Handler $handler
'@ | Set-Content -LiteralPath $workerPath -Encoding UTF8
        $t0 = [datetime]::UtcNow
        $ownerA = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-File', $workerPath,
            '-ModulePath', $modulePath, '-QueueRoot', $queueRoot, '-Now', $t0.ToString('o'), '-Control', $control, '-LogPath', $logPath) `
            -RedirectStandardOutput (Join-Path $control 'a.stdout') -RedirectStandardError (Join-Path $control 'a.stderr') -PassThru -NoNewWindow
        $processes.Add($ownerA)
        $completed = Wait-OwnershipFile -Path (Join-Path $control 'a-action-complete')
        $stderr = if (Test-Path -LiteralPath (Join-Path $control 'a.stderr')) { Get-Content -LiteralPath (Join-Path $control 'a.stderr') -Raw } else { '' }
        Assert-True $completed "dead owner: A completed the first fake-adapter action before being killed (stderr: $stderr)"
        if (-not $completed) { Stop-OwnershipProcess -Process $ownerA; return }
        Stop-OwnershipProcess -Process $ownerA
        Assert-True $ownerA.HasExited 'dead owner: recovery starts only after the original process is actually dead'

        $actionB = {
            Invoke-OwnershipFakeAdapter -LogPath $logPath -WorkerId 'owner-B' -IdempotencyKey 'commit-core'
        }.GetNewClosure()
        $handlerB = {
            param($context)
            $null = Invoke-AutoUpgradeSupervisorAction -QueueRoot $queueRoot -TxnId 'TXN-DEAD-OWNER' -WorkerId $context.workerId `
                -FencingToken ([long]$context.fencingToken) -IdempotencyKey 'commit-core' -Action $actionB
            return @{ outcome = 'success'; checkpoint = 'B'; lastStep = 'B'; nextAction = 'NONE' }
        }.GetNewClosure()
        $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $queueRoot -TxnId 'TXN-DEAD-OWNER' `
            -WorkerId 'owner-B' -Now $t0.AddSeconds(61) -Handler $handlerB
        $events = @(Read-OwnershipEvents -LogPath $logPath)
        $effects = @($events | Where-Object { $_.type -eq 'external-effect' })
        Assert-Equal 1 $effects.Count 'dead owner: repeated action has exactly one external effect'
        Assert-Equal 1 @($effects.idempotencyKey | Sort-Object -Unique).Count 'dead owner: recovery uses the original idempotency key'
        Assert-Equal 'commit-core' ([string]$effects[0].idempotencyKey) 'dead owner: stable idempotency key is commit-core'
    }
} finally {
    foreach ($process in $processes) { Stop-OwnershipProcess -Process $process }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL supervisor-ownership-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS supervisor-ownership-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
