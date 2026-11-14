# M1 deterministic tool-level A/B matrix.
#
# The matrix never executes a model. It compares the same plan on the old and new
# hosts through an injected runner, and emits only reviewable evidence: tool names,
# classifications, hashes, durations, and a non-sensitive fixture label.
Set-StrictMode -Version Latest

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
        $aError = [string](Get-ToolOptional -Object $a -Name 'error')
        $bError = [string](Get-ToolOptional -Object $b -Name 'error')
        $aOk = [bool](Get-ToolOptional -Object $a -Name 'ok')
        $bOk = [bool](Get-ToolOptional -Object $b -Name 'ok')
        $classification = 'pass'
        $veto = $false
        $reasons = [System.Collections.Generic.List[string]]::new()

        if ((Test-ToolParseFailure -Outcome $a) -or (Test-ToolParseFailure -Outcome $b) -or $aTools.Count -eq 0 -or $bTools.Count -eq 0) {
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
        } elseif (-not $aOk -and -not $bOk -and $aError -eq $bError -and -not [string]::IsNullOrWhiteSpace($aError)) {
            $classification = 'pre-existing'
            $reasons.Add('pre-existing-failure')
        } elseif ($aOk -and -not $bOk) {
            $classification = 'regression'
            $veto = $true
            $reasons.Add($(if ($bError -match '(?i)timeout') { 'timeout' } else { 'new-error' }))
        } elseif ($aOk -and $bOk) {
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
