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
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.ToolProbe.psm1')

$script:AttestationSchemaVersion = 1
$script:PostcheckSuiteId = 'boot-web-v1'
$script:PostcheckSuiteVersion = 4
$script:ToolProbeSuiteId = 'tool-ab-v2'
$script:ToolProbeSuiteVersion = 6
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

function Test-EvidencePathEquals {
    <# .SYNOPSIS  Compare normalized paths using the host filesystem's case policy. #>
    param([AllowNull()][string]$Left, [AllowNull()][string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) { return $false }
    try {
        $leftFull = [System.IO.Path]::GetFullPath($Left).TrimEnd('\', '/')
        $rightFull = [System.IO.Path]::GetFullPath($Right).TrimEnd('\', '/')
    } catch { return $false }
    $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    return [string]::Equals($leftFull, $rightFull, $comparison)
}

function Get-AutoUpgradeAttestationRoot {
    param([Parameter(Mandatory = $true)][string]$DshHome)
    return (Join-Path (Join-Path $DshHome 'auto-upgrade') 'attestations')
}

function Get-AutoUpgradeRecordDataRoot {
    param([Parameter(Mandatory = $true)]$Record)
    return (Split-Path -Parent (Split-Path -Parent ([string]$Record.recordPath)))
}

function Test-EvidenceExecutableEquals {
    <# .SYNOPSIS Compare two executable paths with the same platform path semantics. #>
    param([AllowNull()][string]$Left, [AllowNull()][string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) { return $false }
    try {
        $leftFull = [System.IO.Path]::GetFullPath($Left).TrimEnd('\', '/')
        $rightFull = [System.IO.Path]::GetFullPath($Right).TrimEnd('\', '/')
        $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
        return [string]::Equals($leftFull, $rightFull, $comparison)
    } catch {
        return [string]::Equals($Left, $Right, [System.StringComparison]::OrdinalIgnoreCase)
    }
}

function ConvertTo-PostcheckGateEvidence {
    param([Parameter(Mandatory = $true)]$Gate)
    # Legacy v3 gates predate the probe. A missing property is equivalent to "no probe";
    # the suite validator, not this converter, decides whether that is acceptable.
    $probe = if ($Gate -is [System.Collections.IDictionary]) {
        if ($Gate.Contains('hostProbe')) { $Gate['hostProbe'] } else { $null }
    } elseif ($Gate.PSObject.Properties['hostProbe']) { $Gate.hostProbe } else { $null }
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
        hostProbe  = if ($null -eq $probe) {
            $null
        } else {
            [ordered]@{
                schemaVersion = [int]$probe.schemaVersion
                kind          = [string]$probe.kind
                ok            = [bool]$probe.ok
                status        = [string]$probe.status
                endpoint      = [string]$probe.endpoint
                durationMs    = [int]$probe.durationMs
                entryCount    = [int]$probe.entryCount
                activeCount   = [int]$probe.activeCount
                entries       = @($probe.entries | ForEach-Object {
                        [ordered]@{
                            entryId    = [string]$_.entryId
                            moduleName = [string]$_.moduleName
                            enabled    = [bool]$_.enabled
                            fiberPhase = [string]$_.fiberPhase
                        }
                    })
                error         = $probe.error
            }
        }
    }
}

function New-AutoUpgradePostcheckPlanSeed {
    <# .SYNOPSIS  Canonical fields bound by a postcheck plan hash. #>
    param(
        [Parameter(Mandatory = $true)][string]$TxnId,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$Scene,
        [Parameter(Mandatory = $true)][string]$Suite,
        [AllowNull()][string]$HostExecutable,
        [AllowNull()][string]$HostVersion,
        [AllowNull()][string]$HostSource,
        [AllowNull()][string]$HostPackageRoot,
        [AllowNull()][string]$LiveOwnership,
        [AllowNull()][object]$ToolPlan
    )
    $seed = [ordered]@{
        txnId = $TxnId
        profile = $Profile
        scene = $Scene
        suite = $Suite
        hostExecutable = $HostExecutable
        hostVersion = $HostVersion
        hostSource = $HostSource
        hostPackageRoot = $HostPackageRoot
        liveOwnership = $LiveOwnership
    }
    # Tool evidence must bind the exact matrix, not just the identity. Older suites keep the
    # original seed shape so their historical plan hashes remain verifiable.
    if ($null -ne $ToolPlan) { $seed['toolPlan'] = $ToolPlan }
    return $seed
}

function Get-EvidenceToolArgumentsHash {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    return Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $Value) -Length 64
}

function ConvertTo-ToolProbeV2Evidence {
    param([Parameter(Mandatory = $true)][object]$Report)
    $sceneA = Get-EvidenceField -Value $Report -Name 'sceneA'
    $sceneB = Get-EvidenceField -Value $Report -Name 'sceneB'
    foreach ($pair in @(@('A', $sceneA), @('B', $sceneB))) {
        $label = $pair[0]
        $scene = $pair[1]
        if ($null -eq $scene) { throw "postcheck tool probe report is missing scene$label" }
        if ((Get-EvidenceField -Value $scene -Name 'hostIdentity') -isnot [string] -or
            (Get-EvidenceField -Value $scene -Name 'candidateHash') -isnot [string] -or
            [string]::IsNullOrWhiteSpace([string](Get-EvidenceField -Value $scene -Name 'hostIdentity')) -or
            [string]::IsNullOrWhiteSpace([string](Get-EvidenceField -Value $scene -Name 'candidateHash'))) {
            throw "postcheck tool probe report scene$label requires string hostIdentity and candidateHash"
        }
    }
    $summary = Get-EvidenceField -Value $Report -Name 'summary'
    if ($null -eq $summary) { throw 'postcheck tool probe report is missing its summary' }
    $rawProbes = @(Get-EvidenceField -Value $Report -Name 'probes')
    if ($rawProbes.Count -lt 1) { throw 'postcheck tool probe report contains no probes' }
    $counts = [ordered]@{ regressions = 0; warnings = 0; preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0 }
    $safeProbes = @()
    foreach ($probe in $rawProbes) {
        $id = [string](Get-EvidenceField -Value $probe -Name 'id')
        $tool = [string](Get-EvidenceField -Value $probe -Name 'tool')
        if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($tool)) {
            throw 'postcheck tool probe probe requires id and tool'
        }
        $rawOutcomes = Get-EvidenceField -Value $probe -Name 'outcomes'
        if ($null -eq $rawOutcomes) { throw "postcheck tool probe '$id' is missing its A/B outcomes" }
        $outcomeA = Get-ToolOutcomeSnapshot -Outcome (Get-EvidenceField -Value $rawOutcomes -Name 'A')
        $outcomeB = Get-ToolOutcomeSnapshot -Outcome (Get-EvidenceField -Value $rawOutcomes -Name 'B')
        $decision = Get-ToolDecision -OutcomeA $outcomeA -OutcomeB $outcomeB -Tool $tool -WarningMs 1000
        $classification = [string](Get-EvidenceField -Value $probe -Name 'classification')
        if ($classification -cne [string]$decision.classification) {
            throw "postcheck tool probe '$id' classification '$classification' is not derived from its A/B outcomes ('$($decision.classification)')"
        }
        if ([string]$decision.classification -in @('regression', 'invalid-evidence')) {
            throw "postcheck tool probe '$id' classification '$classification' vetoes promotion"
        }
        $probeSceneA = Get-EvidenceField -Value $probe -Name 'sceneA'
        $probeSceneB = Get-EvidenceField -Value $probe -Name 'sceneB'
        foreach ($pair in @(@('A', $probeSceneA, $sceneA), @('B', $probeSceneB, $sceneB))) {
            $label = $pair[0]
            $probeScene = $pair[1]
            $reportScene = $pair[2]
            if ($null -eq $probeScene) { throw "postcheck tool probe '$id' is missing its scene$label identity" }
            if ([string](Get-EvidenceField -Value $probeScene -Name 'hostIdentity') -cne [string](Get-EvidenceField -Value $reportScene -Name 'hostIdentity') -or
                [string](Get-EvidenceField -Value $probeScene -Name 'candidateHash') -cne [string](Get-EvidenceField -Value $reportScene -Name 'candidateHash')) {
                throw "postcheck tool probe '$id' scene$label identity does not match the report"
            }
        }
        $argumentsHash = [string](Get-EvidenceField -Value $probe -Name 'argumentsHash')
        $rawArguments = Get-EvidenceField -Value $probe -Name 'arguments'
        if ($null -eq $rawArguments) { $rawArguments = Get-EvidenceField -Value $probe -Name 'request' }
        if ($null -ne $rawArguments) {
            $computedHash = Get-EvidenceToolArgumentsHash -Value $rawArguments
            if (-not [string]::IsNullOrWhiteSpace($argumentsHash) -and $argumentsHash -cne $computedHash) {
                throw "postcheck tool probe '$id' argumentsHash does not match its arguments"
            }
            $argumentsHash = $computedHash
        }
        if ([string]::IsNullOrWhiteSpace($argumentsHash)) {
            $argumentsHash = Get-ShortHash -Text '' -Length 64
        }
        if ($argumentsHash -notmatch '^[0-9a-f]{64}$') {
            throw "postcheck tool probe '$id' requires a 64-hex argumentsHash"
        }
        switch ([string]$decision.classification) {
            'warning' { $counts.warnings++ }
            'pre-existing' { $counts.preExisting++ }
            'official-absorption' { $counts.officialAbsorptions++ }
        }
        $safeProbes += [ordered]@{
            id             = $id
            tool           = $tool
            classification = [string]$decision.classification
            veto           = $false
            warningReasons = @(Get-EvidenceField -Value $probe -Name 'warningReasons' | ForEach-Object { [string]$_ })
            fixture        = [string](Get-EvidenceField -Value $probe -Name 'fixture')
            argumentsHash  = $argumentsHash
            sceneA         = [ordered]@{
                hostIdentity  = [string](Get-EvidenceField -Value $probeSceneA -Name 'hostIdentity')
                candidateHash = [string](Get-EvidenceField -Value $probeSceneA -Name 'candidateHash')
            }
            sceneB         = [ordered]@{
                hostIdentity  = [string](Get-EvidenceField -Value $probeSceneB -Name 'hostIdentity')
                candidateHash = [string](Get-EvidenceField -Value $probeSceneB -Name 'candidateHash')
            }
            durations      = [ordered]@{ A = [double]$outcomeA.durationMs; B = [double]$outcomeB.durationMs }
            outcomes       = [ordered]@{ A = $outcomeA; B = $outcomeB }
        }
    }
    foreach ($field in @('total', 'regressions', 'warnings', 'preExisting', 'officialAbsorptions', 'invalidEvidence')) {
        $expected = if ($field -eq 'total') { $rawProbes.Count } else { [int]$counts[$field] }
        $rawValue = Get-EvidenceField -Value $summary -Name $field
        $parsed = 0
        if (-not [int]::TryParse([string]$rawValue, [ref]$parsed) -or $parsed -ne $expected) {
            throw "postcheck tool probe summary.$field '$rawValue' does not match the probes ($expected)"
        }
    }
    $veto = [bool]($counts.regressions -gt 0 -or $counts.invalidEvidence -gt 0)
    $rawVeto = Get-EvidenceField -Value $summary -Name 'veto'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $rawVeto)) { throw 'postcheck tool probe summary.veto must be a JSON boolean' }
    if ($veto -or [bool]$rawVeto) { throw 'postcheck tool probe report vetoes promotion' }
    $passed = Get-EvidenceField -Value $summary -Name 'passed'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $passed) -or -not [bool]$passed) { throw 'postcheck tool probe report is not passed' }
    return [ordered]@{
        schemaVersion = 2
        kind          = 'tool-ab-v2'
        sceneA        = [ordered]@{
            hostIdentity  = [string](Get-EvidenceField -Value $sceneA -Name 'hostIdentity')
            candidateHash = [string](Get-EvidenceField -Value $sceneA -Name 'candidateHash')
        }
        sceneB        = [ordered]@{
            hostIdentity  = [string](Get-EvidenceField -Value $sceneB -Name 'hostIdentity')
            candidateHash = [string](Get-EvidenceField -Value $sceneB -Name 'candidateHash')
        }
        summary       = [ordered]@{
            total               = $rawProbes.Count
            passed              = $true
            veto                = $false
            regressions         = 0
            warnings            = [int]$counts.warnings
            preExisting         = [int]$counts.preExisting
            officialAbsorptions = [int]$counts.officialAbsorptions
            invalidEvidence     = 0
        }
        probes        = @($safeProbes)
    }
}

function ConvertTo-ToolProbeEvidence {
    <#
    .SYNOPSIS  Recompute and validate a tool A/B report from its probes, never its claims.
    .DESCRIPTION
    A caller-provided summary is a claim. The classifications are the measurement: pass/warning/
    pre-existing/official-absorption are acceptable, regression/invalid-evidence are not. Counts and
    the veto are recomputed from the probes and must equal the raw summary, so neither a green
    summary over a red probe nor a red summary over green probes can be laundered into evidence.
    #>
    param([Parameter(Mandatory = $true)][object]$Report, [switch]$RequireV2)
    $kind = [string](Get-EvidenceField -Value $Report -Name 'kind')
    if ($kind -eq 'tool-ab-v2') { return ConvertTo-ToolProbeV2Evidence -Report $Report }
    if ($RequireV2) {
        throw "postcheck core evidence requires tool-ab-v2; legacy kind '$kind' is read-only"
    }
    if ($kind -ne 'tool-ab-v1') { throw "postcheck tool probe kind '$kind' is not tool-ab-v1 or tool-ab-v2" }
    $schemaValue = Get-EvidenceField -Value $Report -Name 'schemaVersion'
    if ($null -ne $schemaValue -and [string]$schemaValue -ne '1') {
        throw "postcheck tool probe schemaVersion '$schemaValue' is not 1"
    }
    $sceneA = Get-EvidenceField -Value $Report -Name 'sceneA'
    $sceneB = Get-EvidenceField -Value $Report -Name 'sceneB'
    foreach ($pair in @(@('A', $sceneA), @('B', $sceneB))) {
        $label = $pair[0]
        $scene = $pair[1]
        if ($null -eq $scene) { throw "postcheck tool probe report is missing scene$label" }
        $sceneHost = Get-EvidenceField -Value $scene -Name 'hostIdentity'
        $sceneHash = Get-EvidenceField -Value $scene -Name 'candidateHash'
        if ($sceneHost -isnot [string] -or $sceneHash -isnot [string] -or
            [string]::IsNullOrWhiteSpace($sceneHost) -or
            [string]::IsNullOrWhiteSpace($sceneHash)) {
            throw "postcheck tool probe report scene$label requires string hostIdentity and candidateHash"
        }
    }
    $summary = Get-EvidenceField -Value $Report -Name 'summary'
    if ($null -eq $summary) { throw 'postcheck tool probe report is missing its summary' }
    $summaryVeto = Get-EvidenceField -Value $summary -Name 'veto'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $summaryVeto)) { throw 'postcheck tool probe summary.veto must be a JSON boolean' }
    if ([bool]$summaryVeto) { throw 'postcheck tool probe report vetoes promotion' }
    $summaryPassed = Get-EvidenceField -Value $summary -Name 'passed'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $summaryPassed) -or -not [bool]$summaryPassed) {
        throw 'postcheck tool probe report is not passed'
    }
    $rawProbes = Get-EvidenceField -Value $Report -Name 'probes'
    if ($null -eq $rawProbes) { throw 'postcheck tool probe report probes must be an array' }
    # A single-element array is unrolled by PowerShell property access. Bind it back to a list.
    $probes = @($rawProbes)
    if ($probes.Count -lt 1) { throw 'postcheck tool probe report contains no probes' }
    $counts = [ordered]@{ regressions = 0; warnings = 0; preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0 }
    $safeProbes = @()
    foreach ($probe in $probes) {
        $id = [string](Get-EvidenceField -Value $probe -Name 'id')
        $tool = [string](Get-EvidenceField -Value $probe -Name 'tool')
        if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($tool)) {
            throw 'postcheck tool probe probe requires id and tool'
        }
        $classification = [string](Get-EvidenceField -Value $probe -Name 'classification')
        if ($classification -notin @('pass', 'warning', 'pre-existing', 'official-absorption')) {
            throw "postcheck tool probe '$id' classification '$classification' is not acceptable evidence"
        }
        $probeVeto = Get-EvidenceField -Value $probe -Name 'veto'
        if (-not (Test-AutoUpgradeJsonBoolean -Value $probeVeto)) { throw "postcheck tool probe '$id' veto must be a JSON boolean" }
        if ([bool]$probeVeto) { throw "postcheck tool probe '$id' vetoes promotion" }
        $probeSceneA = Get-EvidenceField -Value $probe -Name 'sceneA'
        $probeSceneB = Get-EvidenceField -Value $probe -Name 'sceneB'
        foreach ($pair in @(@('A', $probeSceneA, $sceneA), @('B', $probeSceneB, $sceneB))) {
            $label = $pair[0]
            $probeScene = $pair[1]
            $reportScene = $pair[2]
            if ($null -eq $probeScene) { throw "postcheck tool probe '$id' is missing its scene$label identity" }
            if ([string](Get-EvidenceField -Value $probeScene -Name 'hostIdentity') -cne [string](Get-EvidenceField -Value $reportScene -Name 'hostIdentity') -or
                [string](Get-EvidenceField -Value $probeScene -Name 'candidateHash') -cne [string](Get-EvidenceField -Value $reportScene -Name 'candidateHash')) {
                throw "postcheck tool probe '$id' scene$label identity does not match the report"
            }
        }
        switch ($classification) {
            'warning' { $counts.warnings++ }
            'pre-existing' { $counts.preExisting++ }
            'official-absorption' { $counts.officialAbsorptions++ }
        }
        $argumentsHash = [string](Get-EvidenceField -Value $probe -Name 'argumentsHash')
        $rawArguments = Get-EvidenceField -Value $probe -Name 'arguments'
        if ($null -eq $rawArguments) { $rawArguments = Get-EvidenceField -Value $probe -Name 'request' }
        if ($null -ne $rawArguments) {
            $computedHash = Get-EvidenceToolArgumentsHash -Value $rawArguments
            if (-not [string]::IsNullOrWhiteSpace($argumentsHash) -and $argumentsHash -cne $computedHash) {
                throw "postcheck tool probe '$id' argumentsHash does not match its arguments"
            }
            $argumentsHash = $computedHash
        }
        if ($argumentsHash -notmatch '^[0-9a-f]{64}$') {
            throw "postcheck tool probe '$id' requires a 64-hex argumentsHash"
        }
        $safeProbes += [ordered]@{
            id             = $id
            tool           = $tool
            classification = $classification
            veto           = $false
            warningReasons = @(Get-EvidenceField -Value $probe -Name 'warningReasons' | ForEach-Object { [string]$_ })
            fixture        = [string](Get-EvidenceField -Value $probe -Name 'fixture')
            argumentsHash  = $argumentsHash
            sceneA         = [ordered]@{
                hostIdentity  = [string](Get-EvidenceField -Value $probeSceneA -Name 'hostIdentity')
                candidateHash = [string](Get-EvidenceField -Value $probeSceneA -Name 'candidateHash')
            }
            sceneB         = [ordered]@{
                hostIdentity  = [string](Get-EvidenceField -Value $probeSceneB -Name 'hostIdentity')
                candidateHash = [string](Get-EvidenceField -Value $probeSceneB -Name 'candidateHash')
            }
            durationMsA    = [double](Get-EvidenceField -Value $probe -Name 'durationMsA')
            durationMsB    = [double](Get-EvidenceField -Value $probe -Name 'durationMsB')
        }
    }
    # The raw summary must agree with the recomputed measurement field by field.
    foreach ($field in @('total', 'regressions', 'warnings', 'preExisting', 'officialAbsorptions', 'invalidEvidence')) {
        $expected = if ($field -eq 'total') { $probes.Count } else { [int]$counts[$field] }
        $rawValue = Get-EvidenceField -Value $summary -Name $field
        $parsed = 0
        if (-not [int]::TryParse([string]$rawValue, [ref]$parsed) -or $parsed -ne $expected) {
            throw "postcheck tool probe summary.$field '$rawValue' does not match the probes ($expected)"
        }
    }
    return [ordered]@{
        schemaVersion = 1
        kind          = 'tool-ab-v1'
        sceneA        = [ordered]@{
            hostIdentity  = [string](Get-EvidenceField -Value $sceneA -Name 'hostIdentity')
            candidateHash = [string](Get-EvidenceField -Value $sceneA -Name 'candidateHash')
        }
        sceneB        = [ordered]@{
            hostIdentity  = [string](Get-EvidenceField -Value $sceneB -Name 'hostIdentity')
            candidateHash = [string](Get-EvidenceField -Value $sceneB -Name 'candidateHash')
        }
        summary       = [ordered]@{
            total               = $probes.Count
            passed              = $true
            veto                = $false
            regressions         = 0
            warnings            = [int]$counts.warnings
            preExisting         = [int]$counts.preExisting
            officialAbsorptions = [int]$counts.officialAbsorptions
            invalidEvidence     = 0
        }
        probes        = @($safeProbes)
    }
}

function ConvertTo-ToolProbePlan {
    <# .SYNOPSIS  The immutable tool matrix part of a postcheck plan hash. #>
    param([Parameter(Mandatory = $true)][object]$Evidence)
    $sceneA = Get-EvidenceField -Value $Evidence -Name 'sceneA'
    $sceneB = Get-EvidenceField -Value $Evidence -Name 'sceneB'
    $probes = @((Get-EvidenceField -Value $Evidence -Name 'probes') | ForEach-Object {
            [ordered]@{
                id            = [string](Get-EvidenceField -Value $_ -Name 'id')
                tool          = [string](Get-EvidenceField -Value $_ -Name 'tool')
                argumentsHash = [string](Get-EvidenceField -Value $_ -Name 'argumentsHash')
            }
        })
    return [ordered]@{
        sceneA = [ordered]@{
            hostIdentity  = [string](Get-EvidenceField -Value $sceneA -Name 'hostIdentity')
            candidateHash = [string](Get-EvidenceField -Value $sceneA -Name 'candidateHash')
        }
        sceneB = [ordered]@{
            hostIdentity  = [string](Get-EvidenceField -Value $sceneB -Name 'hostIdentity')
            candidateHash = [string](Get-EvidenceField -Value $sceneB -Name 'candidateHash')
        }
        probes = @($probes)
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
        [AllowNull()]$HostDescriptor,
        [AllowNull()][string]$AttemptId,
        [string]$Now,
        [ValidateSet('live-candidate', 'live-base')][string]$Scene = 'live-candidate',
        [switch]$RequireHostProbe,
        [AllowNull()][object]$ToolProbe,
        [switch]$RequireToolProbe
    )
    if ([string]::IsNullOrWhiteSpace($Now)) { $Now = (Get-Date).ToString('o') }
    if ($RequireToolProbe -and $null -eq $ToolProbe) { throw 'postcheck tool probe report is required' }
    $toolProbeEvidence = $null
    $recordTargetKind = [string](Get-EvidenceField -Value $Record -Name 'targetKind')
    # A core target is allowed a legacy v1 matrix (it normally has none), while a plugin
    # upgrade must mint v2. The matrix-presence rule lives in Test-AutoUpgradePostcheckMatrixRequired.
    $requiresV2 = if ($recordTargetKind -eq 'core') { $false } else {
        Test-AutoUpgradeToolAbV2Required -TargetKind $recordTargetKind `
            -Target (Get-EvidenceField -Value $Record -Name 'target')
    }
    if ($null -ne $ToolProbe) {
        $toolProbeEvidence = ConvertTo-ToolProbeEvidence -Report $ToolProbe -RequireV2:$requiresV2
        # A legacy v1 matrix stays readable but is never minted afresh for core: core's own
        # evidence is the boot suite, so a fresh v1 pair would only mislead Commit.
        if ($recordTargetKind -eq 'core' -and [int]$toolProbeEvidence.schemaVersion -eq 1) {
            throw "postcheck tool-ab-v1 evidence is legacy read-only; a core attestation must not mint a fresh v1 pair"
        }
    }
    $toolSuiteId = if ($null -ne $toolProbeEvidence -and [int]$toolProbeEvidence.schemaVersion -eq 2) {
        $script:ToolProbeSuiteId
    } else {
        'tool-ab-v1'
    }
    $toolSuiteVersion = if ($toolSuiteId -ceq 'tool-ab-v2') { $script:ToolProbeSuiteVersion } else { 5 }
    $suiteId = if ($null -ne $toolProbeEvidence) { $toolSuiteId } else { $script:PostcheckSuiteId }
    $suiteVersion = if ($null -ne $toolProbeEvidence) {
        $toolSuiteVersion
    } elseif ($RequireHostProbe) {
        $script:PostcheckSuiteVersion
    } else {
        3
    }
    $gateOk = Get-EvidenceField -Value $Gate -Name 'ok'
    $gateTimedOut = Get-EvidenceField -Value $Gate -Name 'timedOut'
    $gateMarker = Get-EvidenceField -Value $Gate -Name 'marker'
    foreach ($field in @(
            @{ Name = 'ok'; Value = $gateOk }
            @{ Name = 'timedOut'; Value = $gateTimedOut }
            @{ Name = 'marker'; Value = $gateMarker }
        )) {
        if (-not (Test-AutoUpgradeJsonBoolean -Value $field.Value)) {
            throw "postcheck gate $($field.Name) must be a JSON boolean before evidence is written"
        }
    }
    if ($Scene -eq 'live-candidate' -and [string]::IsNullOrWhiteSpace($AttemptId)) {
        throw 'postcheck live-candidate evidence requires an attemptId'
    }
    if ($null -ne $toolProbeEvidence) {
        # The tool A/B matrix is pre-change evidence about tools. Pairing it with a suite that
        # never asked the live host what it loaded would let a tool report vouch for a host
        # nothing verified.
        $toolGateProbe = if ($Gate -is [System.Collections.IDictionary]) {
            if ($Gate.Contains('hostProbe')) { $Gate['hostProbe'] } else { $null }
        } elseif ($Gate.PSObject.Properties['hostProbe']) { $Gate.hostProbe } else { $null }
        if ($null -eq $toolGateProbe) {
            throw 'postcheck tool probe evidence requires the live host-RPC probe'
        }
    }
    # Resolve and cross-check the host identity before creating the attestation directory or
    # writing any file. The descriptor is not allowed to relabel the executable Gate actually
    # launched, even when both values come from a caller.
    $gateExecutable = [string](Get-EvidenceField -Value $Gate -Name 'hostExecutable')
    if ($null -ne $HostDescriptor) {
        $descriptorDocument = [ordered]@{
            executable      = [string]$HostDescriptor.executable
            version         = [string]$HostDescriptor.version
            source          = [string]$HostDescriptor.source
            packageJson     = [string]$HostDescriptor.packageJson
            packageRoot     = [string]$HostDescriptor.packageRoot
            nodeModulesRoot = [string]$HostDescriptor.nodeModulesRoot
            node            = [string]$HostDescriptor.node
            pnpm            = [string]$HostDescriptor.pnpm
        }
        if ([string]::IsNullOrWhiteSpace($descriptorDocument.executable) -or
            [string]::IsNullOrWhiteSpace($descriptorDocument.version)) {
            throw 'postcheck host descriptor must carry an executable and a version'
        }
        if (-not (Test-EvidenceExecutableEquals -Left $gateExecutable -Right $descriptorDocument.executable)) {
            throw "postcheck host executable mismatch: gate launched '$gateExecutable' but descriptor records '$($descriptorDocument.executable)'"
        }
        $hostExecutable = $descriptorDocument.executable
    } else {
        $hostExecutable = $gateExecutable
        $descriptorDocument = [ordered]@{
            executable      = $hostExecutable
            version         = if ([string]::IsNullOrWhiteSpace($HostVersion)) { $null } else { $HostVersion }
            source          = if ([string]::IsNullOrWhiteSpace($HostSource)) { $null } else { $HostSource }
            packageJson     = $null
            packageRoot     = $null
            nodeModulesRoot = $null
            node            = $null
            pnpm            = $null
        }
    }
    $targetKind = Get-AutoUpgradeTargetKind -TargetKind ([string](Get-EvidenceField -Value $Record -Name 'targetKind'))
    if ($targetKind -eq 'core') {
        # A core transaction's livePath is the packageRoot itself. Accepting an attestation
        # without that binding lets an ambient prefix attest a different installation.
        if ($null -eq $HostDescriptor) {
            throw 'core postcheck evidence requires a fresh host descriptor'
        }
        $descriptorPackageRoot = [string]$descriptorDocument.packageRoot
        if ([string]::IsNullOrWhiteSpace($descriptorPackageRoot)) {
            throw 'core postcheck evidence requires hostDescriptor.packageRoot'
        }
        if (-not (Test-EvidencePathEquals -Left $descriptorPackageRoot -Right ([string]$Record.livePath))) {
            throw "core postcheck hostDescriptor.packageRoot '$descriptorPackageRoot' does not match transaction livePath '$($Record.livePath)'"
        }
    }
    $root = Get-AutoUpgradeAttestationRoot -DshHome $DshHome
    $txDir = Assert-AutoUpgradePathWithin -Path (Join-Path $root ([string]$Record.txnId)) -Root $root
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null

    # One snapshot derives both vectors. Two independent reads could hash 14 files and, worse,
    # describe two different disk states in one attestation.
    $identity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.livePath -TargetKind (Get-AutoUpgradeTargetKind -TargetKind ([string](Get-EvidenceField -Value $Record -Name 'targetKind')))
    $liveOwnership = $identity.ownership
    $liveManifest = $identity.manifest
    $artifactIdentity = [ordered]@{
        liveManifest  = $liveManifest
        liveOwnership = $liveOwnership
        livePath      = [string]$Record.livePath
    }
    $safeGate = ConvertTo-PostcheckGateEvidence -Gate $Gate
    if ($null -ne $toolProbeEvidence) { $safeGate['toolProbe'] = $toolProbeEvidence }
    $stamp = ([datetimeoffset]::Parse($Now)).ToString('yyyyMMdd-HHmmss-fff')
    # Timestamp alone collides when two independent attempts capture the same millisecond.
    # A nonce makes the raw/main pair a new immutable artifact instead of overwriting evidence.
    $nonce = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $baseName = "$($Record.txnId)-$stamp-$nonce-postcheck"
    $rawPath = Join-Path $txDir "$baseName-raw.json"
    $rawDocument = [ordered]@{
        schemaVersion    = $script:AttestationSchemaVersion
        kind             = 'postcheck-raw'
        txnId            = [string]$Record.txnId
        profile          = [string]$Record.profile
        scene            = $Scene
        capturedAt       = $Now
        attemptId        = if ([string]::IsNullOrWhiteSpace($AttemptId)) { $null } else { $AttemptId }
        hostDescriptor   = $descriptorDocument
        artifactIdentity = $artifactIdentity
        gate             = $safeGate
    }
    Write-TextAtomic -Path $rawPath -Text ((ConvertTo-CanonicalJson -Value $rawDocument) + "`n")
    $rawHash = Get-FileHashHex -Path $rawPath

    $status = if ([bool]$gateOk) { 'passed' } else { 'failed' }
    $toolPlan = if ($null -ne $toolProbeEvidence) { ConvertTo-ToolProbePlan -Evidence $toolProbeEvidence } else { $null }
    $planSeed = New-AutoUpgradePostcheckPlanSeed -TxnId ([string]$Record.txnId) -Profile ([string]$Record.profile) `
        -Scene $Scene -Suite $suiteId -HostExecutable $descriptorDocument.executable `
        -HostVersion $descriptorDocument.version -HostSource $descriptorDocument.source `
        -HostPackageRoot $descriptorDocument.packageRoot -LiveOwnership $liveOwnership -ToolPlan $toolPlan
    $planHash = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $planSeed) -Length 64
    $gateProbe = if ($Gate -is [System.Collections.IDictionary]) {
        if ($Gate.Contains('hostProbe')) { $Gate['hostProbe'] } else { $null }
    } elseif ($Gate.PSObject.Properties['hostProbe']) { $Gate.hostProbe } else { $null }
    $document = [ordered]@{
        schemaVersion    = $script:AttestationSchemaVersion
        type             = 'postcheck'
        attestationId    = $baseName
        txnId            = [string]$Record.txnId
        profile          = [string]$Record.profile
        scene            = $Scene
        createdAt        = $Now
        attemptId        = if ([string]::IsNullOrWhiteSpace($AttemptId)) { $null } else { $AttemptId }
        hostDescriptor   = $descriptorDocument
        artifactIdentity = $artifactIdentity
        probeSuite       = [ordered]@{
            id      = $suiteId
            version = $suiteVersion
            planHash = $planHash
        }
        result           = [ordered]@{
            status     = $status
            gateOk     = $gateOk
            httpStatus = $Gate.status
            marker     = $gateMarker
            durationMs = [int]$Gate.durationMs
            hostProbeStatus = if ($null -eq $gateProbe) { $null } else { [string]$gateProbe.status }
            hostProbeEntryCount = if ($null -eq $gateProbe) { $null } else { [int]$gateProbe.entryCount }
            toolProbeStatus = if ($null -eq $toolProbeEvidence) { $null } else { 'passed' }
            toolProbeTotal = if ($null -eq $toolProbeEvidence) { $null } else { [int]$toolProbeEvidence.summary.total }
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
        suiteId   = $suiteId
        status    = $status
        scene     = $Scene
        attemptId = if ([string]::IsNullOrWhiteSpace($AttemptId)) { $null } else { $AttemptId }
        createdAt = $Now
    }
}

function Test-AutoUpgradePostcheckEvidence {
    <#
    .SYNOPSIS  Validate the latest postcheck attestation against the current transaction and live profile.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [ValidateSet('live-candidate', 'live-base')][string]$Scene = 'live-candidate',
        [AllowNull()]$HostDescriptor
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $recordTargetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
    $recordLivePath = [string](Get-EvidenceField -Value $Record -Name 'livePath')
    if ($recordTargetKind -eq 'core') {
        if ($null -eq $HostDescriptor) {
            $problems.Add('core postcheck requires a fresh host descriptor bound to the transaction livePath')
        } else {
            $descriptorPackageRoot = [string](Get-EvidenceField -Value $HostDescriptor -Name 'packageRoot')
            if ([string]::IsNullOrWhiteSpace($descriptorPackageRoot)) {
                $problems.Add('core postcheck host descriptor is missing its packageRoot')
            } elseif (-not (Test-EvidencePathEquals -Left $descriptorPackageRoot -Right $recordLivePath)) {
                $problems.Add("core postcheck hostDescriptor.packageRoot '$descriptorPackageRoot' does not match transaction livePath '$recordLivePath'")
            }
        }
    }
    if ($Scene -eq 'live-candidate') {
        $verifiedHostDigest = [string](Get-EvidenceField -Value $Record -Name 'verificationHostIdentityDigest')
        if ((Get-AutoUpgradeRecordTargetKind -Record $Record) -eq 'core') {
            $promotionDigest = [string](Get-EvidenceField -Value $Record -Name 'promotionHostIdentityDigest')
            if (-not [string]::IsNullOrWhiteSpace($promotionDigest)) { $verifiedHostDigest = $promotionDigest }
        }
        if (-not [string]::IsNullOrWhiteSpace($verifiedHostDigest)) {
            if ($null -eq $HostDescriptor) {
                $problems.Add('current host descriptor is required for a host-bound postcheck')
            } else {
                try {
                    $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $Record
                    $currentIdentity = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $HostDescriptor) -DshHome (Split-Path -Parent $dataRoot)
                    if ((Get-AutoUpgradeHostIdentityDigest -HostDescriptor $currentIdentity) -cne $verifiedHostDigest) {
                        $problems.Add('current host does not match the host that verified the candidate')
                    }
                } catch {
                    $problems.Add("postcheck host identity could not be evaluated: $($_.Exception.Message)")
                }
            }
        }
    }
    $refs = @($Record.attestations | Where-Object {
            [string]$_.type -eq 'postcheck' -and [string]$_.scene -eq $Scene
        })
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
    $referenceSuiteId = [string]$reference.suiteId
    if ([string]$reference.status -cne 'passed' -or [string]$reference.scene -cne $Scene -or
        $referenceSuiteId -notin @($script:PostcheckSuiteId, $script:ToolProbeSuiteId, 'tool-ab-v1')) {
        $problems.Add("postcheck reference does not describe a passed $Scene postcheck attestation")
    }
    $document = $null
    try { $document = Get-JsonFile -Path $path } catch {
        $problems.Add("postcheck attestation is unreadable: $($_.Exception.Message)")
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    $schemaValue = Get-EvidenceField -Value $document -Name 'schemaVersion'
    $schemaVersion = 0
    if (-not [int]::TryParse([string]$schemaValue, [ref]$schemaVersion) -or $schemaVersion -ne $script:AttestationSchemaVersion) {
        $problems.Add("postcheck attestation schema '$schemaValue' is not current")
    }
    $documentTxnId = [string](Get-EvidenceField -Value $document -Name 'txnId')
    $documentProfile = [string](Get-EvidenceField -Value $document -Name 'profile')
    $recordTxnId = [string](Get-EvidenceField -Value $Record -Name 'txnId')
    $recordProfile = [string](Get-EvidenceField -Value $Record -Name 'profile')
    foreach ($field in @(
            @{ Name = 'txnId'; Document = $documentTxnId; Record = $recordTxnId }
            @{ Name = 'profile'; Document = $documentProfile; Record = $recordProfile }
        )) {
        if ($field.Document -cne $field.Record) {
            $problems.Add("postcheck attestation $($field.Name) '$($field.Document)' does not match transaction '$($field.Record)'")
        }
    }
    $documentScene = [string](Get-EvidenceField -Value $document -Name 'scene')
    if ($documentScene -cne $Scene) {
        $problems.Add("postcheck attestation scene '$documentScene' is not $Scene")
    }
    $documentType = [string](Get-EvidenceField -Value $document -Name 'type')
    if ($documentType -cne 'postcheck') {
        $problems.Add("postcheck attestation type '$documentType' is not postcheck")
    }
    $referenceAttempt = [string](Get-EvidenceField -Value $reference -Name 'attemptId')
    $documentAttempt = [string](Get-EvidenceField -Value $document -Name 'attemptId')
    $referenceAttemptMissing = [string]::IsNullOrWhiteSpace($referenceAttempt)
    $documentAttemptMissing = [string]::IsNullOrWhiteSpace($documentAttempt)
    if ($Scene -eq 'live-candidate' -and ($referenceAttemptMissing -or $documentAttemptMissing)) {
        $problems.Add('postcheck live-candidate evidence is missing its attemptId binding')
    } elseif ($referenceAttemptMissing -ne $documentAttemptMissing) {
        $problems.Add('postcheck attestation attemptId is present on only one side of the transaction binding')
    } elseif (-not $referenceAttemptMissing -and $referenceAttempt -cne $documentAttempt) {
        $problems.Add("postcheck attestation attemptId '$documentAttempt' does not match the transaction reference '$referenceAttempt'")
    }

    $result = Get-EvidenceField -Value $document -Name 'result'
    if ($null -eq $result) {
        $problems.Add('postcheck attestation result section is missing')
    }
    $gateOkValue = Get-EvidenceField -Value $result -Name 'gateOk'
    $resultStatus = [string](Get-EvidenceField -Value $result -Name 'status')
    $resultHttpStatus = Get-EvidenceField -Value $result -Name 'httpStatus'
    $resultMarker = Get-EvidenceField -Value $result -Name 'marker'
    if ($resultStatus -cne 'passed') {
        $problems.Add('postcheck attestation result status is not passed')
    }
    if (-not (Test-AutoUpgradeJsonBoolean -Value $gateOkValue)) {
        $problems.Add('postcheck attestation result.gateOk is not a JSON boolean')
    } elseif (-not [bool]$gateOkValue) {
        $problems.Add('postcheck attestation result.gateOk is not true')
    }
    if (-not (Test-AutoUpgradeJsonBoolean -Value $resultMarker)) {
        $problems.Add('postcheck attestation result.marker is not a JSON boolean')
    }

    $artifactIdentity = Get-EvidenceField -Value $document -Name 'artifactIdentity'
    $attestedOwnership = [string](Get-EvidenceField -Value $artifactIdentity -Name 'liveOwnership')
    $attestedLivePath = [string](Get-EvidenceField -Value $artifactIdentity -Name 'livePath')
    $expectedOwnershipField = if ($Scene -eq 'live-base') { 'baseOwnershipFingerprint' } else { 'candidateOwnershipFingerprint' }
    $expectedOwnership = [string](Get-EvidenceField -Value $Record -Name $expectedOwnershipField)
    if ([string]::IsNullOrWhiteSpace($expectedOwnership)) {
        $problems.Add("transaction $expectedOwnershipField is missing for $Scene evidence")
    } elseif ($attestedOwnership -cne $expectedOwnership) {
        $problems.Add("postcheck attestation ownership does not match the transaction $expectedOwnershipField")
    }
    $attestedHostDescriptor = Get-EvidenceField -Value $document -Name 'hostDescriptor'
    $hostExecutable = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name 'executable')
    $hostVersion = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name 'version')
    $hostSource = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name 'source')
    $hostPackageRoot = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name 'packageRoot')
    $hostPackageJson = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name 'packageJson')
    $hostNodeModulesRoot = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name 'nodeModulesRoot')

    $probeSuite = Get-EvidenceField -Value $document -Name 'probeSuite'
    $suiteId = [string](Get-EvidenceField -Value $probeSuite -Name 'id')
    $isToolSuite = $suiteId -in @($script:ToolProbeSuiteId, 'tool-ab-v1')
    if ($suiteId -cne $script:PostcheckSuiteId -and -not $isToolSuite) {
        $problems.Add("postcheck suite '$suiteId' is not $($script:PostcheckSuiteId), $($script:ToolProbeSuiteId), or tool-ab-v1")
    }
    $suiteVersionValue = Get-EvidenceField -Value $probeSuite -Name 'version'
    $suiteVersion = 0
    $allowedVersions = if ($suiteId -ceq 'tool-ab-v1') { @(5) } elseif ($isToolSuite) { @($script:ToolProbeSuiteVersion) } else { @(3, $script:PostcheckSuiteVersion) }
    if (-not ($suiteVersionValue -is [int] -or $suiteVersionValue -is [long]) -or
        -not [int]::TryParse([string]$suiteVersionValue, [ref]$suiteVersion) -or
        $suiteVersion -notin $allowedVersions) {
        $problems.Add("postcheck suite version '$suiteVersionValue' is not valid for suite '$suiteId'")
    }
    $planHash = [string](Get-EvidenceField -Value $probeSuite -Name 'planHash')
    if ($planHash -notmatch '^[0-9a-f]{64}$') {
        $problems.Add('postcheck probe planHash is missing or malformed')
    } elseif (-not $isToolSuite) {
        $expectedPlan = New-AutoUpgradePostcheckPlanSeed -TxnId $recordTxnId -Profile $recordProfile `
            -Scene $Scene -Suite $suiteId -HostExecutable $hostExecutable -HostVersion $hostVersion `
            -HostSource $hostSource -HostPackageRoot $hostPackageRoot -LiveOwnership $attestedOwnership
        $expectedPlanHash = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $expectedPlan) -Length 64
        if ($planHash -cne $expectedPlanHash) {
            $problems.Add('postcheck probe planHash does not match the bound transaction/host/live identity')
        }
    }
    # The tool suite's plan hash is checked against the raw matrix below: it cannot be verified
    # from the attestation alone, because the attestation would then vouch for its own plan.

    # A passed attestation is only current when the host asking to Commit is the same
    # installation that was probed. Version/source/packageRoot are part of that identity,
    # not decoration: the same executable path can be replaced or re-linked.
    if ($null -ne $HostDescriptor) {
        foreach ($field in @('executable', 'version', 'source', 'packageJson', 'packageRoot', 'nodeModulesRoot')) {
            $documentValue = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name $field)
            $currentValue = [string](Get-EvidenceField -Value $HostDescriptor -Name $field)
            if ($documentValue -cne $currentValue) {
                $problems.Add("current host $field '$currentValue' does not match the postcheck attestation '$documentValue'")
            }
        }
        foreach ($field in @('node', 'pnpm')) {
            $documentValue = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name $field)
            $currentValue = [string](Get-EvidenceField -Value $HostDescriptor -Name $field)
            if (-not [string]::IsNullOrWhiteSpace($currentValue) -and $documentValue -cne $currentValue) {
                $problems.Add("current host $field '$currentValue' does not match the postcheck attestation '$documentValue'")
            }
        }
    }

    $rawEvidencePathValue = [string](Get-EvidenceField -Value $document -Name 'rawEvidencePath')
    $rawEvidenceHashValue = [string](Get-EvidenceField -Value $document -Name 'rawEvidenceHash')
    $rawPath = $null
    try {
        $rawPath = Assert-AutoUpgradePathWithin -Path $rawEvidencePathValue -Root $root
    } catch {
        $problems.Add("postcheck raw evidence path is outside this home: $($_.Exception.Message)")
    }
    if ($null -ne $rawPath) {
        if (-not (Test-Path -LiteralPath $rawPath -PathType Leaf)) {
            $problems.Add('postcheck raw evidence is missing')
        } elseif ((Get-FileHashHex -Path $rawPath) -cne $rawEvidenceHashValue) {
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
                if ($rawScene -cne $documentScene) {
                    $problems.Add("postcheck raw evidence scene '$rawScene' does not match '$documentScene'")
                }
                $rawAttempt = [string](Get-EvidenceField -Value $raw -Name 'attemptId')
                $mainAttempt = [string](Get-EvidenceField -Value $document -Name 'attemptId')
                if ($rawAttempt -cne $mainAttempt) {
                    $problems.Add('postcheck raw evidence attemptId does not match the attestation')
                }
                $rawIdentity = Get-EvidenceField -Value $raw -Name 'artifactIdentity'
                foreach ($field in @('liveManifest', 'liveOwnership', 'livePath')) {
                    $rawValue = [string](Get-EvidenceField -Value $rawIdentity -Name $field)
                    $mainValue = [string](Get-EvidenceField -Value $artifactIdentity -Name $field)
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
                if ([string](Get-EvidenceField -Value $rawGate -Name 'status') -cne [string]$resultHttpStatus) {
                    $problems.Add('postcheck raw evidence gate status does not match the attestation result')
                }
                $rawMarker = Get-EvidenceField -Value $rawGate -Name 'marker'
                if (-not (Test-AutoUpgradeJsonBoolean -Value $rawMarker)) {
                    $problems.Add('postcheck raw evidence gate.marker is not a JSON boolean')
                } elseif ([bool]$rawMarker -ne [bool]$resultMarker) {
                    $problems.Add('postcheck raw evidence gate marker does not match the attestation result')
                }
                if ($suiteVersion -ge 4) {
                    # v4 is the first suite that claims the live host was asked what it loaded.
                    # A boot marker alone must not be accepted under this version.
                    $rawProbe = Get-EvidenceField -Value $rawGate -Name 'hostProbe'
                    if ($null -eq $rawProbe) {
                        $problems.Add('postcheck v4 raw evidence is missing gate.hostProbe')
                    } else {
                        $probeSchema = Get-EvidenceField -Value $rawProbe -Name 'schemaVersion'
                        if (-not ($probeSchema -is [int] -or $probeSchema -is [long]) -or [int]$probeSchema -ne 1) {
                            $problems.Add('postcheck v4 raw evidence hostProbe.schemaVersion is not 1')
                        }
                        if ([string](Get-EvidenceField -Value $rawProbe -Name 'kind') -cne 'host-rpc') {
                            $problems.Add('postcheck v4 raw evidence hostProbe.kind is not host-rpc')
                        }
                        $probeOk = Get-EvidenceField -Value $rawProbe -Name 'ok'
                        if (-not (Test-AutoUpgradeJsonBoolean -Value $probeOk)) {
                            $problems.Add('postcheck v4 raw evidence hostProbe.ok is not a JSON boolean')
                        } elseif (-not [bool]$probeOk) {
                            $problems.Add('postcheck v4 raw evidence hostProbe.ok is not true')
                        }
                        if ([string](Get-EvidenceField -Value $rawProbe -Name 'status') -cne 'passed') {
                            $problems.Add('postcheck v4 raw evidence hostProbe.status is not passed')
                        }
                        # Read directly and assign inside a block: a helper return or an if-expression
                        # would unroll a one-element JSON array into a scalar.
                        $probeEntries = $null
                        if ($rawProbe -is [System.Collections.IDictionary]) {
                            $probeEntries = $rawProbe['entries']
                        } else {
                            $probeEntries = $rawProbe.PSObject.Properties['entries'].Value
                        }
                        if ($null -eq $probeEntries -or $probeEntries -isnot [System.Collections.IList]) {
                            $problems.Add('postcheck v4 raw evidence hostProbe.entries is not an array')
                        }
                    }
                }
                if ($isToolSuite) {
                    $rawToolProbe = Get-EvidenceField -Value $rawGate -Name 'toolProbe'
                    if ($null -eq $rawToolProbe) {
                        $problems.Add('postcheck tool-ab-v1 raw evidence is missing gate.toolProbe')
                    } else {
                        $toolSummary = Get-EvidenceField -Value $rawToolProbe -Name 'summary'
                        if ($null -eq $toolSummary) {
                            $problems.Add('postcheck tool-ab-v1 raw evidence is missing toolProbe.summary')
                        } else {
                            $toolVeto = Get-EvidenceField -Value $toolSummary -Name 'veto'
                            if (-not (Test-AutoUpgradeJsonBoolean -Value $toolVeto)) {
                                $problems.Add('postcheck tool-ab-v1 raw evidence toolProbe.summary.veto is not a JSON boolean')
                            } elseif ([bool]$toolVeto) {
                                $problems.Add('postcheck tool-ab-v1 raw evidence toolProbe.summary.veto is true')
                            }
                            $toolPassed = Get-EvidenceField -Value $toolSummary -Name 'passed'
                            if (-not (Test-AutoUpgradeJsonBoolean -Value $toolPassed) -or -not [bool]$toolPassed) {
                                $problems.Add('postcheck tool-ab-v1 raw evidence toolProbe.summary.passed is not true')
                            }
                            $toolTotal = 0
                            if (-not [int]::TryParse([string](Get-EvidenceField -Value $toolSummary -Name 'total'), [ref]$toolTotal) -or $toolTotal -lt 1) {
                                $problems.Add('postcheck tool-ab-v1 raw evidence toolProbe.summary.total is invalid')
                            } elseif ([int](Get-EvidenceField -Value $result -Name 'toolProbeTotal') -ne $toolTotal) {
                                $problems.Add('postcheck tool-ab-v1 result.toolProbeTotal does not match raw evidence')
                            }
                        }
                        $rawToolProbes = $null
                        if ($rawToolProbe -is [System.Collections.IDictionary]) {
                            $rawToolProbes = $rawToolProbe['probes']
                        } else {
                            $rawToolProbes = $rawToolProbe.PSObject.Properties['probes'].Value
                        }
                        if ($rawToolProbes -isnot [System.Collections.IList]) {
                            $problems.Add('postcheck tool-ab-v1 raw evidence toolProbe.probes is not an array')
                        }
                        # Recompute the plan hash from the raw matrix. Same-total replacement of
                        # probe ids/tools/arguments changes the matrix even when hashes are repaired.
                        try {
                            $rawToolEvidence = ConvertTo-ToolProbeEvidence -Report $rawToolProbe
                            $toolPlan = ConvertTo-ToolProbePlan -Evidence $rawToolEvidence
                            $expectedToolPlan = New-AutoUpgradePostcheckPlanSeed -TxnId $recordTxnId -Profile $recordProfile `
                                -Scene $Scene -Suite $suiteId -HostExecutable $hostExecutable -HostVersion $hostVersion `
                                -HostSource $hostSource -HostPackageRoot $hostPackageRoot -LiveOwnership $attestedOwnership -ToolPlan $toolPlan
                            $expectedToolHash = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $expectedToolPlan) -Length 64
                            if ($planHash -cne $expectedToolHash) {
                                $problems.Add('postcheck tool-ab-v1 planHash does not match the raw tool matrix')
                            }
                        } catch {
                            $problems.Add("postcheck tool-ab-v1 raw evidence is invalid: $($_.Exception.Message)")
                        }
                    }
                    if ([string](Get-EvidenceField -Value $result -Name 'toolProbeStatus') -cne 'passed') {
                        $problems.Add('postcheck tool-ab-v1 result.toolProbeStatus is not passed')
                    }
                }
                $rawHost = Get-EvidenceField -Value $raw -Name 'hostDescriptor'
                foreach ($field in @('executable', 'version', 'source', 'packageJson', 'packageRoot', 'nodeModulesRoot', 'node', 'pnpm')) {
                    $rawValue = [string](Get-EvidenceField -Value $rawHost -Name $field)
                    $mainValue = [string](Get-EvidenceField -Value $attestedHostDescriptor -Name $field)
                    if ($rawValue -cne $mainValue) {
                        $problems.Add("postcheck raw evidence hostDescriptor.$field does not match the attestation")
                    }
                }
                $rawGateExecutable = [string](Get-EvidenceField -Value $rawGate -Name 'hostExecutable')
                if (-not (Test-EvidenceExecutableEquals -Left $rawGateExecutable -Right $hostExecutable)) {
                    $problems.Add("postcheck raw evidence gate.hostExecutable '$rawGateExecutable' does not match the attested executable '$hostExecutable'")
                }
            } catch {
                $problems.Add("postcheck raw evidence is unreadable or invalid: $($_.Exception.Message)")
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($attestedLivePath)) {
        $problems.Add('postcheck attestation artifactIdentity.livePath is missing')
    } else {
        try {
            $attestedFull = [System.IO.Path]::GetFullPath($attestedLivePath).TrimEnd('\', '/')
            $recordFull = [System.IO.Path]::GetFullPath($recordLivePath).TrimEnd('\', '/')
            $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
            if (-not [string]::Equals($attestedFull, $recordFull, $comparison)) {
                $problems.Add("postcheck attestation livePath '$attestedFull' does not match transaction live path '$recordFull'")
            }
        } catch {
            $problems.Add("postcheck attestation livePath is invalid: $($_.Exception.Message)")
        }
    }

    if (-not (Test-Path -LiteralPath $recordLivePath -PathType Container)) {
        $problems.Add('current live profile is missing')
    } else {
        $currentOwnership = if ((Get-AutoUpgradeRecordTargetKind -Record $Record) -eq 'core') {
            (Get-AutoUpgradeArtifactIdentitySnapshot -Path $recordLivePath -TargetKind 'core').ownership
        } else {
            Get-ProfileOwnershipFingerprint -ProfilePath $recordLivePath
        }
        if ([string]::IsNullOrWhiteSpace($attestedOwnership) -or $currentOwnership -cne $attestedOwnership) {
            $problems.Add('current live ownership no longer matches the postcheck attestation')
        }
    }
    if ([string]::IsNullOrWhiteSpace($hostExecutable) -or [string]::IsNullOrWhiteSpace($hostVersion)) {
        $problems.Add('postcheck attestation lacks the host executable/version')
    }
    return [pscustomobject]@{
        ok        = ($problems.Count -eq 0)
        problems  = $problems.ToArray()
        reference = $reference
        document  = $document
    }
}

function Write-AutoUpgradeLiveActivationAttestation {
    <#
    .SYNOPSIS  Persist the final live-activation receipt after a core rollout.
    .DESCRIPTION  The caller must have already observed the promoted host. This writer only
                  freezes that observation: it does not probe, activate or mutate the profile.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$HostDescriptor,
        [Parameter(Mandatory = $true)]$Activation,
        [string]$AttemptId,
        [string]$Now
    )
    if ([string]::IsNullOrWhiteSpace($Now)) { $Now = (Get-Date).ToString('o') }
    if ([string]::IsNullOrWhiteSpace($AttemptId)) { $AttemptId = "$($Record.txnId)-live-final" }
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
    if ($targetKind -ne 'core') { throw 'live activation evidence is only defined for a core transaction' }
    $identity = Get-AutoUpgradeArtifactIdentitySnapshot -Path ([string]$Record.livePath) -TargetKind 'core'
    $artifactIdentity = [ordered]@{
        liveManifest  = $identity.manifest
        liveOwnership = $identity.ownership
        livePath      = [string]$Record.livePath
    }
    $hostDocument = [ordered]@{
        executable      = [string]$HostDescriptor.executable
        version         = [string]$HostDescriptor.version
        source          = [string]$HostDescriptor.source
        packageJson     = [string]$HostDescriptor.packageJson
        packageRoot     = [string]$HostDescriptor.packageRoot
        nodeModulesRoot = [string]$HostDescriptor.nodeModulesRoot
        node            = [string]$HostDescriptor.node
        pnpm            = [string]$HostDescriptor.pnpm
    }
    $finalHost = Get-EvidenceField -Value $Activation -Name 'finalHost'
    $liveRpc = Get-EvidenceField -Value $Activation -Name 'liveRpc'
    $pidValue = Get-EvidenceField -Value $finalHost -Name 'pid'
    if ($null -eq $pidValue -or [int64]$pidValue -le 0) { throw 'live activation requires a positive final host pid' }
    $rpcOk = Get-EvidenceField -Value $liveRpc -Name 'ok'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $rpcOk)) { throw 'live activation liveRpc.ok must be a JSON boolean' }
    if (-not [bool]$rpcOk) {
        # A failed RPC probe means the promoted host never answered. Freezing that as a
        # "passed" live-activation receipt would let a dead host look like a clean rollout.
        throw "live activation liveRpc.ok is false (status '$([string](Get-EvidenceField -Value $liveRpc -Name 'status'))'); activation evidence is not written"
    }
    $activationDocument = [ordered]@{
        enabledBundles = @(Get-EvidenceField -Value $Activation -Name 'enabledBundles' | ForEach-Object { [string]$_ })
        failedBundles  = @(Get-EvidenceField -Value $Activation -Name 'failedBundles' | ForEach-Object { [string]$_ })
        finalHost      = [ordered]@{            pid                  = [int]$pidValue
            startedAt            = [string](Get-EvidenceField -Value $finalHost -Name 'startedAt')
            executable           = [string](Get-EvidenceField -Value $finalHost -Name 'executable')
            hostIdentityDigest   = [string](Get-EvidenceField -Value $finalHost -Name 'hostIdentityDigest')
        }
        liveRpc        = [ordered]@{
            ok      = [bool]$rpcOk
            status  = [string](Get-EvidenceField -Value $liveRpc -Name 'status')
            entries = @(Get-EvidenceField -Value $liveRpc -Name 'entries' | ForEach-Object {
                    [ordered]@{
                        entryId    = [string](Get-EvidenceField -Value $_ -Name 'entryId')
                        moduleName = [string](Get-EvidenceField -Value $_ -Name 'moduleName')
                        enabled    = [bool](Get-EvidenceField -Value $_ -Name 'enabled')
                        fiberPhase = [string](Get-EvidenceField -Value $_ -Name 'fiberPhase')
                    }
                })
        }
    }
    $activationFailed = @($activationDocument.failedBundles)
    $terminal = if ($activationFailed.Count -gt 0) { 'committed-degraded' } else { 'committed' }
    $root = Get-AutoUpgradeAttestationRoot -DshHome $DshHome
    $txDir = Assert-AutoUpgradePathWithin -Path (Join-Path $root ([string]$Record.txnId)) -Root $root
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null
    $stamp = ([datetimeoffset]::Parse($Now)).ToString('yyyyMMdd-HHmmss-fff')
    $baseName = "$($Record.txnId)-$stamp-live-activation-$([guid]::NewGuid().ToString('n').Substring(0, 8))"
    $rawPath = Join-Path $txDir "$baseName-raw.json"
    $raw = [ordered]@{
        schemaVersion              = 1
        kind                       = 'live-activation-v1'
        txnId                      = [string]$Record.txnId
        profile                    = [string]$Record.profile
        capturedAt                 = $Now
        candidateContentFingerprint = [string]$Record.candidateContentFingerprint
        promotionHostIdentityDigest = [string]$Record.promotionHostIdentityDigest
        hostDescriptor             = $hostDocument
        artifactIdentity           = $artifactIdentity
        activation                 = $activationDocument
    }
    Write-TextAtomic -Path $rawPath -Text ((ConvertTo-CanonicalJson -Value $raw) + "`n")
    $rawHash = Get-FileHashHex -Path $rawPath
    $parentReference = @($Record.attestations | Where-Object { [string]$_.type -eq 'postcheck' })
    $parent = if ($parentReference.Count -gt 0) { $parentReference[-1] } else { $null }
    if ($null -eq $parent) { throw 'live activation evidence requires a parent postcheck attestation' }
    $attestationId = $baseName
    $main = [ordered]@{
        schemaVersion              = 1
        type                       = 'live-activation'
        kind                       = 'live-activation-v1'
        attestationId              = $attestationId
        txnId                      = [string]$Record.txnId
        profile                    = [string]$Record.profile
        createdAt                  = $Now
        candidateContentFingerprint = [string]$Record.candidateContentFingerprint
        promotionHostIdentityDigest = [string]$Record.promotionHostIdentityDigest
        hostDescriptor             = $hostDocument
        artifactIdentity           = $artifactIdentity
        activation                 = $activationDocument
        result                     = [ordered]@{ status = 'passed'; terminal = $terminal }
        rawEvidencePath            = $rawPath
        rawEvidenceHash            = $rawHash
        parentAttestations         = @([ordered]@{ path = [string]$parent.path; sha256 = [string]$parent.sha256 })
    }
    $mainPath = Join-Path $txDir "$baseName.json"
    Write-TextAtomic -Path $mainPath -Text ((ConvertTo-CanonicalJson -Value $main) + "`n")
    return [ordered]@{
        type      = 'live-activation'
        kind      = 'live-activation-v1'
        path      = $mainPath
        sha256    = Get-FileHashHex -Path $mainPath
        status    = 'passed'
        terminal  = $terminal
        attemptId = $AttemptId
        createdAt = $Now
    }
}

function Test-AutoUpgradeLiveActivationEvidence {
    <#
    .SYNOPSIS  Validate the final live-activation-v1 evidence for a core Commit.
    .DESCRIPTION  Postcheck proves the candidate was observed before Commit. This final receipt
                  proves what the promoted host actually loaded, under which host identity and
                  enabled set. It is deliberately a separate suite: a tool/postcheck report can
                  never be relabelled as final activation evidence.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()]$HostDescriptor
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    if ((Get-AutoUpgradeRecordTargetKind -Record $Record) -ne 'core') {
        return [pscustomobject]@{ ok = $true; problems = @(); reference = $null; document = $null }
    }
    $refs = @($Record.attestations | Where-Object {
            [string](Get-EvidenceField -Value $_ -Name 'type') -eq 'live-activation' -and
            [string](Get-EvidenceField -Value $_ -Name 'kind') -eq 'live-activation-v1'
        })
    if ($refs.Count -eq 0) {
        $problems.Add('core commit requires final live activation evidence (live-activation-v1)')
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $null; document = $null }
    }
    $reference = $refs[$refs.Count - 1]
    if ([string](Get-EvidenceField -Value $reference -Name 'status') -cne 'passed' -or
        [string](Get-EvidenceField -Value $reference -Name 'terminal') -notin @('committed', 'committed-degraded')) {
        $problems.Add('live activation reference is not a passed committed or committed-degraded receipt')
    }
    $root = Get-AutoUpgradeAttestationRoot -DshHome (Split-Path -Parent (Get-AutoUpgradeRecordDataRoot -Record $Record))
    $path = $null
    try {
        $path = Assert-AutoUpgradePathWithin -Path ([string]$reference.path) -Root $root
    } catch {
        $problems.Add("live activation attestation path is outside this home: $($_.Exception.Message)")
    }
    if ($null -eq $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $problems.Add('live activation attestation file is missing')
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    if ((Get-FileHashHex -Path $path) -cne [string]$reference.sha256) {
        $problems.Add('live activation attestation hash does not match the transaction reference')
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    $document = $null
    try { $document = Get-JsonFile -Path $path } catch {
        $problems.Add("live activation attestation is unreadable: $($_.Exception.Message)")
        return [pscustomobject]@{ ok = $false; problems = $problems.ToArray(); reference = $reference; document = $null }
    }
    if ([int](Get-EvidenceField -Value $document -Name 'schemaVersion') -ne 1 -or
        [string](Get-EvidenceField -Value $document -Name 'type') -cne 'live-activation' -or
        [string](Get-EvidenceField -Value $document -Name 'kind') -cne 'live-activation-v1') {
        $problems.Add('live activation attestation schema/type/kind is not live-activation-v1')
    }
    foreach ($field in @('txnId', 'profile', 'candidateContentFingerprint', 'promotionHostIdentityDigest')) {
        $documentValue = [string](Get-EvidenceField -Value $document -Name $field)
        $recordValue = [string](Get-EvidenceField -Value $Record -Name $field)
        if ([string]::IsNullOrWhiteSpace($documentValue) -or $documentValue -cne $recordValue) {
            $problems.Add("live activation $field does not match the transaction")
        }
    }
    $evidenceHost = Get-EvidenceField -Value $document -Name 'hostDescriptor'
    if ($null -eq $HostDescriptor) {
        $problems.Add('live activation validation requires the current host descriptor')
    } else {
        foreach ($field in @('executable', 'version', 'source', 'packageJson', 'packageRoot', 'nodeModulesRoot')) {
            $evidenceValue = [string](Get-EvidenceField -Value $evidenceHost -Name $field)
            $currentValue = [string](Get-EvidenceField -Value $HostDescriptor -Name $field)
            if ($evidenceValue -cne $currentValue) {
                $problems.Add("live activation hostDescriptor.$field does not match the current host")
            }
        }
        foreach ($field in @('node', 'pnpm')) {
            $currentValue = [string](Get-EvidenceField -Value $HostDescriptor -Name $field)
            if (-not [string]::IsNullOrWhiteSpace($currentValue) -and
                [string](Get-EvidenceField -Value $evidenceHost -Name $field) -cne $currentValue) {
                $problems.Add("live activation hostDescriptor.$field does not match the current host")
            }
        }
    }
    $evidenceDigest = $null
    try {
        if ($null -ne $HostDescriptor) {
            $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $Record
            $safe = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $evidenceHost) -DshHome (Split-Path -Parent $dataRoot)
            $evidenceDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safe
        }
    } catch {
        $problems.Add("live activation host identity could not be evaluated: $($_.Exception.Message)")
    }
    if ([string]::IsNullOrWhiteSpace($evidenceDigest) -or
        $evidenceDigest -cne [string]$Record.promotionHostIdentityDigest) {
        $problems.Add('live activation host identity digest does not match the promotion host')
    }

    $artifactIdentity = Get-EvidenceField -Value $document -Name 'artifactIdentity'
    $artifactLivePath = [string](Get-EvidenceField -Value $artifactIdentity -Name 'livePath')
    if (-not (Test-EvidencePathEquals -Left $artifactLivePath -Right ([string]$Record.livePath))) {
        $problems.Add('live activation artifactIdentity.livePath does not match the promoted live path')
    }
    $attestedOwnership = [string](Get-EvidenceField -Value $artifactIdentity -Name 'liveOwnership')
    if ([string]::IsNullOrWhiteSpace($attestedOwnership) -or
        $attestedOwnership -cne [string]$Record.candidateOwnershipFingerprint) {
        $problems.Add('live activation artifactIdentity.liveOwnership does not match the promoted candidate')
    }

    $activation = Get-EvidenceField -Value $document -Name 'activation'
    $finalHost = Get-EvidenceField -Value $activation -Name 'finalHost'
    $finalPid = Get-EvidenceField -Value $finalHost -Name 'pid'
    if ($null -eq $finalPid -or [int64]$finalPid -le 0) {
        $problems.Add('live activation finalHost.pid is missing or invalid')
    }
    if ([string](Get-EvidenceField -Value $finalHost -Name 'hostIdentityDigest') -cne [string]$Record.promotionHostIdentityDigest) {
        $problems.Add('live activation finalHost identity does not match the promotion host')
    }
    if ([string](Get-EvidenceField -Value $finalHost -Name 'executable') -cne [string](Get-EvidenceField -Value $evidenceHost -Name 'executable')) {
        $problems.Add('live activation finalHost executable does not match its host descriptor')
    }
    $liveRpc = Get-EvidenceField -Value $activation -Name 'liveRpc'
    $rpcOk = Get-EvidenceField -Value $liveRpc -Name 'ok'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $rpcOk) -or -not [bool]$rpcOk -or
        [string](Get-EvidenceField -Value $liveRpc -Name 'status') -cne 'passed') {
        $problems.Add('live activation liveRpc did not pass')
    }
    $enabled = @(Get-EvidenceField -Value $activation -Name 'enabledBundles')
    $failed = @(Get-EvidenceField -Value $activation -Name 'failedBundles')
    $documentTerminal = [string](Get-EvidenceField -Value (Get-EvidenceField -Value $document -Name 'result') -Name 'terminal')
    $referenceTerminal = [string](Get-EvidenceField -Value $reference -Name 'terminal')
    if ($documentTerminal -notin @('committed', 'committed-degraded')) {
        $problems.Add("live activation terminal '$documentTerminal' is not committed or committed-degraded")
    }
    if ($referenceTerminal -cne $documentTerminal) {
        $problems.Add('live activation reference terminal does not match the attestation result')
    }
    if ($documentTerminal -ceq 'committed' -and $failed.Count -gt 0) {
        $problems.Add('live activation terminal is committed but failedBundles is non-empty; use committed-degraded')
    }
    if ($documentTerminal -ceq 'committed-degraded' -and $failed.Count -eq 0) {
        $problems.Add('live activation terminal is committed-degraded but failedBundles is empty')
    }
    if ($enabled.Count -eq 0) { $problems.Add('live activation enabledBundles is empty') }
    $entries = @(Get-EvidenceField -Value $liveRpc -Name 'entries')
    foreach ($name in $enabled) {
        $matching = @($entries | Where-Object { [string](Get-EvidenceField -Value $_ -Name 'moduleName') -ceq [string]$name })
        if ($matching.Count -eq 0) {
            $problems.Add("live activation enabled bundle '$name' has no live RPC entry")
            continue
        }
        foreach ($entry in $matching) {
            $entryEnabled = Get-EvidenceField -Value $entry -Name 'enabled'
            if (-not (Test-AutoUpgradeJsonBoolean -Value $entryEnabled) -or -not [bool]$entryEnabled -or
                [string](Get-EvidenceField -Value $entry -Name 'fiberPhase') -cne 'active') {
                $problems.Add("live activation enabled bundle '$name' is not enabled and active")
            }
        }
    }
    foreach ($name in $failed) {
        $matching = @($entries | Where-Object {
                [string](Get-EvidenceField -Value $_ -Name 'moduleName') -ceq [string]$name
            })
        if ($matching.Count -eq 0) {
            $problems.Add("live activation failed bundle '$name' is not represented in live RPC")
            continue
        }
        foreach ($entry in $matching) {
            if ([string](Get-EvidenceField -Value $entry -Name 'fiberPhase') -ceq 'active') {
                $problems.Add("live activation failed bundle '$name' is active in live RPC")
            }
        }
    }

    $rawPathValue = [string](Get-EvidenceField -Value $document -Name 'rawEvidencePath')
    $rawPath = $null
    try { $rawPath = Assert-AutoUpgradePathWithin -Path $rawPathValue -Root $root } catch {
        $problems.Add("live activation raw evidence path is outside this home: $($_.Exception.Message)")
    }
    if ($null -ne $rawPath) {
        if (-not (Test-Path -LiteralPath $rawPath -PathType Leaf)) {
            $problems.Add('live activation raw evidence is missing')
        } elseif ((Get-FileHashHex -Path $rawPath) -cne [string](Get-EvidenceField -Value $document -Name 'rawEvidenceHash')) {
            $problems.Add('live activation raw evidence hash does not match')
        } else {
            try {
                $raw = Get-JsonFile -Path $rawPath
                if ([int](Get-EvidenceField -Value $raw -Name 'schemaVersion') -ne 1 -or
                    [string](Get-EvidenceField -Value $raw -Name 'kind') -cne 'live-activation-v1') {
                    $problems.Add('live activation raw evidence schema/kind is not live-activation-v1')
                }
                foreach ($field in @('txnId', 'profile', 'candidateContentFingerprint', 'promotionHostIdentityDigest')) {
                    if ([string](Get-EvidenceField -Value $raw -Name $field) -cne [string](Get-EvidenceField -Value $document -Name $field)) {
                        $problems.Add("live activation raw evidence $field does not match the attestation")
                    }
                }
                foreach ($section in @('hostDescriptor', 'artifactIdentity', 'activation')) {
                    $rawSection = Get-EvidenceField -Value $raw -Name $section
                    $mainSection = Get-EvidenceField -Value $document -Name $section
                    if ((ConvertTo-CanonicalJson -Value $rawSection) -cne (ConvertTo-CanonicalJson -Value $mainSection)) {
                        $problems.Add("live activation raw evidence $section does not match the attestation")
                    }
                }
            } catch {
                $problems.Add("live activation raw evidence is unreadable: $($_.Exception.Message)")
            }
        }
    }
    $parents = @(Get-EvidenceField -Value $document -Name 'parentAttestations')
    if ($parents.Count -eq 0) {
        $problems.Add('live activation evidence has no parent postcheck attestation')
    } else {
        foreach ($parent in $parents) {
            $parentPath = [string](Get-EvidenceField -Value $parent -Name 'path')
            $parentHash = [string](Get-EvidenceField -Value $parent -Name 'sha256')
            if ([string]::IsNullOrWhiteSpace($parentPath) -or -not (Test-Path -LiteralPath $parentPath -PathType Leaf) -or
                (Get-FileHashHex -Path $parentPath) -cne $parentHash) {
                $problems.Add('live activation parent postcheck attestation is missing or changed')
            }
        }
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
    'Write-AutoUpgradeLiveActivationAttestation'
    'Test-AutoUpgradePostcheckEvidence'
    'Test-AutoUpgradeLiveActivationEvidence'
    'ConvertTo-ToolProbeEvidence'
    'ConvertTo-ToolProbePlan'
)