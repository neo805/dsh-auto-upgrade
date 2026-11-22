# Durable supervisor queue for auto-upgrade.
#
# The queue is deliberately outside the DSH host process. A job is a single
# `queue/<txnId>/job.json` record; every transition is written atomically under
# a per-job mutex. The lease is a 60 second heartbeat window, and the fencing
# token prevents an expired worker from overwriting its successor.
#
# Execution never holds the job mutex across the handler: ownership is reserved
# (and leased) under the mutex, the mutex is released, the handler runs under a
# profile-scoped lease, and the result is only committed when the worker still
# owns the exact fencing token it reserved. A late worker therefore fails the
# compare-and-swap instead of rewriting its successor's checkpoint.
Set-StrictMode -Version Latest

$script:SupervisorSchemaVersion = 1
$script:SupervisorLeaseSeconds = 60
$script:SupervisorProfileLeaseSeconds = 300
# The process start time is the half of "who owns this lease" that a pid cannot forge.
$script:SupervisorProcessStartedAt = try {
    (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().ToString('o')
} catch { $null }
$script:SupervisorRequiredFields = @(
    'schemaVersion', 'txnId', 'profile', 'kind', 'revision', 'state', 'workerId',
    'heartbeat', 'fencingToken', 'attempt', 'committedEnabledBundles', 'failedBundles',
    'lastStep', 'nextAction', 'terminal', 'intervention', 'payload', 'checkpoint',
    'recoverable', 'deliveryGuarantee'
)

function Get-SupervisorOptional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Assert-SupervisorIdentifier {
    param([string]$Value, [string]$Label)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
        throw "supervisor: invalid $Label '$Value'"
    }
}

function Get-SupervisorJobPath {
    param([string]$QueueRoot, [string]$TxnId)
    Assert-SupervisorIdentifier -Value $TxnId -Label 'txnId'
    $root = [System.IO.Path]::GetFullPath($QueueRoot)
    return (Join-Path (Join-Path (Join-Path $root 'queue') $TxnId) 'job.json')
}

function ConvertTo-SupervisorUtcText {
    param([object]$Value)
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) {
            $Value = [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
        }
        return $Value.ToUniversalTime().ToString('o')
    }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime().ToString('o') }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
        return $parsed.ToUniversalTime().ToString('o')
    }
    throw "supervisor: invalid timestamp '$Value'"
}

function ConvertTo-SupervisorUtcTime {
    param([object]$Value)
    if ($Value -is [datetime]) {
        # ConvertFrom-Json may materialize an ISO timestamp as Unspecified while
        # preserving the UTC clock value. The queue always writes UTC.
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) {
            return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
        }
        return $Value.ToUniversalTime()
    }
    return [datetime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function ConvertTo-SupervisorCanonical {
    # Deterministic JSON used only for identity comparison of a re-submitted intent.
    param([object]$Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [string]) { return (ConvertTo-Json -InputObject $Value -Compress) }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = foreach ($key in @($Value.Keys | Sort-Object { [string]$_ })) {
            '{0}:{1}' -f (ConvertTo-Json -InputObject ([string]$key) -Compress), (ConvertTo-SupervisorCanonical -Value $Value[$key])
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [pscustomobject]) {
        $parts = foreach ($property in @($Value.PSObject.Properties | Sort-Object Name)) {
            '{0}:{1}' -f (ConvertTo-Json -InputObject $property.Name -Compress), (ConvertTo-SupervisorCanonical -Value $property.Value)
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = foreach ($item in $Value) { ConvertTo-SupervisorCanonical -Value $item }
        return '[' + ($parts -join ',') + ']'
    }
    return (ConvertTo-Json -InputObject $Value -Compress)
}

function Assert-SupervisorSafePayload {
    param([object]$Value, [string]$Path = 'payload')
    if ($null -eq $Value) { return }
    if ($Value -is [string]) {
        # A URL or connection string must not smuggle a credential past the key check.
        if ($Value -match '(?i)([?&;,\s])(token|access_token|refresh_token|secret|password|passwd|credential|api[_-]?key|private[_-]?key|authorization)=') {
            throw "supervisor payload: sensitive value at '$Path' is not allowed"
        }
        return
    }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.Keys) {
            $name = [string]$key
            if ($name -match '(?i)(token|secret|password|passwd|credential|cookie|authorization|api[_-]?key|private[_-]?key|access[_-]?key)') {
                throw "supervisor payload: sensitive field '$name' is not allowed"
            }
            Assert-SupervisorSafePayload -Value $Value[$key] -Path "$Path.$name"
        }
        return
    }
    if ($Value -is [pscustomobject]) {
        foreach ($property in $Value.PSObject.Properties) {
            if ($property.Name -match '(?i)(token|secret|password|passwd|credential|cookie|authorization|api[_-]?key|private[_-]?key|access[_-]?key)') {
                throw "supervisor payload: sensitive field '$($property.Name)' is not allowed"
            }
            Assert-SupervisorSafePayload -Value $property.Value -Path "$Path.$($property.Name)"
        }
        return
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $index = 0
        foreach ($item in $Value) {
            Assert-SupervisorSafePayload -Value $item -Path "$Path[$index]"
            $index++
        }
    }
}

function Read-SupervisorJobFile {
    param([string]$Path)
    try {
        $job = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "supervisor: job.json invalid JSON at '$Path': $($_.Exception.Message)"
    }
    if ($null -eq $job -or $job -isnot [pscustomobject]) {
        throw "supervisor: job.json must contain an object at '$Path'"
    }
    $names = @($job.PSObject.Properties.Name)
    foreach ($field in $script:SupervisorRequiredFields) {
        if ($names -notcontains $field) { throw "supervisor: job.json is missing field '$field'" }
    }
    # Optional delivery evidence is added by newer workers; older durable jobs must
    # remain readable and become writable once a worker records the evidence.
    foreach ($field in @('candidateVersion', 'finalHost', 'interventionRequired', 'workerStartedAt')) {
        if ($names -notcontains $field) {
            $null = $job | Add-Member -NotePropertyName $field -NotePropertyValue $null
            $names += $field
        }
    }
    if ([int]$job.schemaVersion -ne $script:SupervisorSchemaVersion) {
        throw "supervisor: unsupported job schemaVersion '$($job.schemaVersion)'"
    }
    return $job
}

function Write-SupervisorJobFile {
    param([string]$Path, [object]$Job)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        $null = New-Item -ItemType Directory -Force -Path $directory
    }
    $temp = Join-Path $directory ('.job-' + [guid]::NewGuid().ToString('n') + '.tmp')
    $json = $Job | ConvertTo-Json -Depth 20
    $encoding = [System.Text.UTF8Encoding]::new($false)
    try {
        [System.IO.File]::WriteAllText($temp, $json, $encoding)
        Move-Item -LiteralPath $temp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
}

function Enter-SupervisorMutex {
    param([string]$Path, [int]$TimeoutSeconds = 10)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Path.ToLowerInvariant())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') }
    finally { $sha.Dispose() }
    $mutex = [System.Threading.Mutex]::new($false, "Local\DSHAU-$($hash.Substring(0, 32))")
    try {
        if (-not $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))) {
            throw 'supervisor: timed out waiting for the durable queue lock'
        }
        return $mutex
    } catch {
        $mutex.Dispose()
        throw
    }
}

function Exit-SupervisorMutex {
    param([System.Threading.Mutex]$Mutex)
    if ($null -ne $Mutex) {
        try { $Mutex.ReleaseMutex() } catch { }
        $Mutex.Dispose()
    }
}

function Get-SupervisorProfileLockPath {
    param([string]$QueueRoot, [string]$Profile)
    Assert-SupervisorIdentifier -Value $Profile -Label 'profile'
    $root = [System.IO.Path]::GetFullPath($QueueRoot)
    return (Join-Path (Join-Path $root 'locks') ("profile-$Profile.json"))
}

function Enter-SupervisorProfileLease {
    <#
    .SYNOPSIS  Claim the profile-scoped execution lease before any host side effect.
    .DESCRIPTION  Two distinct transactions can never execute handlers for one
                  profile at the same time. The same transaction may transfer its
                  own profile lease to a successor worker (fencing takeover).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$QueueRoot,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$TxnId,
        [Parameter(Mandatory = $true)][string]$WorkerId,
        [Parameter(Mandatory = $true)][int]$FencingToken,
        [datetime]$Now = [datetime]::UtcNow
    )
    $path = Get-SupervisorProfileLockPath -QueueRoot $QueueRoot -Profile $Profile
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        $null = New-Item -ItemType Directory -Force -Path $directory
    }
    $mutex = Enter-SupervisorMutex -Path $path
    try {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            try {
                $owner = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -ErrorAction Stop
            } catch {
                $owner = $null
            }
            if ($null -ne $owner) {
                $ownerTxn = [string](Get-SupervisorOptional -Object $owner -Name 'txnId')
                $ownerWorker = [string](Get-SupervisorOptional -Object $owner -Name 'workerId')
                $ownerPid = [int](Get-SupervisorOptional -Object $owner -Name 'workerPid')
                $ownerStartedAt = Get-SupervisorOptional -Object $owner -Name 'workerStartedAt'
                $ownerUntil = $null
                $leaseText = Get-SupervisorOptional -Object $owner -Name 'leaseUntil'
                if (-not [string]::IsNullOrWhiteSpace([string]$leaseText)) {
                    $ownerUntil = ConvertTo-SupervisorUtcTime -Value $leaseText
                }
                $live = ($null -ne $ownerUntil -and $Now -lt $ownerUntil)
                # A successor of the *same* transaction may take the profile over: the fencing
                # token, not the lease text, is what stops a predecessor's late side effect.
                # Invoke-AutoUpgradeSupervisorStep already refuses a live holder of the same
                # worker id in another process, so only real succession reaches this point.
                if ($ownerTxn -ne $TxnId) {
                    if ($live) {
                        throw "supervisor: profile '$Profile' is leased by transaction '$ownerTxn' until $($owner.leaseUntil)"
                    }
                    # An expired timestamp is a timeout, not proof of death. A live holder keeps
                    # the profile even after its lease text expires, or two handlers race on the
                    # same host.
                    if (Test-SupervisorProcessIdentityAlive -OwnerPid $ownerPid -StartedAt $ownerStartedAt) {
                        throw "supervisor: profile '$Profile' lease from transaction '$ownerTxn' expired at '$($owner.leaseUntil)' but its worker process $ownerPid is still running; a lease timeout cannot authorise a concurrent successor"
                    }
                }
            }
        }
        $lease = [pscustomobject][ordered]@{
            schemaVersion = 1
            profile       = $Profile
            txnId         = $TxnId
            workerId      = $WorkerId
            fencingToken  = $FencingToken
            workerPid     = $PID
            workerStartedAt = $script:SupervisorProcessStartedAt
            acquiredAt    = (ConvertTo-SupervisorUtcText -Value $Now)
            leaseUntil    = (ConvertTo-SupervisorUtcText -Value $Now.AddSeconds($script:SupervisorProfileLeaseSeconds))
        }
        Write-SupervisorJobFile -Path $path -Job $lease
        return [pscustomobject]@{ path = $path; txnId = $TxnId; workerId = $WorkerId; fencingToken = $FencingToken }
    } finally {
        Exit-SupervisorMutex -Mutex $mutex
    }
}

function Exit-SupervisorProfileLease {
    param([object]$Lease)
    if ($null -eq $Lease) { return }
    $path = [string](Get-SupervisorOptional -Object $Lease -Name 'path')
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $mutex = Enter-SupervisorMutex -Path $path
    try {
        try {
            $owner = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -ErrorAction Stop
        } catch {
            return
        }
        $ownerTxn = [string](Get-SupervisorOptional -Object $owner -Name 'txnId')
        $ownerWorker = [string](Get-SupervisorOptional -Object $owner -Name 'workerId')
        $ownerFencing = [int](Get-SupervisorOptional -Object $owner -Name 'fencingToken')
        if ($ownerTxn -eq [string](Get-SupervisorOptional -Object $Lease -Name 'txnId') -and
            $ownerWorker -eq [string](Get-SupervisorOptional -Object $Lease -Name 'workerId') -and
            $ownerFencing -eq [int](Get-SupervisorOptional -Object $Lease -Name 'fencingToken')) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    } finally {
        Exit-SupervisorMutex -Mutex $mutex
    }
}

function Assert-SupervisorOwnership {
    param([object]$Job, [string]$WorkerId, [int]$FencingToken)
    $currentWorker = [string](Get-SupervisorOptional -Object $Job -Name 'workerId')
    $currentFencing = [int](Get-SupervisorOptional -Object $Job -Name 'fencingToken')
    if ($currentWorker -ne $WorkerId -or $currentFencing -ne $FencingToken) {
        throw "supervisor: worker '$WorkerId' lost the fencing token (current '$currentWorker'/$currentFencing)"
    }
}

function Test-SupervisorProcessIdentityAlive {
    <#
    .SYNOPSIS  Decide whether a recorded pid is still the same live process.
    .DESCRIPTION  A pid alone is not identity: Windows reuses pids. A recorded start
                  time turns the pair into evidence. The current process is not a
                  competitor for its own lease, so it reports false.
    #>
    param([int]$OwnerPid, [AllowNull()]$StartedAt)
    if ($OwnerPid -le 0) { return $false }
    if ($OwnerPid -eq $PID) { return $false }
    try {
        $process = Get-Process -Id $OwnerPid -ErrorAction Stop
    } catch {
        return $false
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$StartedAt)) {
        try {
            if ($process.StartTime.ToUniversalTime().Ticks -ne (ConvertTo-SupervisorUtcTime -Value $StartedAt).Ticks) {
                return $false
            }
        } catch {
            return $false
        }
    }
    return $true
}

function Test-SupervisorOwnerProcessAlive {
    <#
    .SYNOPSIS  Decide whether the reserved worker process still owns the job.
    .DESCRIPTION  A lease is only a timeout, not proof that its holder died. A
                  successor must not run side effects while the recorded worker
                  process still exists. PID reuse is rejected by comparing the
                  recorded process start time when one is available.
    #>
    param([object]$Job)
    return Test-SupervisorProcessIdentityAlive `
        -OwnerPid ([int](Get-SupervisorOptional -Object $Job -Name 'workerPid')) `
        -StartedAt (Get-SupervisorOptional -Object $Job -Name 'workerStartedAt')
}

function Invoke-AutoUpgradeSupervisorAction {
    <#
    .SYNOPSIS  Run one externally visible adapter action under a fencing check.
    .DESCRIPTION  The durable job must still name the caller and its fencing token
                  before the action is invoked. Idempotency remains the adapter's
                  contract: the same key is supplied on every recovery attempt so a
                  repeated external effect can be deduplicated.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$QueueRoot,
        [Parameter(Mandatory = $true)][string]$TxnId,
        [Parameter(Mandatory = $true)][string]$WorkerId,
        [Parameter(Mandatory = $true)][long]$FencingToken,
        [Parameter(Mandatory = $true)][string]$IdempotencyKey,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    Assert-SupervisorIdentifier -Value $WorkerId -Label 'workerId'
    Assert-SupervisorIdentifier -Value $IdempotencyKey -Label 'idempotencyKey'
    $path = Get-SupervisorJobPath -QueueRoot $QueueRoot -TxnId $TxnId
    $mutex = Enter-SupervisorMutex -Path $path
    try {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "supervisor: job '$TxnId' does not exist at '$path'"
        }
        $job = Read-SupervisorJobFile -Path $path
        Assert-SupervisorOwnership -Job $job -WorkerId $WorkerId -FencingToken ([int]$FencingToken)
    } finally {
        Exit-SupervisorMutex -Mutex $mutex
    }
    return (& $Action)
}

function New-AutoUpgradeSupervisorJob {
    <#
    .SYNOPSIS  Create a durable supervisor job or return the identical existing record.
    .DESCRIPTION  Re-using an intent id is not permission to change its profile,
                  kind or payload. A conflicting submission throws without writing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$QueueRoot,
        [Parameter(Mandatory = $true)][string]$TxnId,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$Kind,
        [object]$Payload = @{},
        [datetime]$Now = [datetime]::UtcNow
    )
    Assert-SupervisorIdentifier -Value $Profile -Label 'profile'
    Assert-SupervisorIdentifier -Value $Kind -Label 'kind'
    Assert-SupervisorSafePayload -Value $Payload
    $path = Get-SupervisorJobPath -QueueRoot $QueueRoot -TxnId $TxnId
    $mutex = Enter-SupervisorMutex -Path $path
    try {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $existing = Read-SupervisorJobFile -Path $path
            if ([string]$existing.profile -ne $Profile -or [string]$existing.kind -ne $Kind -or
                (ConvertTo-SupervisorCanonical -Value $existing.payload) -ne (ConvertTo-SupervisorCanonical -Value $Payload)) {
                throw "supervisor: txn '$TxnId' already exists with a different profile, kind or payload"
            }
            return $existing
        }
        $job = [pscustomobject][ordered]@{
            schemaVersion        = $script:SupervisorSchemaVersion
            txnId                = $TxnId
            profile              = $Profile
            kind                 = $Kind
            revision             = 1
            state                = 'PENDING'
            workerId             = $null
            workerPid            = 0
            workerStartedAt      = $null
            heartbeat            = (ConvertTo-SupervisorUtcText -Value $Now)
            leaseUntil           = $null
            fencingToken         = 0
            attempt              = 0
            committedEnabledBundles = @()
            failedBundles        = @()
            lastStep             = 'created'
            nextAction           = 'START'
            terminal             = $false
            intervention         = $false
            interventionRequired = $false
            payload              = $Payload
            checkpoint           = [pscustomobject]@{}
            recoverable          = $false
            deliveryGuarantee    = 'at-least-once'
            error                = $null
            intentId             = $null
            recoveryOf           = $null
        }
        Write-SupervisorJobFile -Path $path -Job $job
        return $job
    } finally {
        Exit-SupervisorMutex -Mutex $mutex
    }
}

function Invoke-AutoUpgradeSupervisorStep {
    <#
    .SYNOPSIS  Execute one durable supervisor step with lease and fencing.
    .DESCRIPTION  Ownership is reserved under the job mutex, the handler runs under
                  a profile-scoped lease outside that mutex, and the result is only
                  committed when the worker still owns the reserved fencing token.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$QueueRoot,
        [Parameter(Mandatory = $true)][string]$TxnId,
        [Parameter(Mandatory = $true)][string]$WorkerId,
        [Parameter(Mandatory = $true)][scriptblock]$Handler,
        [datetime]$Now = [datetime]::UtcNow
    )
    Assert-SupervisorIdentifier -Value $WorkerId -Label 'workerId'
    $path = Get-SupervisorJobPath -QueueRoot $QueueRoot -TxnId $TxnId
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "supervisor: job '$TxnId' does not exist at '$path'"
    }

    $profile = $null
    $fencing = 0
    $jobMutex = Enter-SupervisorMutex -Path $path
    try {
        $job = Read-SupervisorJobFile -Path $path
        if ([bool]$job.terminal) {
            return $job
        }
        $heartbeat = ConvertTo-SupervisorUtcTime -Value $job.heartbeat
        $leaseUntil = if ($job.leaseUntil) { ConvertTo-SupervisorUtcTime -Value $job.leaseUntil } else { $heartbeat }
        $sameWorker = ([string]$job.workerId -eq $WorkerId)
        $previousPid = [int](Get-SupervisorOptional -Object $job -Name 'workerPid')
        # Resuming in place is only safe for the same logical worker *in the same process*.
        # A second process reusing the same worker id must not inherit the token and run a
        # concurrent handler against the same profile.
        $resumesInPlace = ($sameWorker -and $previousPid -eq $PID)
        if (-not $resumesInPlace -and (Test-SupervisorOwnerProcessAlive -Job $job)) {
            throw "supervisor: lease is held by live worker process $previousPid ('$($job.workerId)'); a lease timeout cannot authorise a concurrent successor"
        }
        if (-not $resumesInPlace -and -not $sameWorker -and $Now -lt $leaseUntil) {
            throw "supervisor: lease is held by worker '$($job.workerId)' until $($job.leaseUntil)"
        }
        if ($resumesInPlace) {
            $fencing = [int]$job.fencingToken
        } else {
            # Any takeover (different worker, or the same id from a new process after the old
            # one died) invalidates the predecessor's actions.
            $fencing = [int]$job.fencingToken + 1
            $job.fencingToken = $fencing
            $job.workerId = $WorkerId
        }
        $profile = [string]$job.profile
        $job.workerPid = $PID
        try { $job.workerStartedAt = (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().ToString('o') } catch { $job.workerStartedAt = $null }
        $job.heartbeat = ConvertTo-SupervisorUtcText -Value $Now
        $job.leaseUntil = ConvertTo-SupervisorUtcText -Value $Now.AddSeconds($script:SupervisorLeaseSeconds)
        $job.attempt = [int]$job.attempt + 1
        $job.state = 'RUNNING'
        $job.nextAction = 'CONTINUE'
        # Persist ownership before execution so a successor cannot be fooled by a
        # worker that dies inside the handler.
        Write-SupervisorJobFile -Path $path -Job $job
    } finally {
        Exit-SupervisorMutex -Mutex $jobMutex
    }

    $lease = $null
    try {
        $lease = Enter-SupervisorProfileLease -QueueRoot $QueueRoot -Profile $profile -TxnId $TxnId `
            -WorkerId $WorkerId -FencingToken $fencing -Now $Now

        # The profile wait may have outlived the reservation lease. Refresh it only
        # while this worker still owns the job.
        $refreshMutex = Enter-SupervisorMutex -Path $path
        try {
            $job = Read-SupervisorJobFile -Path $path
            if ([bool]$job.terminal) { return $job }
            Assert-SupervisorOwnership -Job $job -WorkerId $WorkerId -FencingToken $fencing
            $job.heartbeat = ConvertTo-SupervisorUtcText -Value $Now
            $job.leaseUntil = ConvertTo-SupervisorUtcText -Value $Now.AddSeconds($script:SupervisorLeaseSeconds)
            Write-SupervisorJobFile -Path $path -Job $job
        } finally {
            Exit-SupervisorMutex -Mutex $refreshMutex
        }

        $context = [pscustomobject]@{
            txnId        = $job.txnId
            profile      = $job.profile
            kind         = $job.kind
            checkpoint   = $job.checkpoint
            fencingToken = $fencing
            workerId     = $WorkerId
            payload      = $job.payload
        }
        $handlerError = $null
        try {
            $result = & $Handler $context
        } catch {
            $handlerError = $_.Exception.Message
            $result = $null
        }

        $finalMutex = Enter-SupervisorMutex -Path $path
        try {
            $job = Read-SupervisorJobFile -Path $path
            if ([bool]$job.terminal) { return $job }
            # Compare-and-swap: a successor that reserved a newer fencing token wins.
            Assert-SupervisorOwnership -Job $job -WorkerId $WorkerId -FencingToken $fencing

            if ($null -ne $handlerError) {
                $job.state = 'RETRYABLE'
                $job.terminal = $false
                $job.intervention = $false
                $job.interventionRequired = $false
                $job.nextAction = 'RETRY'
                $job.lastStep = 'handler-error'
                $job.error = $handlerError
                $job.revision = [int]$job.revision + 1
                Write-SupervisorJobFile -Path $path -Job $job
                throw "supervisor: handler failed: $handlerError"
            }
            if ($null -eq $result -or $result -isnot [System.Collections.IDictionary] -and $result -isnot [pscustomobject]) {
                throw 'supervisor: handler must return an outcome object'
            }
            $outcome = [string](Get-SupervisorOptional -Object $result -Name 'outcome')
            if ($outcome -notin @('continue', 'success', 'retry', 'permanent', 'unacknowledged', 'attention')) {
                # An unknown contract must become a durable intervention, not a
                # RUNNING job that replays its external side effects on the next worker.
                $job.state = 'ATTENTION'
                $job.terminal = $true
                $job.intervention = $true
                $job.interventionRequired = $true
                $job.nextAction = 'INTERVENTION'
                $job.recoverable = $true
                $job.lastStep = 'unknown-outcome'
                $job.error = "supervisor: unknown handler outcome '$outcome'"
                $job.revision = [int]$job.revision + 1
                Write-SupervisorJobFile -Path $path -Job $job
                throw "supervisor: unknown handler outcome '$outcome'"
            }
            $resultCheckpoint = Get-SupervisorOptional -Object $result -Name 'checkpoint'
            $resultCommitted = Get-SupervisorOptional -Object $result -Name 'committedEnabledBundles'
            $resultFailed = Get-SupervisorOptional -Object $result -Name 'failedBundles'
            $resultLastStep = Get-SupervisorOptional -Object $result -Name 'lastStep'
            $resultError = Get-SupervisorOptional -Object $result -Name 'error'
            $resultIntent = Get-SupervisorOptional -Object $result -Name 'intentId'
            $resultRecovery = Get-SupervisorOptional -Object $result -Name 'recoveryOf'
            $resultNextAction = Get-SupervisorOptional -Object $result -Name 'nextAction'
            $resultTerminalState = Get-SupervisorOptional -Object $result -Name 'terminalState'
            if ($resultCheckpoint) { $job.checkpoint = $resultCheckpoint }
            if ($null -ne $resultCommitted) { $job.committedEnabledBundles = @($resultCommitted) }
            if ($null -ne $resultFailed) { $job.failedBundles = @($resultFailed) }
            if ($resultLastStep) { $job.lastStep = [string]$resultLastStep }
            if ($resultError) { $job.error = [string]$resultError }
            if ($resultIntent) { $job.intentId = [string]$resultIntent }
            if ($resultRecovery) { $job.recoveryOf = [string]$resultRecovery }
            # Acceptance evidence travels with the durable job so a human can verify the
            # surviving final host and the promoted version without re-deriving them.
            $resultCandidateVersion = Get-SupervisorOptional -Object $result -Name 'candidateVersion'
            if ($null -ne $resultCandidateVersion -and -not [string]::IsNullOrWhiteSpace([string]$resultCandidateVersion)) {
                $job.candidateVersion = [string]$resultCandidateVersion
            }
            $resultFinalHost = Get-SupervisorOptional -Object $result -Name 'finalHost'
            if ($null -ne $resultFinalHost) { $job.finalHost = $resultFinalHost }

            switch ($outcome) {
                'continue' {
                    $job.state = 'RUNNING'
                    $job.terminal = $false
                    $job.intervention = $false
                    $job.interventionRequired = $false
                    $job.nextAction = if ($resultNextAction) { [string]$resultNextAction } else { 'CONTINUE' }
                }
                'success' {
                    $job.state = if ($resultTerminalState) { [string]$resultTerminalState } else { 'SUCCEEDED' }
                    $job.terminal = $true
                    $job.intervention = $false
                    $job.interventionRequired = $false
                    $job.nextAction = if ($resultNextAction) { [string]$resultNextAction } else { 'NONE' }
                    $job.recoverable = $false
                }
                'retry' {
                    $job.state = 'RETRYABLE'
                    $job.terminal = $false
                    $job.intervention = $false
                    $job.interventionRequired = $false
                    $job.nextAction = 'RETRY'
                }
                'permanent' {
                    $job.state = 'FAILED'
                    $job.terminal = $true
                    $job.intervention = $true
                    $job.interventionRequired = $true
                    $job.nextAction = 'INTERVENTION'
                }
                'attention' {
                    $job.state = 'ATTENTION'
                    $job.terminal = $true
                    $job.intervention = $true
                    $job.interventionRequired = $true
                    $job.nextAction = 'INTERVENTION'
                    $job.recoverable = $true
                    $job.deliveryGuarantee = 'at-least-once'
                }
                'unacknowledged' {
                    $job.state = 'ATTENTION'
                    $job.terminal = $false
                    $job.intervention = $true
                    $job.interventionRequired = $true
                    $job.nextAction = 'RECOVER'
                    $job.recoverable = $true
                    $job.deliveryGuarantee = 'at-least-once'
                }
            }
            $job.revision = [int]$job.revision + 1
            Write-SupervisorJobFile -Path $path -Job $job
            return $job
        } finally {
            Exit-SupervisorMutex -Mutex $finalMutex
        }
    } finally {
        Exit-SupervisorProfileLease -Lease $lease
    }
}

Export-ModuleMember -Function New-AutoUpgradeSupervisorJob, Invoke-AutoUpgradeSupervisorStep, Invoke-AutoUpgradeSupervisorAction
