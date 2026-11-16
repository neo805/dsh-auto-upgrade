# M1 deterministic tool-level A/B matrix.
#
# The matrix never executes a model. It compares the same plan on the old and new
# hosts through an injected runner, and emits only reviewable evidence: tool names,
# classifications, a non-sensitive argument digest, durations, and a fixture label.
#
# Fail-closed rules:
#   * The plan is validated before any probe runs (ids, tools, argument objects).
#   * A runner outcome must carry a strict boolean `ok` and an `error` member.
#   * Any unknown combination is invalid evidence, never an implicit pass.
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

function Get-ToolOptional {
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

function Test-ToolMember {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) { return $Object.Contains($Name) }
    return ($null -ne $Object.PSObject.Properties[$Name])
}

function Get-ToolNameList {
    param([object]$Value)
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @($Value)) {
        if ($null -eq $item) { continue }
        $name = if ($item -is [string]) { $item } else { [string](Get-ToolOptional -Object $item -Name 'name') }
        if (-not [string]::IsNullOrWhiteSpace($name)) { $names.Add($name) }
    }
    return @($names.ToArray())
}

function Get-ToolResultShape {
    param([object]$Value, [int]$Depth = 0)
    if ($null -eq $Value -or $Depth -gt 8) { return '<null>' }
    if ($Value -is [System.Collections.IDictionary]) {
        $keys = @($Value.Keys | ForEach-Object { [string]$_ } | Sort-Object)
        return '{' + (($keys | ForEach-Object { "$_=" + (Get-ToolResultShape -Value $Value[$_] -Depth ($Depth + 1)) }) -join ';') + '}'
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $keys = @($Value.PSObject.Properties.Name | Sort-Object)
        return '{' + (($keys | ForEach-Object { "$_=" + (Get-ToolResultShape -Value $Value.$_ -Depth ($Depth + 1)) }) -join ';') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        return '[' + (($Value | ForEach-Object { Get-ToolResultShape -Value $_ -Depth ($Depth + 1) }) -join ',') + ']'
    }
    return $Value.GetType().Name
}

function Test-ToolParseFailure {
    param([object]$Outcome)
    $error = [string](Get-ToolOptional -Object $Outcome -Name 'error')
    return ($error -match '(?i)tools/list.*parse|parse.*tools/list')
}

function Get-ToolOutcomeProblem {
    <#
    .SYNOPSIS  Returns a machine-readable reason when the runner outcome is unusable.
    #>
    param([object]$Outcome)
    if ($null -eq $Outcome) { return 'missing-outcome' }
    if ($Outcome -isnot [System.Collections.IDictionary] -and $Outcome -isnot [System.Management.Automation.PSCustomObject]) {
        return 'malformed-outcome'
    }
    if (-not (Test-ToolMember -Object $Outcome -Name 'ok')) { return 'missing-ok' }
    if ((Get-ToolOptional -Object $Outcome -Name 'ok') -isnot [bool]) { return 'non-boolean-ok' }
    if (-not (Test-ToolMember -Object $Outcome -Name 'error')) { return 'missing-error' }
    $error = Get-ToolOptional -Object $Outcome -Name 'error'
    if ($null -ne $error -and $error -isnot [string]) { return 'non-string-error' }
    return $null
}

function Get-ToolStructuredError {
    param([object]$Outcome)
    $error = Get-ToolOptional -Object $Outcome -Name 'error'
    if ($null -eq $error) { return $null }
    if ($error -is [string]) {
        return [ordered]@{ kind = 'exception'; signature = $error }
    }
    $kind = [string](Get-ToolOptional -Object $error -Name 'kind')
    $signature = [string](Get-ToolOptional -Object $error -Name 'signature')
    if ([string]::IsNullOrWhiteSpace($kind)) { return $null }
    return [ordered]@{ kind = $kind; signature = $signature }
}

function Get-ToolOutcomeSnapshot {
    <#
    .SYNOPSIS  Freeze the minimum recomputable A/B outcome and reject malformed measurements.
    #>
    param([object]$Outcome)
    if ($null -eq $Outcome) { throw 'tool A/B outcome is missing' }
    $okValue = Get-ToolOptional -Object $Outcome -Name 'ok'
    if ($okValue -isnot [bool]) { throw 'tool A/B outcome ok is not a boolean' }
    $ok = [bool]$okValue
    $errorValue = Get-ToolStructuredError -Outcome $Outcome
    if (-not $ok -and $null -eq $errorValue) { throw 'failed tool A/B outcome is missing a structured error' }
    $duration = Get-ToolOptional -Object $Outcome -Name 'durationMs'
    if ($null -eq $duration) { $duration = 0 }
    $durationNumber = 0.0
    if (-not [double]::TryParse([string]$duration, [System.Globalization.NumberStyles]::Float,
            [System.Globalization.CultureInfo]::InvariantCulture, [ref]$durationNumber) -or
        [double]::IsNaN($durationNumber) -or [double]::IsInfinity($durationNumber) -or $durationNumber -lt 0) {
        throw 'tool A/B outcome durationMs is invalid'
    }
    $shape = [string](Get-ToolOptional -Object $Outcome -Name 'resultShape')
    if ([string]::IsNullOrWhiteSpace($shape)) {
        $shape = Get-ToolResultShape -Value (Get-ToolOptional -Object $Outcome -Name 'result')
    }
    return [ordered]@{
        ok          = $ok
        error       = $errorValue
        resultShape = $shape
        durationMs  = $durationNumber
    }
}

function Get-ToolDecision {
    <#
    .SYNOPSIS  Derive the only classification supported by two frozen outcomes.
    #>
    param(
        [Parameter(Mandatory = $true)]$OutcomeA,
        [Parameter(Mandatory = $true)]$OutcomeB,
        [string]$Tool,
        [AllowNull()][object[]]$ToolsA,
        [AllowNull()][object[]]$ToolsB,
        [AllowNull()]$Absorption,
        [double]$WarningMs = 1000
    )
    $classification = 'pass'
    $veto = $false
    $reasons = [System.Collections.Generic.List[string]]::new()
    $aError = $OutcomeA.error
    $bError = $OutcomeB.error

    if ($null -ne $ToolsA -and $null -ne $ToolsB) {
        if ($ToolsA.Count -eq 0 -or $ToolsB.Count -eq 0) {
            return [ordered]@{ classification = 'invalid-evidence'; veto = $true; reasons = @('empty-tools') }
        }
        if ($ToolsA -contains $Tool -and $ToolsB -notcontains $Tool) {
            $absorbed = if ($null -eq $Absorption) { $null } else { [string](Get-ToolOptional -Object $Absorption -Name $Tool) }
            if (-not [string]::IsNullOrWhiteSpace($absorbed) -and $ToolsB -contains $absorbed) {
                return [ordered]@{ classification = 'official-absorption'; veto = $false; reasons = @('official-absorption') }
            }
            return [ordered]@{ classification = 'regression'; veto = $true; reasons = @('tool-disappeared') }
        }
    }

    if (-not $OutcomeA.ok -and -not $OutcomeB.ok) {
        if ($null -ne $aError -and $null -ne $bError -and
            [string]$aError.kind -ceq [string]$bError.kind -and
            [string]$aError.signature -ceq [string]$bError.signature -and
            [string]$aError.kind -ceq 'business') {
            $classification = 'pre-existing'
            $reasons.Add('pre-existing-failure')
        } else {
            $classification = 'invalid-evidence'
            $veto = $true
            $reasons.Add('failure-signature')
        }
    } elseif ($OutcomeA.ok -and -not $OutcomeB.ok) {
        $classification = 'regression'
        $veto = $true
        $signature = if ($null -eq $bError) { '' } else { [string]$bError.signature }
        $reasons.Add($(if ($signature -match '(?i)timeout') { 'timeout' } else { 'new-error' }))
    } elseif (-not $OutcomeA.ok -and $OutcomeB.ok) {
        $classification = 'invalid-evidence'
        $veto = $true
        $reasons.Add('baseline-failure')
    } else {
        if ([string]$OutcomeA.resultShape -cne [string]$OutcomeB.resultShape) { $reasons.Add('schema') }
        if ([double]$OutcomeB.durationMs -gt $WarningMs -and [double]$OutcomeB.durationMs -gt ([double]$OutcomeA.durationMs * 2)) {
            $reasons.Add('duration')
        }
        if ($reasons.Count -gt 0) { $classification = 'warning' }
    }
    return [ordered]@{ classification = $classification; veto = $veto; reasons = @($reasons.ToArray()) }
}

function Get-ToolArgumentsHash {
    param([object]$Probe)
    $arguments = Get-ToolOptional -Object $Probe -Name 'request'
    if ($null -eq $arguments) { $arguments = Get-ToolOptional -Object $Probe -Name 'arguments' }
    return (Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $arguments) -Length 64)
}

function Test-ToolProbePlan {
    <#
    .SYNOPSIS  Validates the immutable probe plan before any host is contacted.
    #>
    param([object[]]$Probes)
    if ($Probes.Count -eq 0) { throw 'tool A/B matrix requires at least one probe' }
    $seen = @{}
    foreach ($probe in $Probes) {
        $id = [string](Get-ToolOptional -Object $probe -Name 'id')
        if ([string]::IsNullOrWhiteSpace($id)) { throw 'tool A/B matrix requires a non-empty probe id' }
        if ($seen.ContainsKey($id)) { throw "tool A/B matrix rejects duplicate probe id '$id'" }
        $seen[$id] = $true
        $tool = [string](Get-ToolOptional -Object $probe -Name 'tool')
        if ([string]::IsNullOrWhiteSpace($tool)) { throw "tool A/B matrix probe '$id' requires a non-empty tool name" }
        $arguments = Get-ToolOptional -Object $probe -Name 'request'
        if ($null -eq $arguments) { $arguments = Get-ToolOptional -Object $probe -Name 'arguments' }
        if ($null -eq $arguments -or $arguments -is [string] -or
            ($arguments -isnot [System.Collections.IDictionary] -and $arguments -isnot [System.Management.Automation.PSCustomObject])) {
            throw "tool A/B matrix probe '$id' requires an object argument payload"
        }
    }
}

function Invoke-AutoUpgradeToolAbMatrix {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Plan,
        [Parameter(Mandatory = $true)][scriptblock]$ProbeRunner
    )

    $sceneA = Get-ToolOptional -Object $Plan -Name 'sceneA'
    $sceneB = Get-ToolOptional -Object $Plan -Name 'sceneB'
    $probes = @(Get-ToolOptional -Object $Plan -Name 'probes')
    $warningMs = Get-ToolOptional -Object $Plan -Name 'durationWarningMs'
    if ($null -eq $warningMs) { $warningMs = 1000 }
    $absorption = Get-ToolOptional -Object $Plan -Name 'officialAbsorptionMap'
    if ($null -eq $absorption) { $absorption = @{} }

    if ($null -eq $sceneA -or $null -eq $sceneB -or
        [string]::IsNullOrWhiteSpace([string](Get-ToolOptional -Object $sceneA -Name 'hostIdentity')) -or
        [string]::IsNullOrWhiteSpace([string](Get-ToolOptional -Object $sceneA -Name 'candidateHash')) -or
        [string]::IsNullOrWhiteSpace([string](Get-ToolOptional -Object $sceneB -Name 'hostIdentity')) -or
        [string]::IsNullOrWhiteSpace([string](Get-ToolOptional -Object $sceneB -Name 'candidateHash'))) {
        throw 'tool A/B matrix requires sceneA/sceneB hostIdentity and candidateHash'
    }
    Test-ToolProbePlan -Probes $probes

    $results = @()
    $outcomesA = @{}
    $outcomesB = @{}
    foreach ($probe in $probes) {
        $id = [string](Get-ToolOptional -Object $probe -Name 'id')
        try { $outcomesA[$id] = & $ProbeRunner $sceneA $probe } catch { $outcomesA[$id] = @{ ok = $false; error = $_.Exception.Message; tools = @(); result = $null; durationMs = 0 } }
    }
    foreach ($probe in $probes) {
        $id = [string](Get-ToolOptional -Object $probe -Name 'id')
        try { $outcomesB[$id] = & $ProbeRunner $sceneB $probe } catch { $outcomesB[$id] = @{ ok = $false; error = $_.Exception.Message; tools = @(); result = $null; durationMs = 0 } }
    }

    $summary = [ordered]@{ total = 0; passed = $false; veto = $false; regressions = 0; warnings = 0; preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0 }
    foreach ($probe in $probes) {
        $id = [string](Get-ToolOptional -Object $probe -Name 'id')
        $tool = [string](Get-ToolOptional -Object $probe -Name 'tool')
        $a = $outcomesA[$id]
        $b = $outcomesB[$id]
        $aTools = @(Get-ToolNameList -Value (Get-ToolOptional -Object $a -Name 'tools'))
        $bTools = @(Get-ToolNameList -Value (Get-ToolOptional -Object $b -Name 'tools'))
        $snapshotA = $null
        $snapshotB = $null
        $decision = $null
        try {
            $snapshotA = Get-ToolOutcomeSnapshot -Outcome $a
            $snapshotB = Get-ToolOutcomeSnapshot -Outcome $b
            $decision = Get-ToolDecision -OutcomeA $snapshotA -OutcomeB $snapshotB -Tool $tool `
                -ToolsA $aTools -ToolsB $bTools -Absorption $absorption -WarningMs ([double]$warningMs)
        } catch {
            $decision = [ordered]@{ classification = 'invalid-evidence'; veto = $true; reasons = @('malformed-outcome') }
        }

        $results += [pscustomobject]@{
            id             = $id
            tool           = $tool
            classification = [string]$decision.classification
            veto           = [bool]$decision.veto
            warningReasons = @($decision.reasons)
            fixture        = [string](Get-ToolOptional -Object (Get-ToolOptional -Object $probe -Name 'request') -Name 'fixture')
            argumentsHash  = (Get-ToolArgumentsHash -Probe $probe)
            sceneA         = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneA -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneA -Name 'candidateHash') }
            sceneB         = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneB -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneB -Name 'candidateHash') }
            durationMsA    = if ($null -eq $snapshotA) { 0 } else { [double]$snapshotA.durationMs }
            durationMsB    = if ($null -eq $snapshotB) { 0 } else { [double]$snapshotB.durationMs }
            outcomes       = [ordered]@{ A = $snapshotA; B = $snapshotB }
        }
        $summary.total++
        switch ([string]$decision.classification) {
            'regression' { $summary.regressions++; $summary.veto = $true }
            'warning' { $summary.warnings++ }
            'pre-existing' { $summary.preExisting++ }
            'official-absorption' { $summary.officialAbsorptions++ }
            'invalid-evidence' { $summary.invalidEvidence++; $summary.veto = $true }
        }
    }
    $summary.passed = -not $summary.veto
    return [pscustomobject]@{
        schemaVersion = 2
        kind          = 'tool-ab-v2'
        sceneA        = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneA -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneA -Name 'candidateHash') }
        sceneB        = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneB -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneB -Name 'candidateHash') }
        summary       = [pscustomobject]$summary
        probes        = @($results)
    }
}

Export-ModuleMember -Function @('Invoke-AutoUpgradeToolAbMatrix', 'Get-ToolOutcomeSnapshot', 'Get-ToolDecision')
