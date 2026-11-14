# Persistent supervisor queue contract: durable checkpoints, fencing and recovery.
# Run: pwsh -File test/ps/SupervisorQueue.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.Supervisor.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host "FAIL supervisor-queue: target module is missing: $modulePath (0 assertions executed)" -ForegroundColor Red
    exit 1
}
try {
    Import-Module $modulePath -Force -ErrorAction Stop
} catch {
    Write-Host "FAIL supervisor-queue: target module import failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
$missingCommands = @('New-AutoUpgradeSupervisorJob', 'Invoke-AutoUpgradeSupervisorStep') |
    Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
if ($missingCommands.Count -gt 0) {
    Write-Host "FAIL supervisor-queue: missing commands: $($missingCommands -join ', ') (0 assertions executed)" -ForegroundColor Red
    exit 1
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-supervisor-queue-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

function Get-SupervisorJobPath {
    param([string]$QueueRoot, [string]$TxnId)
    return (Join-Path $QueueRoot "queue\$TxnId\job.json")
}

function Read-SupervisorJob {
    param([string]$QueueRoot, [string]$TxnId)
    return (Get-Content -LiteralPath (Get-SupervisorJobPath -QueueRoot $QueueRoot -TxnId $TxnId) -Raw | ConvertFrom-Json)
}

function New-SupervisorFixture {
    param(
        [string]$QueueRoot,
        [string]$TxnId,
        [datetime]$Now,
        [hashtable]$Payload = @{ candidateHash = 'candidate-fixture' }
    )
    $null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId $TxnId -Profile 'web' `
        -Kind 'core-rollout' -Payload $Payload -Now $Now
    return (Get-SupervisorJobPath -QueueRoot $QueueRoot -TxnId $TxnId)
}

try {
    $t0 = [datetime]::SpecifyKind([datetime]'2026-11-14T00:00:00', [System.DateTimeKind]::Utc)

    # ---------------------------------------------------- durable create + fresh-process/re-import reads
    $persistRoot = Join-Path $tmp 'persist'
    $persistPath = New-SupervisorFixture -QueueRoot $persistRoot -TxnId 'TXN-PERSIST' -Now $t0 `
        -Payload @{ candidateHash = 'candidate-123'; enabledBundles = @('bundle-a') }
    Assert-True (Test-Path -LiteralPath $persistPath -PathType Leaf) 'create: queue/<txn>/job.json exists'
    $created = Read-SupervisorJob -QueueRoot $persistRoot -TxnId 'TXN-PERSIST'
    foreach ($field in @(
            'schemaVersion', 'txnId', 'profile', 'kind', 'revision', 'state', 'workerId', 'heartbeat',
            'fencingToken', 'attempt', 'committedEnabledBundles', 'failedBundles', 'lastStep',
            'nextAction', 'terminal', 'intervention'
        )) {
        Assert-True ($created.PSObject.Properties.Name -contains $field) "create: field '$field' is persisted"
    }
    Assert-Equal 1 $created.schemaVersion 'create: schemaVersion=1'
    Assert-Equal 'TXN-PERSIST' $created.txnId 'create: txnId is bound'
    Assert-Equal 'web' $created.profile 'create: profile is bound'
    Assert-Equal 'core-rollout' $created.kind 'create: kind is bound'
    Assert-Equal 'candidate-123' $created.payload.candidateHash 'create: payload is durable'
    Assert-Equal $false $created.terminal 'create: a new job is non-terminal'

    # Credentials must never become durable supervisor state. An implementation may reject
    # the payload or redact it, but it may not silently persist these sentinels.
    $secretRoot = Join-Path $tmp 'secret'
    $secretPath = Join-Path $secretRoot 'queue\TXN-SECRET\job.json'
    $secretError = $null
    try {
        $null = New-AutoUpgradeSupervisorJob -QueueRoot $secretRoot -TxnId 'TXN-SECRET' -Profile 'web' `
            -Kind 'core-rollout' -Now $t0 -Payload @{ candidateHash = 'candidate-safe'; token = 'job-secret-token'; nested = @{ cookie = 'job-secret-cookie' } }
    } catch { $secretError = $_.Exception.Message }
    $secretText = if (Test-Path -LiteralPath $secretPath) { Get-Content -LiteralPath $secretPath -Raw } else { '' }
    Assert-True ($secretText -notmatch 'job-secret-token|job-secret-cookie') 'privacy: token/cookie are absent from durable job bytes'
    if ($secretError) { Assert-Match $secretError 'token|cookie|secret|credential' 'privacy: rejected credentials name the unsafe field' }
    else { Assert-True (Test-Path -LiteralPath $secretPath) 'privacy: a non-secret job may still be created after redaction' }

    # The child uses the public step API, not ConvertFrom-Json alone, to prove a new process
    # can acquire/read the persisted job. Its only output is a small JSON projection.
    $childScript = Join-Path $tmp 'fresh-process.ps1'
    $childSource = @'
param(
    [string]$ModulePath,
    [string]$QueueRoot,
    [string]$TxnId,
    [datetime]$Now
)
$ErrorActionPreference = 'Stop'
Import-Module $ModulePath -Force
$null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId $TxnId -WorkerId 'persist-worker' -Now $Now -Handler {
    param($Context)
    return @{
        outcome = 'continue'
        checkpoint = @{ marker = 'child-checkpoint'; step = 1 }
        lastStep = 'child-step'
        nextAction = 'CONTINUE'
    }
}
$job = Get-Content -LiteralPath (Join-Path $QueueRoot "queue\$TxnId\job.json") -Raw | ConvertFrom-Json
[pscustomobject]@{
    txnId = $job.txnId
    workerId = $job.workerId
    marker = $job.checkpoint.marker
    revision = $job.revision
    fencingToken = $job.fencingToken
} | ConvertTo-Json -Compress
'@
    Set-Content -LiteralPath $childScript -Value $childSource -Encoding utf8
    $child = Invoke-Script @($childScript, '-ModulePath', $modulePath, '-QueueRoot', $persistRoot,
        '-TxnId', 'TXN-PERSIST', '-Now', $t0.AddSeconds(1).ToString('o'))
    Assert-Equal 0 $child.code 'fresh-process: public step API reads the durable job'
    if ($child.code -eq 0) {
        $childJob = $child.json | ConvertFrom-Json
        Assert-Equal 'TXN-PERSIST' $childJob.txnId 'fresh-process: txn identity survives'
        Assert-Equal 'persist-worker' $childJob.workerId 'fresh-process: lease owner is persisted'
        Assert-Equal 'child-checkpoint' $childJob.marker 'checkpoint: child handler result is durable'
    } else {
        Assert-True $false 'fresh-process: child JSON cannot be evaluated after a failed step'
        Assert-True $false 'fresh-process: worker persistence cannot be evaluated after a failed step'
        Assert-True $false 'checkpoint: child persistence cannot be evaluated after a failed step'
    }

    Remove-Module AutoUpgrade.Supervisor -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force
    $observed = @{}
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $persistRoot -TxnId 'TXN-PERSIST' `
        -WorkerId 'persist-worker' -Now $t0.AddSeconds(2) -Handler {
            param($Context)
            $observed['txnId'] = $Context.txnId
            $observed['previousMarker'] = $Context.checkpoint.marker
            $observed['fencingToken'] = $Context.fencingToken
            return @{
                outcome = 'continue'
                checkpoint = @{ marker = 'parent-checkpoint'; step = 2 }
                lastStep = 'parent-step'
                nextAction = 'CONTINUE'
            }
        }.GetNewClosure()
    Assert-Equal 'TXN-PERSIST' $observed['txnId'] 're-import: handler receives persisted txn context'
    Assert-Equal 'child-checkpoint' $observed['previousMarker'] 're-import: handler receives the previous checkpoint'
    Assert-True ([int]$observed['fencingToken'] -gt 0) 're-import: handler receives a positive fencing token'
    $persisted = Read-SupervisorJob -QueueRoot $persistRoot -TxnId 'TXN-PERSIST'
    Assert-Equal 'parent-checkpoint' $persisted.checkpoint.marker 'checkpoint: re-imported module persists a later checkpoint'
    Assert-Equal 'parent-step' $persisted.lastStep 'checkpoint: lastStep is updated'
    Assert-Equal 'CONTINUE' $persisted.nextAction 'checkpoint: nextAction is durable'
    Assert-True ([int]$persisted.revision -gt [int]$childJob.revision) 'checkpoint: revision advances'

    # ---------------------------------------------------- terminal success is an idempotent replay
    $successRoot = Join-Path $tmp 'success'
    $null = New-SupervisorFixture -QueueRoot $successRoot -TxnId 'TXN-SUCCESS' -Now $t0
    $effectPath = Join-Path $tmp 'success-effects.txt'
    $successCalls = @{ count = 0 }
    $successHandler = {
        param($Context)
        $successCalls['count']++
        Add-Content -LiteralPath $effectPath -Value "commit-$($successCalls['count'])"
        return @{
            outcome = 'success'
            checkpoint = @{ committed = $true }
            committedEnabledBundles = @('bundle-a', 'bundle-b')
            failedBundles = @()
            lastStep = 'commit'
            nextAction = 'NONE'
        }
    }.GetNewClosure()
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $successRoot -TxnId 'TXN-SUCCESS' `
        -WorkerId 'success-worker' -Now $t0 -Handler $successHandler
    $successBefore = Get-Content -LiteralPath (Get-SupervisorJobPath -QueueRoot $successRoot -TxnId 'TXN-SUCCESS') -Raw
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $successRoot -TxnId 'TXN-SUCCESS' `
        -WorkerId 'success-worker' -Now $t0.AddSeconds(1) -Handler $successHandler
    $successAfter = Get-Content -LiteralPath (Get-SupervisorJobPath -QueueRoot $successRoot -TxnId 'TXN-SUCCESS') -Raw
    $successJob = $successAfter | ConvertFrom-Json
    Assert-Equal 1 $successCalls['count'] 'idempotency: terminal replay does not invoke the handler twice'
    Assert-Equal 1 @(Get-Content -LiteralPath $effectPath).Count 'idempotency: terminal replay causes no second external effect'
    Assert-Equal 'SUCCEEDED' $successJob.state 'success: terminal state is explicit'
    Assert-Equal $true $successJob.terminal 'success: terminal=true'
    Assert-Equal 'bundle-a,bundle-b' (@($successJob.committedEnabledBundles) -join ',') 'success: committed enabled set is durable'
    Assert-Equal 'NONE' $successJob.nextAction 'success: no further action remains'
    Assert-Equal $successBefore $successAfter 'idempotency: replay leaves job bytes unchanged'

    # ---------------------------------------------------- retryable versus permanent failure
    $retryRoot = Join-Path $tmp 'retry'
    $null = New-SupervisorFixture -QueueRoot $retryRoot -TxnId 'TXN-RETRY' -Now $t0
    $retryCalls = @{ count = 0 }
    $retryHandler = {
        param($Context)
        $retryCalls['count']++
        if ($retryCalls['count'] -eq 1) {
            return @{ outcome = 'retry'; error = 'transient RPC failure'; checkpoint = @{ retry = 1 } }
        }
        return @{ outcome = 'success'; checkpoint = @{ retry = 2 }; lastStep = 'commit'; nextAction = 'NONE' }
    }.GetNewClosure()
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $retryRoot -TxnId 'TXN-RETRY' `
        -WorkerId 'retry-worker' -Now $t0 -Handler $retryHandler
    $retryJob = Read-SupervisorJob -QueueRoot $retryRoot -TxnId 'TXN-RETRY'
    Assert-Equal 'RETRYABLE' $retryJob.state 'retry: transient outcome is retryable'
    Assert-Equal $false $retryJob.terminal 'retry: transient outcome is non-terminal'
    Assert-Equal 'RETRY' $retryJob.nextAction 'retry: durable nextAction=RETRY'
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $retryRoot -TxnId 'TXN-RETRY' `
        -WorkerId 'retry-worker' -Now $t0.AddSeconds(1) -Handler $retryHandler
    $retryDone = Read-SupervisorJob -QueueRoot $retryRoot -TxnId 'TXN-RETRY'
    Assert-Equal 2 $retryCalls['count'] 'retry: a later step can invoke the handler again'
    Assert-Equal 'SUCCEEDED' $retryDone.state 'retry: retry converges to success'
    Assert-Equal $true $retryDone.terminal 'retry: successful retry is terminal'

    $permanentRoot = Join-Path $tmp 'permanent'
    $null = New-SupervisorFixture -QueueRoot $permanentRoot -TxnId 'TXN-PERMANENT' -Now $t0
    $permanentCalls = @{ count = 0 }
    $permanentHandler = {
        param($Context)
        $permanentCalls['count']++
        return @{
            outcome = 'permanent'
            error = 'invalid candidate manifest'
            failedBundles = @('bad-bundle')
            lastStep = 'validate'
        }
    }.GetNewClosure()
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $permanentRoot -TxnId 'TXN-PERMANENT' `
        -WorkerId 'permanent-worker' -Now $t0 -Handler $permanentHandler
    $permanentJob = Read-SupervisorJob -QueueRoot $permanentRoot -TxnId 'TXN-PERMANENT'
    Assert-Equal 'FAILED' $permanentJob.state 'permanent: permanent outcome fails the job'
    Assert-Equal $true $permanentJob.terminal 'permanent: failure is terminal'
    Assert-Equal $true $permanentJob.intervention 'permanent: intervention is explicit'
    Assert-Equal 'INTERVENTION' $permanentJob.nextAction 'permanent: no blind retry is scheduled'
    Assert-Equal 'bad-bundle' (@($permanentJob.failedBundles) -join ',') 'permanent: failed bundle is durable'
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $permanentRoot -TxnId 'TXN-PERMANENT' `
        -WorkerId 'permanent-worker' -Now $t0.AddSeconds(1) -Handler $permanentHandler
    Assert-Equal 1 $permanentCalls['count'] 'permanent: terminal failure replay does not rerun the handler'

    # ---------------------------------------------------- active lease, expiry takeover and stale fencing
    # Contract: a heartbeat lease expires after 60 seconds. All times are injected; no sleep is used.
    $leaseRoot = Join-Path $tmp 'lease'
    $null = New-SupervisorFixture -QueueRoot $leaseRoot -TxnId 'TXN-LEASE' -Now $t0
    $leaseCalls = @{ A = 0; B = 0; Stale = 0 }
    $handlerA = {
        param($Context)
        $leaseCalls['A']++
        return @{ outcome = 'continue'; checkpoint = @{ owner = 'A' }; nextAction = 'CONTINUE' }
    }.GetNewClosure()
    $handlerB = {
        param($Context)
        $leaseCalls['B']++
        return @{ outcome = 'continue'; checkpoint = @{ owner = 'B' }; nextAction = 'CONTINUE' }
    }.GetNewClosure()
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $leaseRoot -TxnId 'TXN-LEASE' `
        -WorkerId 'worker-A' -Now $t0 -Handler $handlerA
    $leaseA = Read-SupervisorJob -QueueRoot $leaseRoot -TxnId 'TXN-LEASE'
    $activeLeaseError = $null
    try {
        $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $leaseRoot -TxnId 'TXN-LEASE' `
            -WorkerId 'worker-B' -Now $t0.AddSeconds(1) -Handler $handlerB
    } catch { $activeLeaseError = $_.Exception.Message }
    Assert-Match ([string]$activeLeaseError) 'lease|worker|fencing' 'lease: a second worker is refused during an active lease'
    Assert-Equal 0 $leaseCalls['B'] 'lease: refused worker never invokes its handler'
    $leaseStillA = Read-SupervisorJob -QueueRoot $leaseRoot -TxnId 'TXN-LEASE'
    Assert-Equal 'worker-A' $leaseStillA.workerId 'lease: active owner is unchanged'
    Assert-Equal $leaseA.fencingToken $leaseStillA.fencingToken 'lease: refused contender cannot advance fencing'

    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $leaseRoot -TxnId 'TXN-LEASE' `
        -WorkerId 'worker-B' -Now $t0.AddSeconds(61) -Handler $handlerB
    $leaseB = Read-SupervisorJob -QueueRoot $leaseRoot -TxnId 'TXN-LEASE'
    Assert-Equal 'worker-B' $leaseB.workerId 'takeover: expired lease can be acquired'
    Assert-Equal 1 $leaseCalls['B'] 'takeover: new owner invokes the handler once'
    Assert-True ([int]$leaseB.fencingToken -gt [int]$leaseA.fencingToken) 'takeover: fencing token increases'
    Assert-Equal 'B' $leaseB.checkpoint.owner 'takeover: new owner checkpoint is durable'

    $beforeStale = Get-Content -LiteralPath (Get-SupervisorJobPath -QueueRoot $leaseRoot -TxnId 'TXN-LEASE') -Raw
    $staleError = $null
    $staleHandler = {
        param($Context)
        $leaseCalls['Stale']++
        return @{ outcome = 'continue'; checkpoint = @{ owner = 'stale-A' }; nextAction = 'CONTINUE' }
    }.GetNewClosure()
    try {
        $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $leaseRoot -TxnId 'TXN-LEASE' `
            -WorkerId 'worker-A' -Now $t0.AddSeconds(62) -Handler $staleHandler
    } catch { $staleError = $_.Exception.Message }
    Assert-Match ([string]$staleError) 'lease|worker|fencing|stale' 'fencing: stale owner is rejected after takeover'
    Assert-Equal 0 $leaseCalls['Stale'] 'fencing: stale owner cannot run its handler'
    $afterStale = Get-Content -LiteralPath (Get-SupervisorJobPath -QueueRoot $leaseRoot -TxnId 'TXN-LEASE') -Raw
    Assert-Equal $beforeStale $afterStale 'fencing: stale owner cannot overwrite durable state'

    # ---------------------------------------------------- malformed durable state fails closed
    $corruptRoot = Join-Path $tmp 'corrupt'
    $corruptPath = New-SupervisorFixture -QueueRoot $corruptRoot -TxnId 'TXN-CORRUPT' -Now $t0
    Set-Content -LiteralPath $corruptPath -Value '{broken-json' -Encoding utf8
    $corruptBefore = Get-Content -LiteralPath $corruptPath -Raw
    $corruptCalls = @{ count = 0 }
    $corruptError = $null
    try {
        $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $corruptRoot -TxnId 'TXN-CORRUPT' `
            -WorkerId 'corrupt-worker' -Now $t0 -Handler {
                param($Context)
                $corruptCalls['count']++
                return @{ outcome = 'success' }
            }.GetNewClosure()
    } catch { $corruptError = $_.Exception.Message }
    Assert-Match ([string]$corruptError) 'json|parse|corrupt|schema' 'corrupt: malformed job is an explicit error'
    Assert-Equal 0 $corruptCalls['count'] 'corrupt: malformed job never reaches business logic'
    Assert-Equal $corruptBefore (Get-Content -LiteralPath $corruptPath -Raw) 'corrupt: fail-closed read does not rewrite evidence'

    # ---------------------------------------------------- intent without acknowledgement is recoverable ATTENTION
    # 'unacknowledged' deterministically models a worker dying after its external commit intent
    # but before the supervisor receives/records an acknowledgement. It is not exactly-once success.
    $crashRoot = Join-Path $tmp 'crash'
    $null = New-SupervisorFixture -QueueRoot $crashRoot -TxnId 'TXN-CRASH' -Now $t0
    $crashEffectPath = Join-Path $tmp 'crash-effects.txt'
    $crashHandler = {
        param($Context)
        Add-Content -LiteralPath $crashEffectPath -Value 'intent-commit-1'
        return @{
            outcome = 'unacknowledged'
            intentId = 'commit-1'
            checkpoint = @{ intentId = 'commit-1' }
            committedEnabledBundles = @('bundle-a')
            lastStep = 'commit'
            error = 'worker exited before acknowledgement'
        }
    }.GetNewClosure()
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $crashRoot -TxnId 'TXN-CRASH' `
        -WorkerId 'crash-worker' -Now $t0 -Handler $crashHandler
    $crashJob = Read-SupervisorJob -QueueRoot $crashRoot -TxnId 'TXN-CRASH'
    Assert-Equal 'ATTENTION' $crashJob.state 'unacknowledged: ambiguous outcome enters ATTENTION'
    Assert-Equal $false $crashJob.terminal 'unacknowledged: ambiguous outcome is not terminal success'
    Assert-Equal $true $crashJob.intervention 'unacknowledged: intervention flag is set'
    Assert-Equal 'RECOVER' $crashJob.nextAction 'unacknowledged: durable nextAction is RECOVER'
    Assert-Equal $true $crashJob.recoverable 'unacknowledged: job is explicitly recoverable'
    Assert-Equal 'at-least-once' $crashJob.deliveryGuarantee 'unacknowledged: no exactly-once claim is made'

    $recoveryObserved = @{}
    $recoveryHandler = {
        param($Context)
        $recoveryObserved['intentId'] = $Context.checkpoint.intentId
        return @{
            outcome = 'success'
            recoveryOf = 'commit-1'
            checkpoint = @{ intentId = 'commit-1'; reconciled = $true }
            committedEnabledBundles = @('bundle-a')
            lastStep = 'commit'
            nextAction = 'NONE'
        }
    }.GetNewClosure()
    $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $crashRoot -TxnId 'TXN-CRASH' `
        -WorkerId 'recovery-worker' -Now $t0.AddSeconds(61) -Handler $recoveryHandler
    $recoveredJob = Read-SupervisorJob -QueueRoot $crashRoot -TxnId 'TXN-CRASH'
    Assert-Equal 'commit-1' $recoveryObserved['intentId'] 'recovery: handler can inspect the durable intent'
    Assert-Equal 'SUCCEEDED' $recoveredJob.state 'recovery: reconciled intent can converge to success'
    Assert-Equal $true $recoveredJob.terminal 'recovery: reconciled job is terminal'
    Assert-Equal 1 @(Get-Content -LiteralPath $crashEffectPath).Count 'recovery: reconciliation does not repeat the external intent'
} catch {
    Assert-True $false "unhandled supervisor-queue test error: $($_.Exception.Message)"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL supervisor-queue: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS supervisor-queue: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
