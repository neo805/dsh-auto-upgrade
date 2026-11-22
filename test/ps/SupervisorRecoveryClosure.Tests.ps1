# Supervisor recovery closure: durable identity, approval, leases and hostile timing.
# These tests use only controlled child pwsh workers; they never invoke dsh or a real upgrade.
# Run: pwsh -File test/ps/SupervisorRecoveryClosure.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.Supervisor.psm1'
$cliPath = Join-Path $root 'scripts\Invoke-AutoUpgradeSupervisor.ps1'
Import-Module $modulePath -Force -ErrorAction Stop

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-supervisor-closure-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

function Get-ClosureJobPath {
    param([string]$QueueRoot, [string]$TxnId)
    return (Join-Path $QueueRoot "queue\$TxnId\job.json")
}

function Read-ClosureJob {
    param([string]$QueueRoot, [string]$TxnId)
    return (Get-Content -LiteralPath (Get-ClosureJobPath -QueueRoot $QueueRoot -TxnId $TxnId) -Raw | ConvertFrom-Json)
}

function Wait-ClosureFile {
    param([string]$Path, [int]$TimeoutMs = 5000)
    $deadline = [datetime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([datetime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return (Test-Path -LiteralPath $Path -PathType Leaf)
}

function Wait-ClosureProcess {
    param([System.Diagnostics.Process]$Process, [int]$TimeoutMs = 20000)
    $null = $Process.WaitForExit($TimeoutMs)
    if (-not $Process.HasExited) {
        Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
        $Process.WaitForExit(5000) | Out-Null
    }
}

try {
    # Reusing an intent id is not permission to change its identity or payload.
    $identityRoot = Join-Path $tmp 'identity'
    $t0 = [datetime]::Now
    $null = New-AutoUpgradeSupervisorJob -QueueRoot $identityRoot -TxnId 'TXN-IDENTITY' `
        -Profile 'production-web' -Kind 'live' -Payload @{ candidatePackageRoot = 'candidate-A' } -Now $t0
    $identityThrew = $false
    try {
        $null = New-AutoUpgradeSupervisorJob -QueueRoot $identityRoot -TxnId 'TXN-IDENTITY' `
            -Profile 'production-web' -Kind 'noop' -Payload @{ candidatePackageRoot = 'candidate-B' } -Now $t0.AddSeconds(1)
    } catch {
        $identityThrew = $true
    }
    $identityJob = Read-ClosureJob -QueueRoot $identityRoot -TxnId 'TXN-IDENTITY'
    Assert-True $identityThrew 'identity: same txn id with a different kind/payload must be rejected'
    Assert-Equal 'live' $identityJob.kind 'identity: rejected re-submission cannot rewrite durable kind'
    Assert-Equal 'candidate-A' $identityJob.payload.candidatePackageRoot 'identity: rejected re-submission cannot rewrite durable payload'

    # A worker is privileged execution, not a read-only queue inspection.
    $approval = Invoke-Script -Arguments @($cliPath, '-QueueRoot', (Join-Path $tmp 'approval'),
        '-TxnId', 'TXN-WORKER-APPROVAL', '-Profile', 'production-web', '-Kind', 'noop', '-Worker', '-Once')
    Assert-True ($approval.code -ne 0) 'approval: -Worker without -Confirm must exit nonzero'
    Assert-Match $approval.text '(?i)confirm|approval|审批' 'approval: rejected worker names the missing confirmation'
    Assert-True (-not (Test-Path -LiteralPath (Get-ClosureJobPath -QueueRoot (Join-Path $tmp 'approval') -TxnId 'TXN-WORKER-APPROVAL'))) `
        'approval: rejected worker cannot create or execute a durable job'

    # Resume must recover the complete live intent. Empty bundles deliberately stop before dsh
    # can start, so this also proves that no ambient production executable was contacted.
    $resumeRoot = Join-Path $tmp 'resume-queue'
    $resumeHome = Join-Path $tmp 'resume-home'
    $resumeFixture = Join-Path $tmp 'resume-fixture'
    $resumeCandidate = Join-Path $tmp 'resume-candidate'
    New-Item -ItemType Directory -Force -Path $resumeFixture, $resumeCandidate | Out-Null
    Set-Content -LiteralPath (Join-Path $resumeCandidate 'package.json') -Value '{"version":"2.0.0-fixture"}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $resumeFixture 'package.json') -Value '{"dsh":{"profile":{"bundles":[]}}}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $resumeFixture 'cordis.patch.yml') -Value '# resume persisted fixture sentinel' -Encoding UTF8
    $resumeDshMarker = Join-Path $tmp 'resume-dsh-was-called.marker'
    $resumeDshCommand = Join-Path $tmp 'resume-controlled-dsh.cmd'
    Set-Content -LiteralPath $resumeDshCommand -Value "@echo off`necho called > `"$resumeDshMarker`"`nexit /b 99" -Encoding ASCII
    $resumePayload = @{
        dshHome = $resumeHome
        fixtureProfile = $resumeFixture
        candidatePackageRoot = $resumeCandidate
        dshCommand = $resumeDshCommand
        timeoutSeconds = 1
        fixtureMode = 'heartbeat'
    }
    $null = New-AutoUpgradeSupervisorJob -QueueRoot $resumeRoot -TxnId 'TXN-RESUME-LIVE' `
        -Profile 'recovery-web' -Kind 'live' -Payload $resumePayload -Now $t0
    $resume = Invoke-Script -Arguments @($cliPath, '-QueueRoot', $resumeRoot,
        '-TxnId', 'TXN-RESUME-LIVE', '-Resume', '-Once', '-Confirm')
    $resumeJob = Read-ClosureJob -QueueRoot $resumeRoot -TxnId 'TXN-RESUME-LIVE'
    Assert-Equal 'live' $resumeJob.kind 'resume: omitted -Kind must not replace persisted live with CLI default noop'
    Assert-Equal 'recovery-web' $resumeJob.profile 'resume: omitted -Profile must not replace the durable profile'
    Assert-True ($resumeJob.state -in @('FAILED', 'ATTENTION')) 'resume: persisted live intent fails safely instead of becoming default noop SUCCEEDED'
    Assert-Match $resumeJob.error '(?i)no dsh\.profile\.bundles|no bundles|live-validation|verified|transaction|candidate|plan' `
        'resume: consumed live kind/payload reaches candidate/transaction validation rather than the noop fixture shortcut'
    Assert-Equal $resumeCandidate $resumeJob.payload.candidatePackageRoot 'resume: candidate payload remains intact'
    Assert-True (-not (Test-Path -LiteralPath $resumeDshMarker)) 'resume: safe validation failure never invokes the controlled dsh command or an ambient executable'

    # Sensitive aliases and nested containers must be rejected or structurally redacted before
    # any queue file is written. Checking only a literal key named "token" is insufficient.
    $secretRoot = Join-Path $tmp 'secret-queue'
    $secretSentinel = 'closure-secret-DO-NOT-PERSIST'
    $secretPayload = @{
        accessToken = $secretSentinel
        nested = @{ refreshToken = $secretSentinel; credentials = @{ value = $secretSentinel } }
        bootUrl = "http://127.0.0.1:49404/?token=$secretSentinel"
        path = $resumeCandidate
    }
    $secretThrew = $false
    try {
        $null = New-AutoUpgradeSupervisorJob -QueueRoot $secretRoot -TxnId 'TXN-SECRET' `
            -Profile 'web' -Kind 'live' -Payload $secretPayload -Now $t0
    } catch {
        $secretThrew = $true
    }
    $secretFiles = @(Get-ChildItem -LiteralPath $secretRoot -Recurse -File -ErrorAction SilentlyContinue)
    $secretBytes = ($secretFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
    Assert-True ($secretThrew -or ($secretFiles.Count -gt 0 -and $secretBytes -notmatch [regex]::Escape($secretSentinel))) `
        'payload: token aliases, nested credentials and token URLs are rejected or redacted before persistence'
    Assert-True ($secretBytes -notmatch [regex]::Escape($secretSentinel)) 'payload: raw queue bytes never contain the secret sentinel'

    # Unknown handler outcomes are a durable intervention, not a RUNNING job that can replay
    # external side effects on the next worker.
    $unknownRoot = Join-Path $tmp 'unknown-outcome'
    $null = New-AutoUpgradeSupervisorJob -QueueRoot $unknownRoot -TxnId 'TXN-UNKNOWN' `
        -Profile 'web' -Kind 'core-rollout' -Payload @{} -Now $t0
    try {
        $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $unknownRoot -TxnId 'TXN-UNKNOWN' `
            -WorkerId 'unknown-worker' -Now $t0 -Handler { @{ outcome = 'not-a-contract' } }
    } catch { }
    $unknownJob = Read-ClosureJob -QueueRoot $unknownRoot -TxnId 'TXN-UNKNOWN'
    Assert-Equal 'ATTENTION' $unknownJob.state 'unknown outcome: durable state becomes ATTENTION'
    Assert-Equal $true $unknownJob.interventionRequired 'unknown outcome: intervention flag is persisted'
    Assert-Match $unknownJob.nextAction '(?i)INTERVENTION|RECOVER' 'unknown outcome: next action requires recovery/intervention'
    Assert-Match $unknownJob.error '(?i)unknown|outcome|not-a-contract' 'unknown outcome: durable error describes the contract violation'

    # Controlled two-process lease race. A remains inside its old handler after its lease
    # expires; a lease timeout alone must not admit B while A's process is still alive.
    # The stale-token CAS itself is covered in-process by SupervisorQueue.Tests.ps1.
    $leaseRoot = Join-Path $tmp 'lease-queue'
    $leaseControl = Join-Path $tmp 'lease-control'
    New-Item -ItemType Directory -Force -Path $leaseRoot, $leaseControl | Out-Null
    $leaseWorkerPath = Join-Path $leaseControl 'owner-a.ps1'
    @'
param([string]$ModulePath, [string]$QueueRoot, [string]$Now, [string]$Control)
$ErrorActionPreference = 'Stop'
Import-Module $ModulePath -Force
$null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId 'TXN-LEASE' -Profile 'web' -Kind 'core-rollout' -Payload @{} -Now ([datetime]$Now)
$handler = {
    param($context)
    Set-Content -LiteralPath (Join-Path $Control 'a-entered.json') -Value (@{ fencingToken = $context.fencingToken; workerId = $context.workerId } | ConvertTo-Json -Compress)
    $release = Join-Path $Control 'release-a'
    $deadline = [datetime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path -LiteralPath $release) -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    return @{ outcome = 'success'; checkpoint = 'late-owner-A'; lastStep = 'A'; nextAction = 'NONE' }
}.GetNewClosure()
$null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId 'TXN-LEASE' -WorkerId 'owner-A' -Now ([datetime]$Now) -Handler $handler
'@ | Set-Content -LiteralPath $leaseWorkerPath -Encoding UTF8
    $leaseA = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-File', $leaseWorkerPath,
        '-ModulePath', $modulePath, '-QueueRoot', $leaseRoot, '-Now', $t0.ToString('o'), '-Control', $leaseControl) `
        -RedirectStandardOutput (Join-Path $leaseControl 'a.stdout') -RedirectStandardError (Join-Path $leaseControl 'a.stderr') `
        -PassThru -NoNewWindow
    try {
        Assert-True (Wait-ClosureFile -Path (Join-Path $leaseControl 'a-entered.json') -TimeoutMs 10000) 'lease: owner A entered its handler'
        $leaseBError = $null
        try {
            $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $leaseRoot -TxnId 'TXN-LEASE' `
                -WorkerId 'owner-B' -Now $t0.AddSeconds(61) -Handler {
                    Set-Content -LiteralPath (Join-Path $leaseControl 'b-entered') -Value 'B'
                    return @{ outcome = 'continue'; checkpoint = 'owner-B'; lastStep = 'B'; nextAction = 'CONTINUE' }
                }.GetNewClosure()
        } catch {
            $leaseBError = $_.Exception.Message
        }
        Assert-Match ([string]$leaseBError) '(?i)live worker process|lease|owner' 'lease: expired lease does not admit B while owner process A is alive'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $leaseControl 'b-entered'))) 'lease: rejected owner B never executes its handler'
    } finally {
        Set-Content -LiteralPath (Join-Path $leaseControl 'release-a') -Value 'release'
        Wait-ClosureProcess -Process $leaseA -TimeoutMs 35000
    }
    $leaseJob = Read-ClosureJob -QueueRoot $leaseRoot -TxnId 'TXN-LEASE'
    Assert-Equal 'owner-A' $leaseJob.workerId 'live owner: the surviving owner keeps the reservation'
    Assert-Equal 'late-owner-A' $leaseJob.checkpoint 'live owner: A completes its own handler after the contender is refused'
    Assert-Equal $true $leaseJob.terminal 'live owner: A reaches its terminal result without a concurrent successor'

    # Distinct transaction ids sharing one profile still share one real profile/core/host.
    # While A is inside its handler, B may wait or reject, but must never enter concurrently.
    $profileRoot = Join-Path $tmp 'profile-queue'
    $profileControl = Join-Path $tmp 'profile-control'
    New-Item -ItemType Directory -Force -Path $profileRoot, $profileControl | Out-Null
    $profileWorkerPath = Join-Path $profileControl 'profile-worker.ps1'
    @'
param([string]$ModulePath, [string]$QueueRoot, [string]$TxnId, [string]$WorkerId, [string]$Control, [switch]$Block)
$ErrorActionPreference = 'Stop'
Import-Module $ModulePath -Force
$null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId $TxnId -Profile 'shared-production-web' -Kind 'core-rollout' -Payload @{}
$handler = {
    Set-Content -LiteralPath (Join-Path $Control "$WorkerId-entered") -Value $WorkerId
    if ($Block) {
        $release = Join-Path $Control 'release-profile'
        $deadline = [datetime]::UtcNow.AddSeconds(30)
        while (-not (Test-Path -LiteralPath $release) -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    }
    return @{ outcome = 'success'; checkpoint = $WorkerId; lastStep = $WorkerId; nextAction = 'NONE' }
}.GetNewClosure()
$null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId $TxnId -WorkerId $WorkerId -Handler $handler
'@ | Set-Content -LiteralPath $profileWorkerPath -Encoding UTF8
    $profileA = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-File', $profileWorkerPath,
        '-ModulePath', $modulePath, '-QueueRoot', $profileRoot, '-TxnId', 'TXN-PROFILE-A', '-WorkerId', 'profile-A', '-Control', $profileControl, '-Block') `
        -RedirectStandardOutput (Join-Path $profileControl 'a.stdout') -RedirectStandardError (Join-Path $profileControl 'a.stderr') -PassThru -NoNewWindow
    $profileB = $null
    try {
        Assert-True (Wait-ClosureFile -Path (Join-Path $profileControl 'profile-A-entered') -TimeoutMs 10000) 'profile lock: transaction A entered'
        $profileB = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-File', $profileWorkerPath,
            '-ModulePath', $modulePath, '-QueueRoot', $profileRoot, '-TxnId', 'TXN-PROFILE-B', '-WorkerId', 'profile-B', '-Control', $profileControl) `
            -RedirectStandardOutput (Join-Path $profileControl 'b.stdout') -RedirectStandardError (Join-Path $profileControl 'b.stderr') -PassThru -NoNewWindow
        $bEnteredConcurrently = Wait-ClosureFile -Path (Join-Path $profileControl 'profile-B-entered') -TimeoutMs 2000
        Assert-True (-not $bEnteredConcurrently) 'profile lock: different txn ids cannot execute handlers concurrently for one profile'
    } finally {
        Set-Content -LiteralPath (Join-Path $profileControl 'release-profile') -Value 'release'
        Wait-ClosureProcess -Process $profileA -TimeoutMs 35000
        if ($null -ne $profileB) { Wait-ClosureProcess -Process $profileB -TimeoutMs 35000 }
    }
} catch {
    Assert-True $false "unhandled supervisor-recovery-closure test error: $($_.Exception.Message)`n$($_.ScriptStackTrace)"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL supervisor-recovery-closure: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS supervisor-recovery-closure: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
