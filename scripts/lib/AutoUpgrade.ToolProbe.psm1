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

function Get-ToolPlanFingerprint {
    param([string]$ProfilePath)
    $resolved = [System.IO.Path]::GetFullPath($ProfilePath)
    if (-not (Test-Path -LiteralPath $resolved -PathType Container)) {
        throw "tool A/B plan requires an existing profile directory: $resolved"
    }
    return [string](Get-ProfileContentFingerprint -ProfilePath $resolved).hash
}

function Resolve-ToolProbeCommand {
    <#
    .SYNOPSIS  Resolve a launchable dsh executable for a tool A/B plan.
    .DESCRIPTION  Start-Process cannot launch a .ps1 shim, and npm exposes dsh as dsh.ps1 plus
                  a dsh.cmd / dsh.exe sibling. Recording the bare name makes every probe fail
                  with "%1 is not a valid Win32 application"; the plan must carry the shim.
    #>
    param([AllowEmptyString()][string]$DshCommand)
    $candidate = ([string]$DshCommand).Trim()
    if ([string]::IsNullOrWhiteSpace($candidate)) { $candidate = 'dsh' }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Resolve-AutoUpgradeExecutableShim -Path (Resolve-Path -LiteralPath $candidate).Path)
    }
    $cmd = Get-Command $candidate -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd -or [string]::IsNullOrWhiteSpace([string]$cmd.Source)) {
        throw "dsh command not found: $DshCommand; pass the .cmd/.exe shim explicitly"
    }
    return (Resolve-AutoUpgradeExecutableShim -Path ([string]$cmd.Source))
}

function New-AutoUpgradeToolProbePlan {
    <#
    .SYNOPSIS  Build the host A/B plan for one transaction.
    .DESCRIPTION  The matrix is a hard gate, so the plan must be derived from the
                  transaction record instead of typed by hand: scene A is the live profile,
                  scene B is the frozen shadow candidate. Hashes are computed here, and a
                  candidate whose bytes moved since verification is refused rather than
                  bound to stale evidence.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Record,
        [string]$DshCommand = 'dsh',
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Probes,
        [ValidateRange(0, 600000)][int]$DurationWarningMs = 1000
    )

    # A core target is judged by the real boot gate (dump + boot, plus the isolation overlay when a
    # bundle refuses the new core), never by a host tool matrix. Its livePath/candidatePath are
    # package roots, so a profile-shaped scene would boot `--profile packageRoot` and fail silently.
    $targetKind = [string](Get-ToolOptional -Object (Get-ToolOptional -Object $Record -Name 'target') -Name 'kind')
    if ($targetKind -ceq 'core') {
        throw 'a core transaction has no tool A/B matrix: core evidence is the real boot gate (dump + boot, with the isolation overlay when a bundle refuses the new core); re-run Invoke-AutoUpgradeVerify.ps1 -TargetType Core without -ToolProbePath'
    }
    $txnId = [string](Get-ToolOptional -Object $Record -Name 'txnId')
    $profile = [string](Get-ToolOptional -Object $Record -Name 'profile')
    $livePath = [string](Get-ToolOptional -Object $Record -Name 'livePath')
    $candidatePath = [string](Get-ToolOptional -Object $Record -Name 'candidatePath')
    $candidateHash = [string](Get-ToolOptional -Object $Record -Name 'candidateContentFingerprint')
    foreach ($pair in @(
            @('transaction id', $txnId),
            @('profile', $profile),
            @('live profile path', $livePath),
            @('candidate profile path', $candidatePath),
            @('frozen candidate fingerprint', $candidateHash),
            @('DSH command', $DshCommand)
        )) {
        if ([string]::IsNullOrWhiteSpace([string]$pair[1])) {
            throw "tool A/B plan requires the transaction $($pair[0])"
        }
    }
    $DshCommand = Resolve-ToolProbeCommand -DshCommand $DshCommand

    $live = [System.IO.Path]::GetFullPath($livePath)
    $candidate = [System.IO.Path]::GetFullPath($candidatePath)
    if (-not (Test-Path -LiteralPath $live -PathType Container)) { throw "live profile does not exist: $live" }
    if (-not (Test-Path -LiteralPath $candidate -PathType Container)) { throw "candidate profile does not exist: $candidate" }
    $actualCandidate = Get-ToolPlanFingerprint -ProfilePath $candidate
    if ($actualCandidate -cne $candidateHash) {
        throw "candidate bytes changed since verification (recorded $candidateHash, now $actualCandidate); re-verify before building a tool A/B plan"
    }
    $liveHash = [string](Get-ProfileInstallGraphFingerprint -ProfilePath $live).hash
    $liveHome = Split-Path -Parent (Split-Path -Parent $live)
    $candidateHome = Split-Path -Parent (Split-Path -Parent $candidate)

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $cleanProbes = [System.Collections.Generic.List[object]]::new()
    foreach ($probe in @($Probes)) {
        $id = [string](Get-ToolOptional -Object $probe -Name 'id')
        $tool = [string](Get-ToolOptional -Object $probe -Name 'tool')
        $request = Get-ToolOptional -Object $probe -Name 'request'
        if ([string]::IsNullOrWhiteSpace($id)) { throw 'tool A/B plan requires every probe to carry an id' }
        if (-not $seen.Add($id)) { throw "tool A/B plan has a duplicate probe id '$id'" }
        if ([string]::IsNullOrWhiteSpace($tool)) { throw "tool A/B plan probe '$id' requires a tool" }
        if ($null -eq $request) { throw "tool A/B plan probe '$id' requires a request object" }
        $cleanProbes.Add([ordered]@{ id = $id; tool = $tool; request = $request })
    }
    if ($cleanProbes.Count -eq 0) { throw 'tool A/B plan requires at least one probe' }

    return [ordered]@{
        schemaVersion     = 1
        txnId             = $txnId
        profile           = $profile
        durationWarningMs = $DurationWarningMs
        sceneA            = [ordered]@{
            scene         = 'A'
            profile       = $profile
            dshCommand    = $DshCommand
            dshHome       = $liveHome
            profilePath   = $live
            hostIdentity  = "live:$profile"
            candidateHash = $liveHash
        }
        sceneB            = [ordered]@{
            scene         = 'B'
            profile       = $profile
            dshCommand    = $DshCommand
            dshHome       = $candidateHome
            profilePath   = $candidate
            hostIdentity  = "candidate:$txnId"
            candidateHash = $candidateHash
        }
        probes            = @($cleanProbes)
    }
}

function Test-AutoUpgradeToolProbePlan {
    <#
    .SYNOPSIS  Report why a plan cannot be used as evidence for this transaction.
    .DESCRIPTION  Returns an empty array when the plan still describes the record's live
                  profile and frozen candidate. Anything else is a problem string: a plan
                  that points at another profile would bind evidence to the wrong bytes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Plan,
        [Parameter(Mandatory = $true)][object]$Record
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    if ([int](Get-ToolOptional -Object $Plan -Name 'schemaVersion') -ne 1) { return @('plan has an unsupported schemaVersion') }
    # A plan can only ever evidence a plugin change; core is judged by the boot gate.
    $recordTargetKind = [string](Get-ToolOptional -Object (Get-ToolOptional -Object $Record -Name 'target') -Name 'kind')
    if ($recordTargetKind -ceq 'core') {
        return @('a core transaction has no tool A/B matrix: core evidence is the real boot gate, so this plan cannot evidence it')
    }
    $txnId = [string](Get-ToolOptional -Object $Record -Name 'txnId')
    if ([string](Get-ToolOptional -Object $Plan -Name 'txnId') -cne $txnId) {
        $problems.Add("plan belongs to transaction '$([string](Get-ToolOptional -Object $Plan -Name 'txnId'))' instead of '$txnId'")
    }
    $profile = [string](Get-ToolOptional -Object $Record -Name 'profile')
    if ([string](Get-ToolOptional -Object $Plan -Name 'profile') -cne $profile) {
        $problems.Add("plan names profile '$([string](Get-ToolOptional -Object $Plan -Name 'profile'))' instead of '$profile'")
    }

    $sceneA = Get-ToolOptional -Object $Plan -Name 'sceneA'
    $sceneB = Get-ToolOptional -Object $Plan -Name 'sceneB'
    foreach ($pair in @(@('sceneA', $sceneA), @('sceneB', $sceneB))) {
        $name = [string]$pair[0]
        $scene = $pair[1]
        if ($null -eq $scene) { $problems.Add("plan has no $name"); continue }
        foreach ($field in @('dshCommand', 'dshHome', 'profilePath', 'hostIdentity', 'candidateHash')) {
            if ([string]::IsNullOrWhiteSpace([string](Get-ToolOptional -Object $scene -Name $field))) {
                $problems.Add("plan $name has no $field")
            }
        }
    }
    if ($problems.Count -gt 0) { return @($problems) }

    $livePath = [System.IO.Path]::GetFullPath([string](Get-ToolOptional -Object $Record -Name 'livePath'))
    $candidatePath = [System.IO.Path]::GetFullPath([string](Get-ToolOptional -Object $Record -Name 'candidatePath'))
    if (-not [string]::Equals([System.IO.Path]::GetFullPath([string](Get-ToolOptional -Object $sceneA -Name 'profilePath')), $livePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        $problems.Add('plan scene A is not the transaction live profile')
    }
    if (-not [string]::Equals([System.IO.Path]::GetFullPath([string](Get-ToolOptional -Object $sceneB -Name 'profilePath')), $candidatePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        $problems.Add('plan scene B is not the transaction candidate profile')
    }
    if ([string](Get-ToolOptional -Object $sceneA -Name 'hostIdentity') -ceq [string](Get-ToolOptional -Object $sceneB -Name 'hostIdentity')) {
        $problems.Add('plan scenes share one host identity')
    }
    if (Test-Path -LiteralPath $livePath -PathType Container) {
        $liveHash = [string](Get-ProfileInstallGraphFingerprint -ProfilePath $livePath).hash
        if ([string](Get-ToolOptional -Object $sceneA -Name 'candidateHash') -cne $liveHash) {
            $problems.Add('plan scene A hash does not match the live profile content')
        }
    } else {
        $problems.Add("live profile is missing: $livePath")
    }
    $frozen = [string](Get-ToolOptional -Object $Record -Name 'candidateContentFingerprint')
    if ([string](Get-ToolOptional -Object $sceneB -Name 'candidateHash') -cne $frozen) {
        $problems.Add('plan scene B hash does not match the frozen candidate fingerprint')
    }
    if (Test-Path -LiteralPath $candidatePath -PathType Container) {
        $actual = Get-ToolPlanFingerprint -ProfilePath $candidatePath
        if ($actual -cne $frozen) {
            $problems.Add("candidate bytes changed since verification (recorded $frozen, now $actual)")
        }
    } else {
        $problems.Add("candidate profile is missing: $candidatePath")
    }
    $probes = @(Get-ToolOptional -Object $Plan -Name 'probes')
    if ($probes.Count -eq 0) { $problems.Add('plan has no probes') }
    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($probe in $probes) {
        $id = [string](Get-ToolOptional -Object $probe -Name 'id')
        if ([string]::IsNullOrWhiteSpace($id)) { $problems.Add('plan has a probe without an id'); continue }
        if (-not $ids.Add($id)) { $problems.Add("plan has a duplicate probe id '$id'") }
        if ([string]::IsNullOrWhiteSpace([string](Get-ToolOptional -Object $probe -Name 'tool'))) {
            $problems.Add("plan probe '$id' has no tool")
        }
        if ($null -eq (Get-ToolOptional -Object $probe -Name 'request')) {
            $problems.Add("plan probe '$id' has no request")
        }
    }
    return @($problems)
}

Export-ModuleMember -Function @(
    'Invoke-AutoUpgradeToolAbMatrix'
    'Get-ToolOutcomeSnapshot'
    'Get-ToolDecision'
    'New-AutoUpgradeToolProbePlan'
    'Test-AutoUpgradeToolProbePlan'
)
