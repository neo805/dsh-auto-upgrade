#requires -Version 7.0
<#
.SYNOPSIS
    Machine attestations for post-promotion health and future A/A0/B0/B evidence.

.DESCRIPTION
    Attestations are immutable JSON documents referenced by the transaction manifest.
    Human Markdown remains a derived view. This module only reads/writes evidence and
    validates identity; it never moves production directories.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

$script:AttestationSchemaVersion = 1
$script:PostcheckSuiteId = 'boot-web-v1'
$script:PostcheckScene = 'live-candidate'

function Get-EvidenceField {
    param([AllowNull()]$Value, [string]$Name)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        if ($Value.Contains($Name)) { return $Value[$Name] }
        return $null
    }
    $property = $Value.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Get-AutoUpgradeAttestationRoot {
    param([Parameter(Mandatory = $true)][string]$DshHome)
    return (Join-Path (Join-Path $DshHome 'auto-upgrade') 'attestations')
}

function Get-AutoUpgradeRecordDataRoot {
    param([Parameter(Mandatory = $true)]$Record)
    return (Split-Path -Parent (Split-Path -Parent ([string]$Record.recordPath)))
}

function ConvertTo-PostcheckGateEvidence {
    param([Parameter(Mandatory = $true)]$Gate)
    return [ordered]@{
        gate       = $Gate.gate
        ok         = [bool]$Gate.ok
        exitCode   = $Gate.exitCode
        timedOut   = [bool]$Gate.timedOut
        warnings   = [int]$Gate.warnings
        note       = $Gate.note
        url        = $Gate.url
        status     = $Gate.status
        marker     = [bool]$Gate.marker
        durationMs = [int]$Gate.durationMs
        error      = $Gate.error
        hostExecutable = $Gate.hostExecutable
    }
}

function Write-AutoUpgradePostcheckAttestation {
    <#
    .SYNOPSIS  Persist raw evidence plus one immutable postcheck attestation.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$Gate,
        [AllowNull()][string]$HostVersion,
        [AllowNull()][string]$HostSource,
        [string]$Now
    )
    if ([string]::IsNullOrWhiteSpace($Now)) { $Now = (Get-Date).ToString('o') }
    $dataDir = Split-Path -Parent (Split-Path -Parent ([string]$Record.recordPath))
    $root = Get-AutoUpgradeAttestationRoot -DshHome $DshHome
    $txDir = Assert-AutoUpgradePathWithin -Path (Join-Path $root ([string]$Record.txnId)) -Root $root
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null

    $liveOwnership = Get-ProfileOwnershipFingerprint -ProfilePath $Record.livePath
    $liveManifest = Get-ProfileManifestFingerprint -ProfilePath $Record.livePath
    $hostExecutable = if ($Gate.PSObject.Properties['hostExecutable']) { [string]$Gate.hostExecutable } else { $null }
    $hostDescriptor = [ordered]@{
        executable = $hostExecutable
        version    = if ([string]::IsNullOrWhiteSpace($HostVersion)) { $null } else { $HostVersion }
        source     = if ([string]::IsNullOrWhiteSpace($HostSource)) { $null } else { $HostSource }
    }
    $artifactIdentity = [ordered]@{
        liveManifest  = $liveManifest
        liveOwnership = $liveOwnership
        livePath      = [string]$Record.livePath
    }
    $safeGate = ConvertTo-PostcheckGateEvidence -Gate $Gate
    $stamp = ([datetimeoffset]::Parse($Now)).ToString('yyyyMMdd-HHmmss-fff')
    $baseName = "$($Record.txnId)-$stamp-postcheck"
    $rawPath = Join-Path $txDir "$baseName-raw.json"
    $rawDocument = [ordered]@{
        schemaVersion    = $script:AttestationSchemaVersion
        kind             = 'postcheck-raw'
        txnId            = [string]$Record.txnId
        profile          = [string]$Record.profile
        scene            = $script:PostcheckScene
        capturedAt       = $Now
        hostDescriptor   = $hostDescriptor
        artifactIdentity = $artifactIdentity
        gate             = $safeGate
    }
    Write-TextAtomic -Path $rawPath -Text ((ConvertTo-CanonicalJson -Value $rawDocument) + "`n")
    $rawHash = Get-FileHashHex -Path $rawPath

    $status = if ([bool]$Gate.ok) { 'passed' } else { 'failed' }
    $planSeed = [ordered]@{
        txnId = [string]$Record.txnId; profile = [string]$Record.profile
        scene = $script:PostcheckScene; suite = $script:PostcheckSuiteId
        hostExecutable = $hostExecutable; liveOwnership = $liveOwnership
    }
    $planHash = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $planSeed) -Length 64
    $document = [ordered]@{
        schemaVersion    = $script:AttestationSchemaVersion
        type             = 'postcheck'
        attestationId    = $baseName
        txnId            = [string]$Record.txnId
        profile          = [string]$Record.profile
        scene            = $script:PostcheckScene
        createdAt        = $Now
        hostDescriptor   = $hostDescriptor
        artifactIdentity = $artifactIdentity
        probeSuite       = [ordered]@{
            id      = $script:PostcheckSuiteId
            version = 1
            planHash = $planHash
        }
        result           = [ordered]@{
            status     = $status
            gateOk     = [bool]$Gate.ok
            httpStatus = $Gate.status
            marker     = [bool]$Gate.marker
            durationMs = [int]$Gate.durationMs
            error      = $Gate.error
        }
        rawEvidencePath  = $rawPath
        rawEvidenceHash  = $rawHash
        parentAttestations = @()
    }
    $path = Join-Path $txDir "$baseName.json"
    Write-TextAtomic -Path $path -Text ((ConvertTo-CanonicalJson -Value $document) + "`n")
    $hash = Get-FileHashHex -Path $path
    return [ordered]@{
        type      = 'postcheck'
        path      = $path
        sha256    = $hash
        suiteId   = $script:PostcheckSuiteId
        status    = $status
        scene     = $script:PostcheckScene
        createdAt = $Now
    }
}

function Test-AutoUpgradePostcheckEvidence {
    <#
    .SYNOPSIS  Validate the latest postcheck attestation against the current transaction and live profile.
    #>
    param([Parameter(Mandatory = $true)]$Record)

    $problems = [System.Collections.Generic.List[string]]::new()
    $refs = @($Record.attestations | Where-Object { [string]$_.type -eq 'postcheck' })
    if ($refs.Count -eq 0) {
        $problems.Add('postcheck attestation is missing')
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $null; document = $null }
    }
    $reference = $refs[$refs.Count - 1]
    $root = Get-AutoUpgradeAttestationRoot -DshHome (Split-Path -Parent (Get-AutoUpgradeRecordDataRoot -Record $Record))
    try {
        $path = Assert-AutoUpgradePathWithin -Path ([string]$reference.path) -Root $root
    } catch {
        $problems.Add("postcheck attestation path is outside this home: $($_.Exception.Message)")
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $problems.Add('postcheck attestation file is missing')
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    if ((Get-FileHashHex -Path $path) -cne [string]$reference.sha256) {
        $problems.Add('postcheck attestation hash does not match the transaction reference')
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    if ([string]$reference.status -cne 'passed' -or [string]$reference.scene -cne $script:PostcheckScene -or
        [string]$reference.suiteId -cne $script:PostcheckSuiteId) {
        $problems.Add('postcheck reference does not describe a passed live-candidate boot-web-v1 attestation')
    }
    $document = $null
    try { $document = Get-JsonFile -Path $path } catch {
        $problems.Add("postcheck attestation is unreadable: $($_.Exception.Message)")
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    if ([int]$document.schemaVersion -ne $script:AttestationSchemaVersion) {
        $problems.Add("postcheck attestation schema '$($document.schemaVersion)' is not current")
    }
    foreach ($field in @('txnId', 'profile')) {
        if ([string]$document[$field] -cne [string]$Record[$field]) {
            $problems.Add("postcheck attestation $field '$($document[$field])' does not match transaction '$($Record[$field])'")
        }
    }
    if ([string]$document.scene -cne $script:PostcheckScene) {
        $problems.Add("postcheck attestation scene '$($document.scene)' is not $($script:PostcheckScene)")
    }
    if ([string]$document.type -cne 'postcheck') {
        $problems.Add("postcheck attestation type '$($document.type)' is not postcheck")
    }
    $gateOkValue = $document.result.gateOk
    if ([string]$document.result.status -cne 'passed') {
        $problems.Add('postcheck attestation result status is not passed')
    }
    if (-not (Test-AutoUpgradeJsonBoolean -Value $gateOkValue)) {
        $problems.Add('postcheck attestation result.gateOk is not a JSON boolean')
    } elseif (-not [bool]$gateOkValue) {
        $problems.Add('postcheck attestation result.gateOk is not true')
    }
    if ([string]$document.probeSuite.id -cne $script:PostcheckSuiteId) {
        $problems.Add("postcheck suite '$($document.probeSuite.id)' is not $($script:PostcheckSuiteId)")
    }
    $rawPath = $null
    try {
        $rawPath = Assert-AutoUpgradePathWithin -Path ([string]$document.rawEvidencePath) -Root $root
    } catch {
        $problems.Add("postcheck raw evidence path is outside this home: $($_.Exception.Message)")
    }
    if ($null -ne $rawPath) {
        if (-not (Test-Path -LiteralPath $rawPath -PathType Leaf)) {
            $problems.Add('postcheck raw evidence is missing')
        } elseif ((Get-FileHashHex -Path $rawPath) -cne [string]$document.rawEvidenceHash) {
            $problems.Add('postcheck raw evidence hash does not match')
        } else {
            try {
                $raw = Get-JsonFile -Path $rawPath
                if ($null -eq $raw) { throw 'raw evidence document is empty' }
                if ([int](Get-EvidenceField -Value $raw -Name 'schemaVersion') -ne $script:AttestationSchemaVersion) {
                    $problems.Add('postcheck raw evidence schema is not current')
                }
                if ([string](Get-EvidenceField -Value $raw -Name 'kind') -cne 'postcheck-raw') {
                    $problems.Add('postcheck raw evidence kind is not postcheck-raw')
                }
                foreach ($field in @('txnId', 'profile')) {
                    $rawValue = [string](Get-EvidenceField -Value $raw -Name $field)
                    $mainValue = [string](Get-EvidenceField -Value $document -Name $field)
                    if ($rawValue -cne $mainValue) {
                        $problems.Add("postcheck raw evidence $field '$rawValue' does not match '$mainValue'")
                    }
                }
                $rawScene = [string](Get-EvidenceField -Value $raw -Name 'scene')
                if ($rawScene -cne [string]$document.scene) {
                    $problems.Add("postcheck raw evidence scene '$rawScene' does not match '$($document.scene)'")
                }
                $rawIdentity = Get-EvidenceField -Value $raw -Name 'artifactIdentity'
                foreach ($field in @('liveManifest', 'liveOwnership', 'livePath')) {
                    $rawValue = [string](Get-EvidenceField -Value $rawIdentity -Name $field)
                    $mainValue = [string](Get-EvidenceField -Value $document.artifactIdentity -Name $field)
                    if ([string]::IsNullOrWhiteSpace($rawValue) -or $rawValue -cne $mainValue) {
                        $problems.Add("postcheck raw evidence artifactIdentity.$field does not match the attestation")
                    }
                }
                $rawGate = Get-EvidenceField -Value $raw -Name 'gate'
                $rawGateOk = Get-EvidenceField -Value $rawGate -Name 'ok'
                if (-not (Test-AutoUpgradeJsonBoolean -Value $rawGateOk)) {
                    $problems.Add('postcheck raw evidence gate.ok is not a JSON boolean')
                } elseif (-not [bool]$rawGateOk) {
                    $problems.Add('postcheck raw evidence gate.ok is not true while the attestation passed')
                }
                if ([string](Get-EvidenceField -Value $rawGate -Name 'status') -cne [string]$document.result.httpStatus) {
                    $problems.Add('postcheck raw evidence gate status does not match the attestation result')
                }
                $rawMarker = Get-EvidenceField -Value $rawGate -Name 'marker'
                if (-not (Test-AutoUpgradeJsonBoolean -Value $rawMarker)) {
                    $problems.Add('postcheck raw evidence gate.marker is not a JSON boolean')
                } elseif ([bool]$rawMarker -ne [bool]$document.result.marker) {
                    $problems.Add('postcheck raw evidence gate marker does not match the attestation result')
                }
                $rawHost = Get-EvidenceField -Value $raw -Name 'hostDescriptor'
                foreach ($field in @('executable', 'version')) {
                    $rawValue = [string](Get-EvidenceField -Value $rawHost -Name $field)
                    $mainValue = [string](Get-EvidenceField -Value $document.hostDescriptor -Name $field)
                    if ($rawValue -cne $mainValue) {
                        $problems.Add("postcheck raw evidence hostDescriptor.$field does not match the attestation")
                    }
                }
            } catch {
                $problems.Add("postcheck raw evidence is unreadable or invalid: $($_.Exception.Message)")
            }
        }
    }
    if (-not (Test-Path -LiteralPath ([string]$Record.livePath) -PathType Container)) {
        $problems.Add('current live profile is missing')
    } else {
        $currentOwnership = Get-ProfileOwnershipFingerprint -ProfilePath $Record.livePath
        $attestedOwnership = [string]$document.artifactIdentity.liveOwnership
        if ([string]::IsNullOrWhiteSpace($attestedOwnership) -or $currentOwnership -cne $attestedOwnership) {
            $problems.Add('current live ownership no longer matches the postcheck attestation')
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$document.hostDescriptor.executable) -or
        [string]::IsNullOrWhiteSpace([string]$document.hostDescriptor.version)) {
        $problems.Add('postcheck attestation lacks the host executable/version')
    }
    return [pscustomobject]@{
        ok        = ($problems.Count -eq 0)
        problems  = $problems.ToArray()
        reference = $reference
        document  = $document
    }
}

Export-ModuleMember -Function @(
    'Get-AutoUpgradeAttestationRoot'
    'Get-AutoUpgradeRecordDataRoot'
    'Write-AutoUpgradePostcheckAttestation'
    'Test-AutoUpgradePostcheckEvidence'
)