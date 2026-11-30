#Requires -Version 7.4
<#
.SYNOPSIS
Durable Desktop plugin-resume executor (desktop-resume-v1).

.DESCRIPTION
Begins a durable record from a Desktop prepare manifest, then resumes after the user has
applied the Desktop core update and restarted. The executor never touches the Desktop core:
it only calls the supplied adapter for live identity, enabled-set commit, host lifecycle,
probing and core rollback. Every mutation is preceded by a revisioned record write, so a
killed process can reconcile the externally committed set without replaying it.

The adapter module must export New-DesktopResumeAdapter and return scriptblocks named:
GetLiveIdentity, GetEnabledSet, CommitEnabledSet, StopHost, StartHost, ProbeHost,
RollbackCore, DetectConcurrentHost. Real Electron adapters are opt-in; all repository tests
use the fake adapter.
#>
[CmdletBinding()]
param(
    # The paths are validated below instead of being Mandatory so that -ListAdapterContract can
    # answer "what must an adapter implement" without a prepared roster on disk.
    [string]$DshHome,
    [string]$Profile = 'desktop',
    [string]$PendingPath,
    [string]$AdapterPath,
    [string]$RecordPath,
    [switch]$Resume,
    [Nullable[long]]$ExpectedRevision,
    [switch]$ListAdapterContract
)

if ($ListAdapterContract) {
    # There is no shipped Electron adapter: Desktop resume is performed through the platform's
    # own plugin_manager tool. This listing exists so a programmatic driver knows the exact
    # scriptblock surface it must provide.
    [Console]::Out.WriteLine(([ordered]@{
                ok              = $true
                kind            = 'desktop-resume-adapter-contract'
                schemaVersion   = 1
                exportedFactory = 'New-DesktopResumeAdapter'
                scriptBlocks    = @('GetLiveIdentity', 'GetEnabledSet', 'CommitEnabledSet', 'StopHost', 'StartHost', 'ProbeHost', 'RollbackCore', 'DetectConcurrentHost')
                shippedAdapter  = $null
                manualPath      = 'plugin_manager.set_plugin target=include:<entryId> per batch, then plugin_manager.list_plugins to verify fiberPhase=active'
            } | ConvertTo-Json -Depth 6 -Compress))
    exit 0
}

$ErrorActionPreference = 'Stop'
foreach ($required in @(@{ name = 'DshHome'; value = $DshHome }, @{ name = 'PendingPath'; value = $PendingPath }, @{ name = 'AdapterPath'; value = $AdapterPath })) {
    if ([string]::IsNullOrWhiteSpace([string]$required.value)) { throw "desktop-resume: -$($required.name) is required unless -ListAdapterContract is used" }
}
Set-StrictMode -Version Latest

function Get-ResumeSha256Text {
    param([AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.Convert]::ToHexString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-ResumeFileHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "desktop-resume: file is missing: $Path" }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-ResumeTreeIdentity {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    $base = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $records = [System.Collections.Generic.List[string]]::new()
    $items = @(Get-Item -LiteralPath $Path -Force) + @(Get-ChildItem -LiteralPath $Path -Force -Recurse)
    foreach ($item in @($items | Sort-Object { $_.FullName.ToLowerInvariant() })) {
        $full = [System.IO.Path]::GetFullPath($item.FullName)
        $relative = if ($full.Length -eq $base.Length) { '.' } else { $full.Substring($base.Length).TrimStart('\', '/') -replace '\\', '/' }
        $kind = if ($item.PSIsContainer) { 'directory' } else { 'file' }
        $isReparse = ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        $linkType = if ($isReparse) { [string]$item.LinkType } else { '' }
        $target = if ($isReparse) { @($item.Target) -join ';' } else { '' }
        $fileHash = if (-not $item.PSIsContainer -and -not $isReparse) { (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        $records.Add(($kind, $relative, $linkType, $target, $fileHash) -join '|')
    }
    return ($records -join "`n")
}

function Get-ResumeTreeHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    return Get-ResumeSha256Text -Text (Get-ResumeTreeIdentity -Path $Path)
}

function Read-ResumeJson {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "desktop-resume: JSON file is missing: $Path" }
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}

function Get-ResumeOptional {
    param([AllowNull()]$Object, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Write-ResumeRecord {
    param([Parameter(Mandatory = $true)]$Record)
    $directory = Split-Path -Parent $script:recordPath
    $null = New-Item -ItemType Directory -Path $directory -Force
    $temporary = "$($script:recordPath).$([guid]::NewGuid().ToString('N')).tmp"
    $json = $Record | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $temporary -Destination $script:recordPath -Force
}

function Write-ResumeResult {
    param(
        [bool]$Ok,
        [AllowNull()][string]$Terminal,
        [AllowNull()]$Record,
        [AllowNull()][string]$ErrorText,
        [AllowNull()][string]$ReasonCode
    )
    $enabled = @()
    $failed = @()
    if ($null -ne $Record) {
        $enabled = @((Get-ResumeOptional -Object $Record -Name 'committedEnabledBundles') | Where-Object { $null -ne $_ })
        $failed = @((Get-ResumeOptional -Object $Record -Name 'failedBundles') | Where-Object { $null -ne $_ })
    }
    $result = [ordered]@{
        ok                     = $Ok
        terminal               = $Terminal
        state                  = $Terminal
        revision               = if ($null -ne $Record) { [long](Get-ResumeOptional -Object $Record -Name 'revision') } else { 0 }
        committedEnabledBundles = @($enabled)
        failedBundles          = @($failed)
        error                  = $ErrorText
        reasonCode             = $ReasonCode
    }
    [Console]::Out.WriteLine(($result | ConvertTo-Json -Depth 12 -Compress))
    if ($Ok) { exit 0 } else { exit 1 }
}

function Set-ResumeTerminal {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$Terminal,
        [AllowNull()][string]$ErrorText,
        [AllowNull()][string]$ReasonCode
    )
    $Record.terminal = $Terminal
    $Record.state = $Terminal
    $Record.error = $ErrorText
    $Record.reasonCode = $ReasonCode
    $Record.revision = [long]$Record.revision + 1
    $Record.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-ResumeRecord -Record $Record
}

function Assert-ResumeIdentity {
    param([Parameter(Mandatory = $true)]$Expected, [Parameter(Mandatory = $true)]$Actual, [Parameter(Mandatory = $true)][string]$Context)
    foreach ($name in @('manifestSha256', 'patchSha256', 'nodeModulesSha256', 'rosterSha256')) {
        $left = [string](Get-ResumeOptional -Object $Expected -Name $name)
        $right = [string](Get-ResumeOptional -Object $Actual -Name $name)
        if ([string]::IsNullOrWhiteSpace($left) -or $left -cne $right) {
            throw "desktop-resume: live identity drift at $Context ($name)"
        }
    }
}

function Test-ResumeIdentityMatch {
    param([AllowNull()]$Expected, [AllowNull()]$Actual)
    if ($null -eq $Expected -or $null -eq $Actual) { return $false }
    foreach ($name in @('manifestSha256', 'patchSha256', 'nodeModulesSha256', 'rosterSha256')) {
        $left = [string](Get-ResumeOptional -Object $Expected -Name $name)
        $right = [string](Get-ResumeOptional -Object $Actual -Name $name)
        if ([string]::IsNullOrWhiteSpace($left) -or $left -cne $right) { return $false }
    }
    return $true
}

function Invoke-ResumeAdapter {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)]$Context)
    $callback = Get-ResumeOptional -Object $script:adapter -Name $Name
    if ($null -eq $callback) { throw "desktop-resume: adapter does not export $Name" }
    return (& $callback $Context)
}

function Test-ResumeProbeOk {
    param([AllowNull()]$Probe)
    return ($null -ne $Probe -and [bool](Get-ResumeOptional -Object $Probe -Name 'ok'))
}

function Get-ResumeProbeFailed {
    param([AllowNull()]$Probe)
    return @((Get-ResumeOptional -Object $Probe -Name 'failedBundles') | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
}

function Get-ResumeProbeReason {
    param([AllowNull()]$Probe)
    $code = [string](Get-ResumeOptional -Object $Probe -Name 'reasonCode')
    $errorText = [string](Get-ResumeOptional -Object $Probe -Name 'error')
    return (@($code, $errorText) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
}

function Assert-ResumeBatches {
    param([AllowNull()]$Batches)
    $list = @($Batches)
    if ($list.Count -eq 0) { throw 'desktop-resume: pending manifest has no enableBatches' }
    foreach ($batch in $list) {
        $bundles = @((Get-ResumeOptional -Object $batch -Name 'bundles') | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
        if ($bundles.Count -eq 0) { throw 'desktop-resume: empty batch is not allowed' }
        if ($bundles.Count -gt 5) { throw 'desktop-resume: batch size exceeds five' }
        foreach ($bundle in $bundles) { if ([string]::IsNullOrWhiteSpace($bundle)) { throw 'desktop-resume: blank bundle name' } }
    }
    return $list
}

function Get-ResumeSetKey {
    param([AllowNull()]$Items)
    return (@($Items | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ } | Sort-Object -CaseSensitive) -join ',')
}

function Merge-ResumeSet {
    param([AllowNull()]$Left, [AllowNull()]$Right, [AllowNull()]$Excluded)
    $result = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @(@($Left) + @($Right))) {
        $name = [string]$item
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        if ($result -contains $name) { continue }
        if (@($Excluded) -contains $name) { continue }
        $result.Add($name)
    }
    return @($result | Sort-Object -CaseSensitive)
}

$script:recordPath = if ([string]::IsNullOrWhiteSpace($RecordPath)) {
    Join-Path $DshHome 'auto-upgrade\desktop-resume.json'
} else { [System.IO.Path]::GetFullPath($RecordPath) }
$pendingFull = [System.IO.Path]::GetFullPath($PendingPath)
$script:adapter = $null
$record = $null

try {
    $pending = Read-ResumeJson -Path $pendingFull
    if ([string](Get-ResumeOptional -Object $pending -Name 'kind') -cne 'desktop-upgrade-pending') {
        throw 'desktop-resume: pending manifest kind is not desktop-upgrade-pending'
    }
    if ([string](Get-ResumeOptional -Object $pending -Name 'profile') -cne $Profile) {
        throw 'desktop-resume: pending manifest profile does not match'
    }
    $preparationSchema = [string](Get-ResumeOptional -Object $pending -Name 'preparationSchemaVersion')
    if (-not [string]::IsNullOrWhiteSpace($preparationSchema) -and $preparationSchema -cne '2') {
        Write-ResumeResult -Ok $false -Terminal 'attention' -Record $null `
            -ErrorText "desktop-resume: unsupported preparation DTO version '$preparationSchema'" -ReasonCode 'PREPARATION_SCHEMA_UNSUPPORTED'
    }
    $batches = Assert-ResumeBatches -Batches (Get-ResumeOptional -Object $pending -Name 'enableBatches')
    $pendingSha = Get-ResumeFileHash -Path $pendingFull
    $pendingSource = Get-ResumeOptional -Object $pending -Name 'rehearsalSourceIdentity'
    if ($null -eq $pendingSource) { throw 'desktop-resume: pending manifest has no rehearsalSourceIdentity' }
    $preparationApplied = [bool](Get-ResumeOptional -Object $pending -Name 'preparationApplied')
    $preparationApproval = Get-ResumeOptional -Object $pending -Name 'preparationApproval'
    $expectedPreparationIdentity = $pendingSource
    if ($preparationApplied -and $null -ne $preparationApproval) {
        $approvedBy = [string](Get-ResumeOptional -Object $preparationApproval -Name 'approvedBy')
        $approvedAt = [string](Get-ResumeOptional -Object $preparationApproval -Name 'approvedAt')
        $approvedIdentity = Get-ResumeOptional -Object $preparationApproval -Name 'expectedLiveIdentity'
        if ([string]::IsNullOrWhiteSpace($approvedBy) -or [string]::IsNullOrWhiteSpace($approvedAt) -or $null -eq $approvedIdentity) {
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $null `
                -ErrorText 'desktop-resume: preparationApproval is incomplete' -ReasonCode 'PREPARATION_APPROVAL_INVALID'
        }
        $expectedPreparationIdentity = $approvedIdentity
    }
    $incompatible = @((Get-ResumeOptional -Object $pending -Name 'incompatible') | ForEach-Object { [string](Get-ResumeOptional -Object $_ -Name 'name') })
    $backup = Get-ResumeOptional -Object $pending -Name 'backup'
    $backupPath = [string](Get-ResumeOptional -Object $backup -Name 'path')
    if ([string]::IsNullOrWhiteSpace($backupPath) -or -not (Test-Path -LiteralPath $backupPath)) {
        throw 'desktop-resume: prepared backup is missing'
    }
    $backupHash = Get-ResumeTreeHash -Path $backupPath
    $declaredBackupHash = [string](Get-ResumeOptional -Object $backup -Name 'preparedBackupHash')
    if ([string]::IsNullOrWhiteSpace($declaredBackupHash)) { throw 'desktop-resume: prepared backup hash is missing' }
    if ($declaredBackupHash -cne $backupHash) { throw 'desktop-resume: prepared backup hash drifted' }
    $rehearsalPlanPath = [string](Get-ResumeOptional -Object $pending -Name 'rehearsalPlan')
    $rehearsalPlanSha = [string](Get-ResumeOptional -Object $pending -Name 'rehearsalPlanSha256')
    if ([string]::IsNullOrWhiteSpace($rehearsalPlanPath) -or -not (Test-Path -LiteralPath $rehearsalPlanPath -PathType Leaf)) {
        throw 'desktop-resume: rehearsal plan is missing'
    }
    if ($rehearsalPlanSha -cne (Get-ResumeFileHash -Path $rehearsalPlanPath)) { throw 'desktop-resume: rehearsal plan hash drifted' }
    $plan = Read-ResumeJson -Path $rehearsalPlanPath
    if ([string](Get-ResumeOptional -Object $plan -Name 'terminal') -notin @('committed', 'committed-degraded')) { throw 'desktop-resume: rehearsal plan is not committed' }

    if (-not (Test-Path -LiteralPath $AdapterPath -PathType Leaf)) { throw 'desktop-resume: adapter module is missing' }
    Import-Module -Name $AdapterPath -Force
    $script:adapter = New-DesktopResumeAdapter
    if ($null -eq $script:adapter) { throw 'desktop-resume: adapter factory returned nothing' }
    $live = Invoke-ResumeAdapter -Name 'GetLiveIdentity' -Context ([ordered]@{ phase = 'begin'; profile = $Profile })
    if ($null -eq $live) { throw 'desktop-resume: adapter returned no live identity' }

    if ($Resume) {
        $record = Read-ResumeJson -Path $script:recordPath
        if ([string](Get-ResumeOptional -Object $record -Name 'kind') -cne 'desktop-resume-v1') { throw 'desktop-resume: record kind is not desktop-resume-v1' }
        if ([string](Get-ResumeOptional -Object $record -Name 'profile') -cne $Profile) { throw 'desktop-resume: record profile does not match' }
        if ($null -eq $ExpectedRevision -or [long]$ExpectedRevision -ne [long](Get-ResumeOptional -Object $record -Name 'revision')) {
            Write-ResumeResult -Ok $false -Terminal ([string](Get-ResumeOptional -Object $record -Name 'terminal')) -Record $record `
                -ErrorText 'desktop-resume: expected revision does not match the durable record (CAS stale)' -ReasonCode 'REVISION_MISMATCH'
        }
        $existingTerminal = [string](Get-ResumeOptional -Object $record -Name 'terminal')
        if (-not [string]::IsNullOrWhiteSpace($existingTerminal)) {
            Write-ResumeResult -Ok ($existingTerminal -in @('committed', 'committed-degraded', 'rolled-back')) -Terminal $existingTerminal -Record $record -ErrorText '' -ReasonCode ''
        }
        if ([string](Get-ResumeOptional -Object $record -Name 'pendingPlanSha256') -cne $pendingSha) {
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText 'desktop-resume: pending plan changed after begin' -ReasonCode 'PENDING_DRIFT'
        }
        if ([string](Get-ResumeOptional -Object $record -Name 'preparedBackupHash') -cne $backupHash) {
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText 'desktop-resume: prepared backup hash drifted' -ReasonCode 'BACKUP_DRIFT'
        }
        $resumeExpectedIdentity = Get-ResumeOptional -Object $record -Name 'currentLiveIdentity'
        if ([bool](Get-ResumeOptional -Object $record -Name 'preparationApplied')) {
            $boundExpected = Get-ResumeOptional -Object $record -Name 'expectedLiveIdentity'
            if ($null -ne $boundExpected) { $resumeExpectedIdentity = $boundExpected }
        }
        try { Assert-ResumeIdentity -Expected $resumeExpectedIdentity -Actual $live -Context 'resume' }
        catch {
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $_.Exception.Message -ReasonCode 'LIVE_IDENTITY_DRIFT'
        }
        $targetCore = [string](Get-ResumeOptional -Object $pending -Name 'targetCoreVersion')
        if ([string](Get-ResumeOptional -Object $live -Name 'coreVersion') -cne $targetCore) {
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText "desktop-resume: restarted core is not the target version $targetCore" -ReasonCode 'CORE_VERSION_DRIFT'
        }
        $record.currentLiveIdentity = $live
        $record.updatedAt = [DateTime]::UtcNow.ToString('o')
    } else {
        if (Test-Path -LiteralPath $script:recordPath -PathType Leaf) {
            throw 'desktop-resume: a durable record already exists; use -Resume'
        }
        if (-not (Test-ResumeIdentityMatch -Expected $pendingSource -Actual $live)) {
            $allowPreparedIdentity = $preparationApplied -and (Test-ResumeIdentityMatch -Expected $expectedPreparationIdentity -Actual $live)
            if (-not $allowPreparedIdentity) {
                throw "desktop-resume: live profile does not match the rehearsal source or approved preparation identity"
            }
        }
        $record = [ordered]@{
            schemaVersion            = 1
            kind                     = 'desktop-resume-v1'
            profile                  = $Profile
            revision                 = 1
            state                    = 'awaiting-restart'
            terminal                 = $null
            pendingPath              = $pendingFull
            pendingPlanSha256        = $pendingSha
            preparedBackupPath       = $backupPath
            preparedBackupHash       = $backupHash
            rehearsalSourceIdentity  = $pendingSource
            expectedLiveIdentity     = $expectedPreparationIdentity
            preparationApproval      = $preparationApproval
            currentLiveIdentity      = $live
            targetCoreVersion        = [string](Get-ResumeOptional -Object $pending -Name 'targetCoreVersion')
            preparationApplied       = $preparationApplied
            orchestrationBundle      = [string](Get-ResumeOptional -Object $pending -Name 'orchestrationBundle')
            incompatible             = @($incompatible)
            enableBatches            = @($batches)
            completedPhases          = @()
            committedEnabledBundles  = @()
            failedBundles            = @()
            error                    = $null
            reasonCode               = $null
            createdAt                = [DateTime]::UtcNow.ToString('o')
            updatedAt                = [DateTime]::UtcNow.ToString('o')
        }
        Write-ResumeRecord -Record $record
        Write-ResumeResult -Ok $true -Terminal ([string]$record.state) -Record $record -ErrorText '' -ReasonCode ''
    }

    $detect = Invoke-ResumeAdapter -Name 'DetectConcurrentHost' -Context ([ordered]@{ phase = 'preflight'; profile = $Profile })
    if ($null -ne $detect -and [bool](Get-ResumeOptional -Object $detect -Name 'detected')) {
        $reason = [string](Get-ResumeOptional -Object $detect -Name 'reasonCode')
        if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'CONCURRENT_HOST_DETECTED' }
        $text = [string](Get-ResumeOptional -Object $detect -Name 'error')
        Set-ResumeTerminal -Record $record -Terminal 'attention' -ErrorText $text -ReasonCode $reason
        Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $text -ReasonCode $reason
    }

    $completed = @((Get-ResumeOptional -Object $record -Name 'completedPhases') | ForEach-Object { [string]$_ })
    $enabled = @((Get-ResumeOptional -Object $record -Name 'committedEnabledBundles') | ForEach-Object { [string]$_ })
    $failed = @((Get-ResumeOptional -Object $record -Name 'failedBundles') | ForEach-Object { [string]$_ })
    $actualEnabled = @((Invoke-ResumeAdapter -Name 'GetEnabledSet' -Context ([ordered]@{ phase = 'reconcile'; profile = $Profile })) | ForEach-Object { [string]$_ })

    function Save-CurrentRecord {
        $record.completedPhases = @($completed)
        $record.committedEnabledBundles = @($enabled)
        $record.failedBundles = @($failed)
        $record.state = 'resuming'
        $record.revision = [long]$record.revision + 1
        $record.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-ResumeRecord -Record $record
    }

    function Commit-Phase {
        param([string]$Phase, [AllowNull()]$Set, [AllowNull()]$ProbeSet)
        Save-CurrentRecord
        $context = [ordered]@{ phase = $Phase; profile = $Profile; enabledBundles = @($Set) }
        $result = Invoke-ResumeAdapter -Name 'CommitEnabledSet' -Context $context
        if ($null -eq $result -or -not [bool](Get-ResumeOptional -Object $result -Name 'ok')) {
            throw "desktop-resume: commit failed for $Phase"
        }
        $start = Invoke-ResumeAdapter -Name 'StartHost' -Context $context
        if ($null -ne $start -and -not [bool](Get-ResumeOptional -Object $start -Name 'ok')) {
            throw "desktop-resume: host start failed for $Phase"
        }
        if ($null -eq $ProbeSet) { $ProbeSet = $Set }
        $probeContext = [ordered]@{ phase = $Phase; profile = $Profile; enabledBundles = @($ProbeSet) }
        return (Invoke-ResumeAdapter -Name 'ProbeHost' -Context $probeContext)
    }

    if ($preparationApplied) {
        if ($completed -notcontains 'baseline') {
            $probe = Commit-Phase -Phase 'baseline' -Set @()
            if (-not (Test-ResumeProbeOk $probe)) {
                if ([bool](Get-ResumeOptional -Object $probe -Name 'infrastructure')) {
                    $text = Get-ResumeProbeReason $probe
                    Set-ResumeTerminal -Record $record -Terminal 'attention' -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
                    Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
                }
                $rollback = $null
                $rollbackError = $null
                try {
                    $rollback = Invoke-ResumeAdapter -Name 'RollbackCore' -Context ([ordered]@{ phase = 'baseline'; profile = $Profile })
                } catch {
                    $rollbackError = $_.Exception.Message
                }
                $rollbackOk = ($null -ne $rollback -and [bool](Get-ResumeOptional -Object $rollback -Name 'ok'))
                if (-not $rollbackOk) {
                    $failureText = if ($rollbackError) {
                        $rollbackError
                    } else {
                        [string](Get-ResumeOptional -Object $rollback -Name 'error')
                    }
                    if ([string]::IsNullOrWhiteSpace($failureText)) { $failureText = 'RollbackCore did not report success' }
                    $text = "desktop-resume: baseline rollback failed: $failureText"
                    Set-ResumeTerminal -Record $record -Terminal 'rollback-failed' -ErrorText $text -ReasonCode 'ROLLBACK_FAILED'
                    Write-ResumeResult -Ok $false -Terminal 'rollback-failed' -Record $record -ErrorText $text -ReasonCode 'ROLLBACK_FAILED'
                }
                $enabled = @()
                Set-ResumeTerminal -Record $record -Terminal 'rolled-back' -ErrorText 'desktop-resume: all-disabled baseline failed' -ReasonCode 'BASELINE_FAILED'
                Write-ResumeResult -Ok $true -Terminal 'rolled-back' -Record $record -ErrorText '' -ReasonCode ''
            }
            $enabled = @()
            $completed += 'baseline'
            Save-CurrentRecord
        }
    } elseif ($completed -notcontains 'initial') {
        $safeInitial = @($actualEnabled | Where-Object { $incompatible -notcontains $_ })
        $probe = Commit-Phase -Phase 'initial' -Set $safeInitial
        if (-not (Test-ResumeProbeOk $probe)) {
            $text = Get-ResumeProbeReason $probe
            Set-ResumeTerminal -Record $record -Terminal 'attention' -ErrorText $text -ReasonCode 'INITIAL_PROBE_FAILED'
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $text -ReasonCode 'INITIAL_PROBE_FAILED'
        }
        $enabled = @($safeInitial)
        $completed += 'initial'
        Save-CurrentRecord
    }

    foreach ($batch in $batches) {
        $index = [int](Get-ResumeOptional -Object $batch -Name 'index')
        $phase = "batch-$index"
        $names = @((Get-ResumeOptional -Object $batch -Name 'bundles') | ForEach-Object { [string]$_ })
        $proposed = @(Merge-ResumeSet -Left $enabled -Right $names -Excluded $incompatible)
        if ($completed -contains $phase) { continue }

        # A process can die after CommitEnabledSet but before progress is saved. The live
        # enabled set is the external fact: adopt it and skip the duplicate commit, then
        # still start/probe this phase.
        $alreadyCommitted = ((Get-ResumeSetKey -Items $actualEnabled) -ceq (Get-ResumeSetKey -Items $proposed))
        if ($alreadyCommitted) {
            Save-CurrentRecord
            $context = [ordered]@{ phase = $phase; profile = $Profile; enabledBundles = @($proposed) }
            $null = Invoke-ResumeAdapter -Name 'StartHost' -Context $context
            $probeContext = [ordered]@{ phase = $phase; profile = $Profile; enabledBundles = @($names) }
            $probe = Invoke-ResumeAdapter -Name 'ProbeHost' -Context $probeContext
        } else {
            $probe = Commit-Phase -Phase $phase -Set $proposed -ProbeSet $names
        }
        if (Test-ResumeProbeOk $probe) {
            $enabled = @($proposed)
            $actualEnabled = @($proposed)
            $completed += $phase
            Save-CurrentRecord
            continue
        }
        if ([bool](Get-ResumeOptional -Object $probe -Name 'infrastructure')) {
            $text = Get-ResumeProbeReason $probe
            Set-ResumeTerminal -Record $record -Terminal 'attention' -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
        }

        # Isolate per plugin: only a plugin whose own smaller set probes successfully joins
        # the committed set. The failed batch's full proposed set is never trusted.
        foreach ($name in $names) {
            if ($enabled -contains $name) { continue }
            # Probe the plugin alone. A cumulative set would hide a failure caused by one
            # member when a larger set contains it.
            $candidate = @($name)
            $single = Commit-Phase -Phase "single-$index-$name" -Set $candidate
            if (Test-ResumeProbeOk $single) {
                if ($enabled -notcontains $name) { $enabled += $name }
                $enabled = @($enabled | Sort-Object -CaseSensitive)
                $actualEnabled = @($candidate)
            } else {
                if ([bool](Get-ResumeOptional -Object $single -Name 'infrastructure')) {
                    $text = Get-ResumeProbeReason $single
                    Set-ResumeTerminal -Record $record -Terminal 'attention' -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
                    Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
                }
                foreach ($failedName in @(Get-ResumeProbeFailed $single)) { if ($failed -notcontains $failedName) { $failed += $failedName } }
                if (@(Get-ResumeProbeFailed $single).Count -eq 0 -and $failed -notcontains $name) { $failed += $name }
            }
        }
        $completed += $phase
        Save-CurrentRecord
    }

    # Final enabled set is committed and probed; a failure is retried once before the
    # re-proven subset is committed. This is the last chance for interaction failures.
    $finalSet = @($enabled)
    $finalProbe = $null
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $finalProbe = Commit-Phase -Phase "final-$($attempt + 1)" -Set $finalSet
        if (Test-ResumeProbeOk $finalProbe) { break }
        if ([bool](Get-ResumeOptional -Object $finalProbe -Name 'infrastructure')) {
            $text = Get-ResumeProbeReason $finalProbe
            Set-ResumeTerminal -Record $record -Terminal 'attention' -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
            Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $text -ReasonCode 'HOST_RPC_FAILED'
        }
    }
    if (-not (Test-ResumeProbeOk $finalProbe)) {
        $lastFailed = @(Get-ResumeProbeFailed $finalProbe)
        foreach ($name in $lastFailed) { if ($failed -notcontains $name) { $failed += $name } }
        $reduced = @($finalSet | Where-Object { $lastFailed -notcontains $_ })
        if ($reduced.Count -gt 0) {
            $fallback = Commit-Phase -Phase 'final-reprove' -Set $reduced
            if (-not (Test-ResumeProbeOk $fallback)) {
                $text = Get-ResumeProbeReason $fallback
                Set-ResumeTerminal -Record $record -Terminal 'attention' -ErrorText $text -ReasonCode 'FINAL_REPROVE_FAILED'
                Write-ResumeResult -Ok $false -Terminal 'attention' -Record $record -ErrorText $text -ReasonCode 'FINAL_REPROVE_FAILED'
            }
            $enabled = @($reduced)
        } else {
            $enabled = @()
        }
    }

    $enabled = @($enabled | Where-Object { $failed -notcontains $_ })
    $terminal = if ($failed.Count -gt 0) { 'committed-degraded' } else { 'committed' }
    $record.committedEnabledBundles = @($enabled)
    $record.failedBundles = @($failed)
    Set-ResumeTerminal -Record $record -Terminal $terminal -ErrorText '' -ReasonCode ''
    Write-ResumeResult -Ok $true -Terminal $terminal -Record $record -ErrorText '' -ReasonCode ''
} catch {
    $message = $_.Exception.Message
    [Console]::Out.WriteLine(([ordered]@{
                ok = $false; terminal = 'attention'; state = 'attention'; revision = if ($null -ne $record) { [long]$record.revision } else { 0 }
                committedEnabledBundles = @(); failedBundles = @(); error = $message; reasonCode = 'DESKTOP_RESUME_FAILED'
            } | ConvertTo-Json -Depth 12 -Compress))
    exit 1
}
