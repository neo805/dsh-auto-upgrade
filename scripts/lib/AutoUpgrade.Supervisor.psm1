# Durable supervisor queue for auto-upgrade.
#
# The queue is deliberately outside the DSH host process. A job is a single
# `queue/<txnId>/job.json` record; every transition is written atomically under
# a per-job mutex. The lease is a 60 second heartbeat window, and fencingToken
# prevents an expired worker from overwriting its successor.
Set-StrictMode -Version Latest

$script:SupervisorSchemaVersion = 1
$script:SupervisorLeaseSeconds = 60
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

function Assert-SupervisorSafePayload {
    param([object]$Value, [string]$Path = 'payload')
    if ($null -eq $Value) { return }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.Keys) {
            $name = [string]$key
            if ($name -match '(?i)^(token|cookie|secret|password|passwd|authorization|api[_-]?key|credential)$') {
                throw "supervisor payload: sensitive field '$name' is not allowed"
            }
            Assert-SupervisorSafePayload -Value $Value[$key] -Path "$Path.$name"
        }
        return
    }
    if ($Value -is [pscustomobject]) {
        foreach ($property in $Value.PSObject.Properties) {
            if ($property.Name -match '(?i)^(token|cookie|secret|password|passwd|authorization|api[_-]?key|credential)$') {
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
    param([string]$Path)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Path.ToLowerInvariant())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') }
    finally { $sha.Dispose() }
    $mutex = [System.Threading.Mutex]::new($false, "Local\DSHAU-$($hash.Substring(0, 32))")
    try {
        if (-not $mutex.WaitOne([TimeSpan]::FromSeconds(10))) {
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

function New-AutoUpgradeSupervisorJob {
    <#
    .SYNOPSIS  Create a durable supervisor job or return the existing record.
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
            return Read-SupervisorJobFile -Path $path
        }
        $job = [pscustomobject][ordered]@{
            schemaVersion            = $script:SupervisorSchemaVersion
            txnId                    = $TxnId
            profile                  = $Profile
            kind                     = $Kind
            revision                 = 1
            state                    = 'PENDING'
            workerId                 = $null
            workerPid                = 0
            heartbeat                = (ConvertTo-SupervisorUtcText -Value $Now)
            leaseUntil               = $null
            fencingToken             = 0
            attempt                  = 0
            committedEnabledBundles  = @()
            failedBundles            = @()
            lastStep                 = 'created'
            nextAction               = 'START'
            terminal                 = $false
            intervention             = $false
            payload                  = $Payload
            checkpoint               = [pscustomobject]@{}
            recoverable              = $false
            deliveryGuarantee        = 'at-least-once'
            error                    = $null
            intentId                 = $null
            recoveryOf               = $null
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
    .DESCRIPTION  The handler receives { txnId, checkpoint, fencingToken, ... } and
                  returns an outcome. Every non-terminal transition is persisted.
                  A terminal replay does not invoke the handler and does not rewrite
                  the record, which keeps retries idempotent at the queue layer.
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
    $mutex = Enter-SupervisorMutex -Path $path
    try {
        $job = Read-SupervisorJobFile -Path $path
        if ([bool]$job.terminal) {
            return $job
        }
        $heartbeat = ConvertTo-SupervisorUtcTime -Value $job.heartbeat
        $leaseUntil = if ($job.leaseUntil) { ConvertTo-SupervisorUtcTime -Value $job.leaseUntil } else { $heartbeat }
        $sameWorker = ([string]$job.workerId -eq $WorkerId)
        if (-not $sameWorker -and $Now -lt $leaseUntil) {
            throw "supervisor: lease is held by worker '$($job.workerId)' until $($job.leaseUntil)"
        }

        if ($sameWorker) {
            $fencing = [int]$job.fencingToken
        } else {
            $fencing = [int]$job.fencingToken + 1
            $job.fencingToken = $fencing
            $job.workerId = $WorkerId
        }
        $job.workerPid = $PID
        $job.heartbeat = ConvertTo-SupervisorUtcText -Value $Now
        $job.leaseUntil = ConvertTo-SupervisorUtcText -Value $Now.AddSeconds($script:SupervisorLeaseSeconds)
        $job.attempt = [int]$job.attempt + 1
        $job.state = 'RUNNING'
        $job.nextAction = 'CONTINUE'
        # Persist ownership before execution so a successor cannot be fooled by a
        # worker that dies inside the handler. The revision advances on the result.
        Write-SupervisorJobFile -Path $path -Job $job

        $context = [pscustomobject]@{
            txnId        = $job.txnId
            profile      = $job.profile
            kind         = $job.kind
            checkpoint   = $job.checkpoint
            fencingToken = $fencing
            workerId     = $WorkerId
            payload      = $job.payload
        }
        try {
            $result = & $Handler $context
        } catch {
            $message = $_.Exception.Message
            $job.state = 'RETRYABLE'
            $job.terminal = $false
            $job.intervention = $false
            $job.nextAction = 'RETRY'
            $job.lastStep = 'handler-error'
            $job.error = $message
            $job.revision = [int]$job.revision + 1
            Write-SupervisorJobFile -Path $path -Job $job
            throw "supervisor: handler failed: $message"
        }
        if ($null -eq $result -or $result -isnot [System.Collections.IDictionary] -and $result -isnot [pscustomobject]) {
            throw 'supervisor: handler must return an outcome object'
        }
        $outcome = [string](Get-SupervisorOptional -Object $result -Name 'outcome')
        if ($outcome -notin @('continue', 'success', 'retry', 'permanent', 'unacknowledged', 'attention')) {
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

        switch ($outcome) {
            'continue' {
                $job.state = 'RUNNING'
                $job.terminal = $false
                $job.intervention = $false
                $job.nextAction = if ($resultNextAction) { [string]$resultNextAction } else { 'CONTINUE' }
            }
            'success' {
                $job.state = if ($resultTerminalState) { [string]$resultTerminalState } else { 'SUCCEEDED' }
                $job.terminal = $true
                $job.intervention = $false
                $job.nextAction = if ($resultNextAction) { [string]$resultNextAction } else { 'NONE' }
                $job.recoverable = $false
            }
            'retry' {
                $job.state = 'RETRYABLE'
                $job.terminal = $false
                $job.intervention = $false
                $job.nextAction = 'RETRY'
            }
            'permanent' {
                $job.state = 'FAILED'
                $job.terminal = $true
                $job.intervention = $true
                $job.nextAction = 'INTERVENTION'
            }
            'attention' {
                $job.state = 'ATTENTION'
                $job.terminal = $true
                $job.intervention = $true
                $job.nextAction = 'INTERVENTION'
                $job.recoverable = $true
                $job.deliveryGuarantee = 'at-least-once'
            }
            'unacknowledged' {
                $job.state = 'ATTENTION'
                $job.terminal = $false
                $job.intervention = $true
                $job.nextAction = 'RECOVER'
                $job.recoverable = $true
                $job.deliveryGuarantee = 'at-least-once'
            }
        }
        $job.revision = [int]$job.revision + 1
        Write-SupervisorJobFile -Path $path -Job $job
        return $job
    } finally {
        Exit-SupervisorMutex -Mutex $mutex
    }
}

Export-ModuleMember -Function New-AutoUpgradeSupervisorJob, Invoke-AutoUpgradeSupervisorStep
