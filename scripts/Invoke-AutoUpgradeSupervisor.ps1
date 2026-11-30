# T6-R1 external supervisor entry point.
#
# This launcher exits after detaching the worker. The worker imports
# AutoUpgrade.Supervisor.psm1 and owns queue/<txnId>/job.json. It never accepts
# web tokens/cookies and persists intervention evidence for the next scan.
#
# Durable identity: the queue record, not the launcher's command line, is the
# source of truth. Resume restores profile/kind/payload from job.json, so an
# omitted -Kind cannot silently downgrade a live intent to the noop fixture.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$QueueRoot,
    [Parameter(Mandatory = $true)][string]$TxnId,
    [string]$WorkerId = ('supervisor-' + [guid]::NewGuid().ToString('n')),
    [string]$Profile = 'web',
    [string]$DshHome,
    [string]$DshCommand,
    [string]$CandidatePackageRoot,
    [string]$FixtureProfile,
    [string]$TransactionRecordPath,
    [string]$ProfilePath,
    [int]$TimeoutSeconds = 1800,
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
$liveModule = Join-Path $PSScriptRoot 'lib\AutoUpgrade.LiveActivation.psm1'
$webAdapterModule = Join-Path $PSScriptRoot 'lib\AutoUpgrade.WebHostAdapter.psm1'
$gatesModule = Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1'
$coreModule = Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1'
$evidenceModule = Join-Path $PSScriptRoot 'lib\AutoUpgrade.Evidence.psm1'

function Get-SupervisorJobRecord {
    $path = Join-Path (Join-Path (Join-Path ([System.IO.Path]::GetFullPath($QueueRoot)) 'queue') $TxnId) 'job.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable)
    } catch {
        throw "supervisor: job.json for '$TxnId' is not readable: $($_.Exception.Message)"
    }
}

function Get-SupervisorPayloadValue {
    param([object]$Job, [string]$Name)
    if ($null -eq $Job) { return $null }
    if ($Job -is [System.Collections.IDictionary]) {
        if (-not $Job.Contains('payload') -or $null -eq $Job['payload']) { return $null }
        $payload = $Job['payload']
        if ($payload -is [System.Collections.IDictionary]) {
            if ($payload.Contains($Name)) { return $payload[$Name] }
            return $null
        }
        $property = $payload.PSObject.Properties[$Name]
        if ($null -ne $property) { return $property.Value }
        return $null
    }
    return $null
}

function Build-SupervisorPayload {
    $payload = @{
        fixtureMode          = $FixtureMode
        candidatePackageRoot = $CandidatePackageRoot
        fixtureProfile       = $FixtureProfile
        transactionRecordPath = $TransactionRecordPath
        profilePath          = $ProfilePath
        dshHome              = $DshHome
        dshCommand           = $DshCommand
        timeoutSeconds       = $TimeoutSeconds
    }
    # Optional routing hints must be absent, not null: a resumed worker rebuilds the
    # payload and the durable identity check compares it value for value.
    if ([string]::IsNullOrWhiteSpace($TransactionRecordPath)) { $payload.Remove('transactionRecordPath') }
    if ([string]::IsNullOrWhiteSpace($ProfilePath)) { $payload.Remove('profilePath') }
    return $payload
}

function Invoke-SupervisorWorker {
    param([switch]$SingleStep)

    # The durable record wins over CLI defaults: a resumed worker must execute the
    # intent that was persisted, not the launcher's ambient parameters.
    $persisted = Get-SupervisorJobRecord
    if ($null -ne $persisted) {
        $script:Kind = [string]$persisted.kind
        $script:Profile = [string]$persisted.profile
        $payloadHome = Get-SupervisorPayloadValue -Job $persisted -Name 'dshHome'
        if ($null -ne $payloadHome) { $script:DshHome = [string]$payloadHome }
        $payloadDsh = Get-SupervisorPayloadValue -Job $persisted -Name 'dshCommand'
        if ($null -ne $payloadDsh) { $script:DshCommand = [string]$payloadDsh }
        $payloadCandidate = Get-SupervisorPayloadValue -Job $persisted -Name 'candidatePackageRoot'
        if ($null -ne $payloadCandidate) { $script:CandidatePackageRoot = [string]$payloadCandidate }
        $payloadFixture = Get-SupervisorPayloadValue -Job $persisted -Name 'fixtureProfile'
        if ($null -ne $payloadFixture) { $script:FixtureProfile = [string]$payloadFixture }
        $payloadMode = Get-SupervisorPayloadValue -Job $persisted -Name 'fixtureMode'
        if ($null -ne $payloadMode) { $script:FixtureMode = [string]$payloadMode }
        $payloadRecord = Get-SupervisorPayloadValue -Job $persisted -Name 'transactionRecordPath'
        if ($null -ne $payloadRecord) { $script:TransactionRecordPath = [string]$payloadRecord }
        $payloadProfilePath = Get-SupervisorPayloadValue -Job $persisted -Name 'profilePath'
        if ($null -ne $payloadProfilePath) { $script:ProfilePath = [string]$payloadProfilePath }
        $payloadTimeout = Get-SupervisorPayloadValue -Job $persisted -Name 'timeoutSeconds'
        if ($null -ne $payloadTimeout -and [string]$payloadTimeout -ne '') { $script:TimeoutSeconds = [int]$payloadTimeout }
    }

    $payload = Build-SupervisorPayload
    $null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId $TxnId -Profile $script:Profile -Kind $script:Kind -Payload $payload
    $workerKind = $script:Kind
    $workerFixtureMode = $script:FixtureMode
    $workerDshHome = $script:DshHome
    $workerFixtureProfile = $script:FixtureProfile
    $workerCandidateRoot = $script:CandidatePackageRoot
    $workerDshCommand = $script:DshCommand
    $workerTimeoutSeconds = $script:TimeoutSeconds
    $workerProfile = $script:Profile
    $workerTransactionRecordPath = $script:TransactionRecordPath
    $workerProfilePath = $script:ProfilePath
    $workerTxnId = $TxnId
    $workerQueueRoot = $QueueRoot
    $transactionModule = Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1'
    $artifactsModule = Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1'
    $handler = {
        param($Context)
        if ($workerKind -eq 'live') {
            Import-Module $liveModule -Force -Global
            Import-Module $webAdapterModule -Force -Global
            Import-Module $gatesModule -Force -Global
            Import-Module $coreModule -Force -Global
            Import-Module $transactionModule -Force -Global
            Import-Module $evidenceModule -Force -Global
            Import-Module $artifactsModule -Force -Global
            # Production entry (for example the real-Web acceptance launcher) names only
            # the durable queue and transaction id; the journal record is resolved from
            # that queue. Explicit paths remain supported for controlled harnesses.
            $recordPath = [string]$workerTransactionRecordPath
            if ([string]::IsNullOrWhiteSpace($recordPath)) {
                $candidateRecord = Join-Path (Join-Path $workerQueueRoot 'tx') "$workerTxnId.json"
                if (Test-Path -LiteralPath $candidateRecord -PathType Leaf) { $recordPath = $candidateRecord }
            }
            if (-not [string]::IsNullOrWhiteSpace($recordPath)) {
                # The verified transaction journal is the only source of the candidate
                # core and of the rollback bytes; no caller-supplied core path is used.
                $recordPath = [System.IO.Path]::GetFullPath($recordPath)
                if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
                    return @{ outcome = 'permanent'; error = 'live supervisor transaction record is missing'; lastStep = 'live-validation'; failedBundles = @() }
                }
                $record = Read-TransactionRecord -Path $recordPath
                if ([string]$record.targetKind -ne 'core' -or [string]$record.phase -ne 'promoted') {
                    return @{
                        outcome = 'permanent'
                        error = "live supervisor requires a promoted core transaction; got '$($record.targetKind)'/'$($record.phase)'"
                        lastStep = 'live-validation'; failedBundles = @()
                    }
                }
                if ([string]$record.txnId -cne [string]$workerTxnId) {
                    return @{ outcome = 'permanent'; error = 'live supervisor job txn does not match the transaction record'; lastStep = 'live-validation'; failedBundles = @() }
                }
                if ([string]$record.profile -cne [string]$workerProfile) {
                    return @{ outcome = 'permanent'; error = 'live supervisor job profile does not match the transaction record'; lastStep = 'live-validation'; failedBundles = @() }
                }
                $profilePath = [string]$workerProfilePath
                if ([string]::IsNullOrWhiteSpace($profilePath)) {
                    # The durable transaction lives at <DSH_HOME>/auto-upgrade/tx, so the
                    # profile home is derivable from the journal itself. A production
                    # launcher that names only the queue and txn id must not depend on the
                    # caller's DSH_HOME environment (a detached worker may not inherit it).
                    $recordDataDir = Split-Path -Parent (Split-Path -Parent ([string]$record.recordPath))
                    $recordHome = Split-Path -Parent $recordDataDir
                    if (-not [string]::IsNullOrWhiteSpace($recordHome)) {
                        $profilePath = Join-Path (Join-Path $recordHome 'profiles') $workerProfile
                    }
                }
                if ([string]::IsNullOrWhiteSpace($profilePath)) {
                    return @{ outcome = 'permanent'; error = 'live supervisor cannot resolve the target profile path'; lastStep = 'live-validation'; failedBundles = @() }
                }
                $profilePath = [System.IO.Path]::GetFullPath($profilePath)
                if (-not (Test-Path -LiteralPath $profilePath -PathType Container)) {
                    return @{ outcome = 'permanent'; error = 'live supervisor profile path is invalid'; lastStep = 'live-validation'; failedBundles = @() }
                }
                $livePath = [System.IO.Path]::GetFullPath([string]$record.livePath)
                if (-not (Test-Path -LiteralPath $livePath -PathType Container)) {
                    return @{ outcome = 'permanent'; error = 'live supervisor transaction live core is missing'; lastStep = 'live-validation'; failedBundles = @() }
                }
                $home = Split-Path -Parent (Split-Path -Parent $profilePath)
                $resolvedHost = Resolve-AutoUpgradeHostDescriptor -DshHome $home -DshCommand $workerDshCommand
                if ($null -eq $resolvedHost -or [string]::IsNullOrWhiteSpace([string]$resolvedHost.executable)) {
                    return @{ outcome = 'permanent'; error = 'live supervisor cannot resolve the promotion host'; lastStep = 'live-validation'; failedBundles = @() }
                }
                $hostProblems = @(Get-AutoUpgradeVerificationHostProblems -Record $record -HostDescriptor $resolvedHost -UsePromotionIdentity)
                if ($hostProblems.Count -gt 0) {
                    return @{
                        outcome = 'permanent'; lastStep = 'live-validation'; failedBundles = @()
                        error = "live supervisor host does not match the promotion identity: $($hostProblems -join '; ')"
                    }
                }
                $dsh = [string]$resolvedHost.executable
                $manifest = Get-Content -LiteralPath (Join-Path $profilePath 'package.json') -Raw | ConvertFrom-Json
                $bundles = @($manifest.dsh.profile.bundles)
                if ($bundles.Count -eq 0) {
                    return @{ outcome = 'permanent'; error = 'live profile has no dsh.profile.bundles'; lastStep = 'live-validation'; failedBundles = @() }
                }
                $configText = Get-AutoUpgradeConfigText -DshCommand $dsh -Profile $workerProfile -DshHome $home -TimeoutMs 120000
                $policy = Get-AutoUpgradeConfig -DshHome $home
                $adapter = New-AutoUpgradeWebHostAdapter -DshCommand $dsh -DshHome $home -Profile $workerProfile -ProfilePath $profilePath -ConfigText $configText -Bundles $bundles -TimeoutSeconds ([Math]::Min($workerTimeoutSeconds, 120))
                $journalPath = Join-Path (Split-Path -Parent (Split-Path -Parent ([string]$record.recordPath))) 'journal.jsonl'
                $rollback = {
                    param($RollbackContext)
                    # A host that could not be rolled back must not reach the transaction: the
                    # file-level rename would then hide the surviving host behind a "rolled back"
                    # record. Each failure is returned, not thrown, so the caller keeps the
                    # structured reason instead of a generic handler error.
                    function Read-RollbackOk {
                        param($Value)
                        if ($null -eq $Value) { return $false }
                        if ($Value -is [System.Collections.IDictionary]) {
                            return ($Value.Contains('ok') -and [bool]$Value['ok'])
                        }
                        $property = $Value.PSObject.Properties['ok']
                        return ($null -ne $property -and [bool]$property.Value)
                    }
                    function Read-RollbackError {
                        param($Value)
                        if ($null -eq $Value) { return '' }
                        if ($Value -is [System.Collections.IDictionary]) {
                            if ($Value.Contains('error')) { return [string]$Value['error'] }
                            return ''
                        }
                        $property = $Value.PSObject.Properties['error']
                        if ($null -ne $property) { return [string]$property.Value }
                        return ''
                    }
                    $adapterResult = $null
                    try {
                        $adapterResult = & $adapter.RollbackCore $RollbackContext
                    } catch {
                        return [pscustomobject]@{
                            ok = $false; stage = 'adapter'
                            error = "host rollback failed: $($_.Exception.Message)"
                        }
                    }
                    if (-not (Read-RollbackOk -Value $adapterResult)) {
                        $detail = Read-RollbackError -Value $adapterResult
                        if ([string]::IsNullOrWhiteSpace($detail)) { $detail = 'host rollback did not report success' }
                        return [pscustomobject]@{ ok = $false; stage = 'adapter'; error = "host rollback failed: $detail" }
                    }
                    try {
                        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
                    } catch {
                        return [pscustomobject]@{
                            ok = $false; stage = 'transaction'
                            error = "transaction rollback failed: $($_.Exception.Message)"
                        }
                    }
                    [pscustomobject]@{ ok = $true; stage = 'complete' }
                }.GetNewClosure()
                $result = Invoke-AutoUpgradeLiveStagedActivation -ConfigText $configText -Bundles $bundles -BatchSize ([int]$policy.rollout.batchSize) `
                    -CommitEnabledSet $adapter.CommitEnabledSet -StopHost $adapter.StopHost -StartHost $adapter.StartHost `
                    -ProbeHost $adapter.ProbeHost -RollbackCore $rollback -DetectConcurrentHost $adapter.DetectConcurrentHost
                $state = [string]$result.terminal
                if ($state -in @('committed', 'committed-degraded')) {
                    $candidateVersion = ''
                    try {
                        $liveManifest = Join-Path $livePath 'package.json'
                        if (Test-Path -LiteralPath $liveManifest -PathType Leaf) {
                            $candidateVersion = [string](Get-Content -LiteralPath $liveManifest -Raw | ConvertFrom-Json).version
                        }
                    } catch { }
                    $finalHost = $null
                    $finalEvidence = $null
                    try { $finalEvidence = & $adapter.FinalHostEvidence @{ phase = $state } } catch { }
                    if ($null -eq $finalEvidence -or [int]$finalEvidence.processId -le 0 -or $null -eq $finalEvidence.rpc) {
                        return @{
                            outcome = 'attention'; lastStep = 'live-activation'; nextAction = 'INTERVENTION'
                            error = 'live activation succeeded but the final host evidence is unavailable'
                            committedEnabledBundles = @($result.committedEnabledBundles); failedBundles = @($result.failedBundles)
                            checkpoint = @{ phase = $state; reasonCode = 'FINAL_HOST_EVIDENCE_MISSING' }
                        }
                    }
                    try {
                        $finalHost = [pscustomobject]@{
                            version   = $candidateVersion
                            processId = [int]$finalEvidence.processId
                            port      = [int]$finalEvidence.port
                            rpc       = $finalEvidence.rpc
                        }
                        $now = (Get-Date).ToString('o')
                        $activation = [pscustomobject]@{
                            enabledBundles = @($result.committedEnabledBundles)
                            failedBundles  = @($result.failedBundles)
                            finalHost      = [pscustomobject]@{
                                pid                = [int]$finalEvidence.processId
                                startedAt          = $now
                                executable         = [string]$resolvedHost.executable
                                hostIdentityDigest = [string]$record.promotionHostIdentityDigest
                            }
                            liveRpc        = [pscustomobject]@{
                                ok      = [bool]$finalEvidence.rpc.ok
                                status  = if ([bool]$finalEvidence.rpc.ok) { 'passed' } else { 'failed' }
                                entries = @($finalEvidence.rpc.entries)
                            }
                        }
                        if (-not [bool]$activation.liveRpc.ok) { throw 'final live RPC probe did not pass' }
                        $reference = Write-AutoUpgradeLiveActivationAttestation -Record $record -DshHome $home `
                            -HostDescriptor $resolvedHost -Activation $activation -Now $now
                        $recordWithEvidence = Add-AutoUpgradeAttestationReference -Record $record -Reference $reference -JournalPath $journalPath
                        $committed = Complete-Transaction -Record $recordWithEvidence -JournalPath $journalPath -HostDescriptor $resolvedHost
                        if ([string]$committed.phase -ne 'committed') {
                            throw "transaction did not commit after live activation: $($committed.phase)"
                        }
                        # The transaction is terminal now: release the profile so the next
                        # upgrade does not see a phantom owner. A failure here must not
                        # turn a successful commit into an intervention.
                        try { $null = Clear-AutoUpgradeActiveTransaction -DshHome $home -TxnId ([string]$record.txnId) } catch { }
                    } catch {
                        return @{
                            outcome = 'attention'; lastStep = 'live-commit'; nextAction = 'INTERVENTION'
                            error = "live activation evidence or Commit failed: $($_.Exception.Message)"
                            committedEnabledBundles = @($result.committedEnabledBundles); failedBundles = @($result.failedBundles)
                            checkpoint = @{ phase = $state; reasonCode = 'LIVE_COMMIT_FAILED' }
                        }
                    }
                    return @{
                        outcome = 'success'; terminalState = $state; lastStep = 'live-commit'; nextAction = 'NONE'
                        committedEnabledBundles = @($result.committedEnabledBundles); failedBundles = @($result.failedBundles)
                        candidateVersion = $candidateVersion; finalHost = $finalHost
                        checkpoint = @{ phase = $state; reasonCode = [string]$result.reasonCode; probes = @($result.probes).Count }
                    }
                }
                if ($state -eq 'rolled-back') {
                    try { $null = Clear-AutoUpgradeActiveTransaction -DshHome $home -TxnId ([string]$record.txnId) } catch { }
                    return @{
                        outcome = 'success'; terminalState = 'rolled-back'; lastStep = 'live-activation'; nextAction = 'NONE'
                        committedEnabledBundles = @(); failedBundles = @($result.failedBundles)
                        checkpoint = @{ phase = $state; reasonCode = [string]$result.reasonCode }
                    }
                }
                return @{
                    outcome = 'attention'; lastStep = 'live-activation'; nextAction = 'INTERVENTION'
                    error = "live activation ended in $state ($($result.reasonCode))"
                    committedEnabledBundles = @($result.committedEnabledBundles); failedBundles = @($result.failedBundles)
                    checkpoint = @{ phase = $state; reasonCode = [string]$result.reasonCode }
                }
            }
            return @{
                outcome = 'permanent'
                error = 'live supervisor requires a durable promoted core transaction; fixture profiles are not a production path'
                lastStep = 'live-validation'
                failedBundles = @()
            }
        }
        if ($workerKind -eq 'noop' -and $workerFixtureMode -eq 'heartbeat') {
            return @{ outcome = 'continue'; checkpoint = @{ fixture = 'heartbeat' }; lastStep = 'heartbeat'; nextAction = 'CONTINUE' }
        }
        if ($workerKind -eq 'noop') {
            return @{ outcome = 'success'; checkpoint = @{ fixture = 'noop' }; lastStep = 'noop'; nextAction = 'NONE' }
        }
        return @{
            outcome = 'permanent'
            error = "supervisor kind '$workerKind' is not implemented by this worker"
            lastStep = 'dispatch'
            failedBundles = @()
        }
    }.GetNewClosure()

    if ($workerKind -eq 'noop' -and $workerFixtureMode -eq 'heartbeat') {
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

function Start-SupervisorDetachedWorker {
    param([hashtable]$WorkerArguments)

    $childArgs = @(
        '-NoProfile', '-File', $PSCommandPath,
        '-Worker', '-Confirm',
        '-QueueRoot', $QueueRoot,
        '-TxnId', $TxnId,
        '-WorkerId', $WorkerId
    )
    foreach ($key in $WorkerArguments.Keys) {
        $value = $WorkerArguments[$key]
        if ($null -eq $value) { continue }
        if ($value -is [bool]) { if ($value) { $childArgs += "-$key" }; continue }
        if ($value -is [int] -and $key -eq 'TimeoutSeconds' -and $value -eq 1800) { continue }
        if ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) { continue }
        $childArgs += @("-$key", [string]$value)
    }
    $argumentLine = ($childArgs | ForEach-Object { ConvertTo-SupervisorArgument -Value $_ }) -join ' '
    $commandLine = "pwsh $argumentLine"
    $startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
    $created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine               = $commandLine
        CurrentDirectory          = $PSScriptRoot
        ProcessStartupInformation = $startup
    }
    if ([int]$created.ReturnValue -ne 0) {
        throw "supervisor: failed to create detached worker (Win32_Process.Create=$($created.ReturnValue))"
    }
    return [int]$created.ProcessId
}

function Wait-SupervisorWorkerPid {
    param([int]$PreviousPid, [int]$ChildPid, [int]$TimeoutSeconds = 10)
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $jobPath = Join-Path (Join-Path (Join-Path ([System.IO.Path]::GetFullPath($QueueRoot)) 'queue') $TxnId) 'job.json'
    while ([datetime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $jobPath -PathType Leaf) {
            try {
                $job = Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json
                $pidNow = [int]$job.workerPid
                if ($pidNow -gt 0 -and $pidNow -ne $PreviousPid) { return $pidNow }
            } catch { }
        }
        if ($ChildPid -gt 0 -and -not (Get-Process -Id $ChildPid -ErrorAction SilentlyContinue)) { return 0 }
        Start-Sleep -Milliseconds 100
    }
    return 0
}

# Approval is checked before any privileged branch: -Worker is a worker launch,
# not a read-only queue inspection.
if (-not $Confirm) {
    Write-Error 'supervisor: -Confirm is required before starting or resuming a worker' -ErrorAction Stop
    exit 3
}

if ($Worker) {
    Invoke-SupervisorWorker -SingleStep:([bool]$Once)
    exit 0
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
    $job = Get-SupervisorJobRecord
    if ($null -eq $job) {
        Write-Error "supervisor: cannot resume missing job '$TxnId'" -ErrorAction Stop
        exit 1
    }
    # An explicit CLI identity must agree with the durable record; omitted values
    # are restored from job.json instead of the launcher defaults.
    if ($PSBoundParameters.ContainsKey('Kind') -and [string]$job.kind -ne $Kind) {
        Write-Error "supervisor: Resume -Kind '$Kind' disagrees with durable kind '$($job.kind)'" -ErrorAction Stop
        exit 3
    }
    if ($PSBoundParameters.ContainsKey('Profile') -and [string]$job.profile -ne $Profile) {
        Write-Error "supervisor: Resume -Profile '$Profile' disagrees with durable profile '$($job.profile)'" -ErrorAction Stop
        exit 3
    }
    $restored = @{
        Profile             = [string]$job.profile
        Kind                = [string]$job.kind
        DshHome             = Get-SupervisorPayloadValue -Job $job -Name 'dshHome'
        DshCommand          = Get-SupervisorPayloadValue -Job $job -Name 'dshCommand'
        CandidatePackageRoot = Get-SupervisorPayloadValue -Job $job -Name 'candidatePackageRoot'
        FixtureProfile      = Get-SupervisorPayloadValue -Job $job -Name 'fixtureProfile'
        TransactionRecordPath = Get-SupervisorPayloadValue -Job $job -Name 'transactionRecordPath'
        ProfilePath         = Get-SupervisorPayloadValue -Job $job -Name 'profilePath'
        FixtureMode         = Get-SupervisorPayloadValue -Job $job -Name 'fixtureMode'
        TimeoutSeconds      = Get-SupervisorPayloadValue -Job $job -Name 'timeoutSeconds'
    }
    # A resumed worker is the same logical owner: it keeps the durable worker id,
    # which is what lets a crashed worker's unexpired lease be reclaimed without a
    # second owner racing it. A brand-new worker still has to wait or take over.
    if (-not $PSBoundParameters.ContainsKey('WorkerId') -and -not [string]::IsNullOrWhiteSpace([string]$job.workerId)) {
        $WorkerId = [string]$job.workerId
    }
    if ($Once) { $restored['Once'] = $true }
    $previousPid = [int]$job.workerPid
    $childPid = 0
    try {
        $childPid = Start-SupervisorDetachedWorker -WorkerArguments $restored
    } catch {
        Write-Error "$($_.Exception.Message)" -ErrorAction Stop
        exit 1
    }
    $newPid = Wait-SupervisorWorkerPid -PreviousPid $previousPid -ChildPid $childPid -TimeoutSeconds 10
    if ($newPid -le 0) {
        Write-Error 'supervisor: resumed worker did not persist a replacement workerPid within 10 seconds' -ErrorAction Stop
        exit 1
    }
    if ($Once) {
        # A single resumed step is synchronous from the launcher's point of view:
        # callers may read the durable outcome as soon as Resume returns.
        $deadline = [datetime]::UtcNow.AddSeconds(120)
        while ([datetime]::UtcNow -lt $deadline) {
            if (-not (Get-Process -Id $childPid -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 100
        }
    }
    exit 0
}

$payload = Build-SupervisorPayload
$null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId $TxnId -Profile $Profile -Kind $Kind -Payload $payload
$childArgs = @{
    Profile              = $Profile
    Kind                 = $Kind
    DshHome              = $DshHome
    DshCommand           = $DshCommand
    CandidatePackageRoot = $CandidatePackageRoot
    FixtureProfile       = $FixtureProfile
    TransactionRecordPath = $TransactionRecordPath
    ProfilePath          = $ProfilePath
    FixtureMode          = $FixtureMode
    TimeoutSeconds       = $TimeoutSeconds
}
if ($Once) { $childArgs['Once'] = $true }
try {
    $childPid = Start-SupervisorDetachedWorker -WorkerArguments $childArgs
} catch {
    Write-Error "$($_.Exception.Message)" -ErrorAction Stop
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
    if ($childPid -gt 0 -and -not (Get-Process -Id $childPid -ErrorAction SilentlyContinue)) {
        Write-Error 'supervisor: detached worker exited before persisting its workerPid' -ErrorAction Stop
        exit 1
    }
    Start-Sleep -Milliseconds 100
}
Write-Error 'supervisor: detached worker did not persist a workerPid within 10 seconds' -ErrorAction Stop
exit 1

