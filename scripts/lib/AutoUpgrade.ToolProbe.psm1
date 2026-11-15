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
        $aProblem = Get-ToolOutcomeProblem -Outcome $a
        $bProblem = Get-ToolOutcomeProblem -Outcome $b
        $aTools = @(Get-ToolNameList -Value (Get-ToolOptional -Object $a -Name 'tools'))
        $bTools = @(Get-ToolNameList -Value (Get-ToolOptional -Object $b -Name 'tools'))
        $aError = [string](Get-ToolOptional -Object $a -Name 'error')
        $bError = [string](Get-ToolOptional -Object $b -Name 'error')
        $aOk = [bool](Get-ToolOptional -Object $a -Name 'ok')
        $bOk = [bool](Get-ToolOptional -Object $b -Name 'ok')
        $classification = 'pass'
        $veto = $false
        $reasons = [System.Collections.Generic.List[string]]::new()

        if (-not [string]::IsNullOrWhiteSpace($aProblem) -or -not [string]::IsNullOrWhiteSpace($bProblem)) {
            $classification = 'invalid-evidence'
            $veto = $true
            $reasons.Add('malformed-outcome')
        } elseif ((Test-ToolParseFailure -Outcome $a) -or (Test-ToolParseFailure -Outcome $b) -or $aTools.Count -eq 0 -or $bTools.Count -eq 0) {
            $classification = 'invalid-evidence'
            $veto = $true
            $reasons.Add($(if ($aTools.Count -eq 0 -or $bTools.Count -eq 0) { 'empty-tools' } else { 'parse-failure' }))
        } elseif ($aTools -contains $tool -and $bTools -notcontains $tool) {
            $absorbed = [string](Get-ToolOptional -Object $absorption -Name $tool)
            if (-not [string]::IsNullOrWhiteSpace($absorbed) -and $bTools -contains $absorbed) {
                $classification = 'official-absorption'
                $reasons.Add('official-absorption')
            } else {
                $classification = 'regression'
                $veto = $true
                $reasons.Add('tool-disappeared')
            }
        } elseif (-not $aOk -and -not $bOk) {
            if (-not [string]::IsNullOrWhiteSpace($aError) -and $aError -eq $bError) {
                $classification = 'pre-existing'
                $reasons.Add('pre-existing-failure')
            } else {
                $classification = 'invalid-evidence'
                $veto = $true
                $reasons.Add('failure-signature')
            }
        } elseif ($aOk -and -not $bOk) {
            $classification = 'regression'
            $veto = $true
            $reasons.Add($(if ($bError -match '(?i)timeout') { 'timeout' } else { 'new-error' }))
        } elseif (-not $aOk -and $bOk) {
            $classification = 'invalid-evidence'
            $veto = $true
            $reasons.Add('baseline-failure')
        } else {
            $shapeA = Get-ToolResultShape -Value (Get-ToolOptional -Object $a -Name 'result')
            $shapeB = Get-ToolResultShape -Value (Get-ToolOptional -Object $b -Name 'result')
            $durationA = [double](Get-ToolOptional -Object $a -Name 'durationMs')
            $durationB = [double](Get-ToolOptional -Object $b -Name 'durationMs')
            if ($shapeA -ne $shapeB) { $reasons.Add('schema') }
            if ($durationB -gt [double]$warningMs -and $durationB -gt ($durationA * 2)) { $reasons.Add('duration') }
            if ($reasons.Count -gt 0) { $classification = 'warning' }
        }

        $results += [pscustomobject]@{
            id             = $id
            tool           = $tool
            classification = $classification
            veto           = $veto
            warningReasons = @($reasons.ToArray())
            fixture        = [string](Get-ToolOptional -Object (Get-ToolOptional -Object $probe -Name 'request') -Name 'fixture')
            argumentsHash  = (Get-ToolArgumentsHash -Probe $probe)
            sceneA         = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneA -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneA -Name 'candidateHash') }
            sceneB         = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneB -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneB -Name 'candidateHash') }
            durationMsA    = [double](Get-ToolOptional -Object $a -Name 'durationMs')
            durationMsB    = [double](Get-ToolOptional -Object $b -Name 'durationMs')
        }
        $summary.total++
        switch ($classification) {
            'regression' { $summary.regressions++; $summary.veto = $true }
            'warning' { $summary.warnings++ }
            'pre-existing' { $summary.preExisting++ }
            'official-absorption' { $summary.officialAbsorptions++ }
            'invalid-evidence' { $summary.invalidEvidence++; $summary.veto = $true }
        }
    }
    $summary.passed = -not $summary.veto
    return [pscustomobject]@{
        schemaVersion = 1
        kind          = 'tool-ab-v1'
        sceneA        = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneA -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneA -Name 'candidateHash') }
        sceneB        = [pscustomobject]@{ hostIdentity = [string](Get-ToolOptional -Object $sceneB -Name 'hostIdentity'); candidateHash = [string](Get-ToolOptional -Object $sceneB -Name 'candidateHash') }
        summary       = [pscustomobject]$summary
        probes        = @($results)
    }
}

Export-ModuleMember -Function 'Invoke-AutoUpgradeToolAbMatrix'
