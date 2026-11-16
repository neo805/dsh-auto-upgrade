# NEXT: tool-ab-v2 retains minimal outcomes and derives claims from measurements.
# Run: pwsh -File test/ps/ToolOutcomeEvidence.Next.Tests.ps1
# Compatibility contract: v1 attestations remain legacy read-only evidence; new writers
# and new core Commit evidence must use schemaVersion=2 / kind=tool-ab-v2.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.ToolProbe.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-tool-outcome-next-' + [guid]::NewGuid().ToString('n'))

function New-Outcome {
    param(
        [Parameter(Mandatory = $true)][bool]$Ok,
        [AllowNull()][string]$ErrorKind,
        [AllowNull()][string]$ErrorSignature,
        [string]$ResultShape = '<null>',
        [double]$DurationMs = 25
    )
    $structuredError = if ([string]::IsNullOrWhiteSpace($ErrorKind)) { $null } else {
        [ordered]@{ kind = $ErrorKind; signature = $ErrorSignature }
    }
    return [ordered]@{
        ok = $Ok; error = $structuredError; resultShape = $ResultShape; durationMs = $DurationMs
    }
}

function New-OutcomeReport {
    param(
        [Parameter(Mandatory = $true)]$OutcomeA,
        [Parameter(Mandatory = $true)]$OutcomeB,
        [string]$Kind = 'tool-ab-v2',
        [int]$SchemaVersion = 2,
        [string]$Id = 'fixture-smoke',
        [string]$Classification = 'pass',
        [bool]$Veto = $false,
        [int]$Regressions = 0,
        [int]$Warnings = 0,
        [int]$PreExisting = 0,
        [int]$InvalidEvidence = 0
    )
    $sceneA = [ordered]@{ hostIdentity = 'host-a'; candidateHash = 'candidate-a' }
    $sceneB = [ordered]@{ hostIdentity = 'host-b'; candidateHash = 'candidate-b' }
    return [ordered]@{
        schemaVersion = $SchemaVersion; kind = $Kind; sceneA = $sceneA; sceneB = $sceneB
        summary = [ordered]@{
            total = 1; passed = (-not $Veto); veto = $Veto; regressions = $Regressions
            warnings = $Warnings; preExisting = $PreExisting; officialAbsorptions = 0
            invalidEvidence = $InvalidEvidence
        }
        probes = @([ordered]@{
            id = $Id; tool = 'alpha'; classification = $Classification; veto = $Veto
            warningReasons = @(); fixture = 'safe.txt'; arguments = [ordered]@{ fixture = 'safe.txt' }
            sceneA = $sceneA; sceneB = $sceneB
            outcomes = [ordered]@{ A = $OutcomeA; B = $OutcomeB }
        })
    }
}

function Copy-OutcomeReport {
    param([Parameter(Mandatory = $true)]$Report)
    return ($Report | ConvertTo-Json -Depth 30 -Compress | ConvertFrom-Json)
}

function Assert-OutcomeRejected {
    param([Parameter(Mandatory = $true)]$Report, [Parameter(Mandatory = $true)][string]$Name)
    $errorText = $null
    try { $null = ConvertTo-ToolProbeEvidence -Report $Report } catch { $errorText = $_.Exception.Message }
    Assert-True (-not [string]::IsNullOrWhiteSpace($errorText)) "$Name`: validator rejects claims not derived from A/B outcomes"
    return $errorText
}

function Get-OutcomeProbe {
    param($Report, [string]$Id)
    return @($Report.probes | Where-Object { [string]$_.id -eq $Id })[0]
}

try {
    $passA = New-Outcome -Ok $true -ResultShape '{value=String}' -DurationMs 10
    $passB = New-Outcome -Ok $true -ResultShape '{value=String}' -DurationMs 20
    $valid = New-OutcomeReport -OutcomeA $passA -OutcomeB $passB
    $validated = $null
    $validError = $null
    try { $validated = ConvertTo-ToolProbeEvidence -Report $valid } catch { $validError = $_.Exception.Message }
    Assert-True ($null -eq $validError) "outcome-v2/valid: minimal outcome evidence is accepted: $validError"
    if ($null -ne $validated) {
        Assert-Equal 2 ([int]$validated.schemaVersion) 'outcome-v2/valid: schemaVersion remains 2'
        Assert-Equal 'tool-ab-v2' ([string]$validated.kind) 'outcome-v2/valid: kind remains tool-ab-v2'
        Assert-Equal 'pass' ([string]$validated.probes[0].classification) 'outcome-v2/valid: classification is derived as pass'
        Assert-Equal $true ([bool]$validated.probes[0].outcomes.A.ok) 'outcome-v2/valid: side A ok is retained'
        Assert-Equal $true ([bool]$validated.probes[0].outcomes.B.ok) 'outcome-v2/valid: side B ok is retained'
        Assert-Equal '{value=String}' ([string]$validated.probes[0].outcomes.A.resultShape) 'outcome-v2/valid: result shape is retained without raw result data'
        Assert-Equal 10 ([double]$validated.probes[0].outcomes.A.durationMs) 'outcome-v2/valid: side A duration is retained'
        Assert-Equal 20 ([double]$validated.probes[0].outcomes.B.durationMs) 'outcome-v2/valid: side B duration is retained'
        Assert-Equal $true ([bool]$validated.summary.passed) 'outcome-v2/valid: summary is recomputed as passed'
        Assert-Equal $false ([bool]$validated.summary.veto) 'outcome-v2/valid: summary is recomputed without veto'
    } else {
        Assert-True $false 'outcome-v2/valid: no normalized evidence was returned'
    }

    $asPreExisting = Copy-OutcomeReport -Report $valid
    $asPreExisting.probes[0].classification = 'pre-existing'
    $asPreExisting.summary.preExisting = 1
    $preExistingError = Assert-OutcomeRejected -Report $asPreExisting -Name 'outcome-v2/tamper-pre-existing'
    Assert-Match ([string]$preExistingError) 'classification|pre-existing|summary|outcome' 'outcome-v2/tamper-pre-existing: synchronized summary cannot launder pass'

    $asWarning = Copy-OutcomeReport -Report $valid
    $asWarning.probes[0].classification = 'warning'
    $asWarning.summary.warnings = 1
    $warningError = Assert-OutcomeRejected -Report $asWarning -Name 'outcome-v2/tamper-warning'
    Assert-Match ([string]$warningError) 'classification|warning|summary|outcome' 'outcome-v2/tamper-warning: synchronized summary cannot invent a warning'

    $asRegression = Copy-OutcomeReport -Report $valid
    $asRegression.probes[0].classification = 'regression'
    $asRegression.summary.regressions = 1
    $regressionError = Assert-OutcomeRejected -Report $asRegression -Name 'outcome-v2/tamper-veto'
    Assert-Match ([string]$regressionError) 'classification|regression|veto|summary|outcome' 'outcome-v2/tamper-veto: false veto/passed claims cannot hide a regression'

    # Only identical business failure signatures may become pre-existing. Identical transport
    # failures mean the comparison itself is unproven, even if their text/signatures match.
    $businessA = New-Outcome -Ok $false -ErrorKind 'business' -ErrorSignature 'invalid-input'
    $businessB = New-Outcome -Ok $false -ErrorKind 'business' -ErrorSignature 'invalid-input'
    $business = New-OutcomeReport -OutcomeA $businessA -OutcomeB $businessB -Id 'business-failure' -Classification 'pre-existing' -PreExisting 1
    $businessValidated = $null
    $businessError = $null
    try { $businessValidated = ConvertTo-ToolProbeEvidence -Report $business } catch { $businessError = $_.Exception.Message }
    Assert-True ($null -eq $businessError) "outcome-v2/business: identical business failure signature is pre-existing: $businessError"
    if ($null -ne $businessValidated) {
        Assert-Equal 'pre-existing' ([string]$businessValidated.probes[0].classification) 'outcome-v2/business: derived classification'
        Assert-Equal 'invalid-input' ([string]$businessValidated.probes[0].outcomes.A.error.signature) 'outcome-v2/business: structured signature is retained'
    }

    $transportA = New-Outcome -Ok $false -ErrorKind 'transport' -ErrorSignature 'timeout'
    $transportB = New-Outcome -Ok $false -ErrorKind 'transport' -ErrorSignature 'timeout'
    $transport = New-OutcomeReport -OutcomeA $transportA -OutcomeB $transportB -Id 'transport-timeout' -Classification 'pre-existing' -PreExisting 1
    $transportError = Assert-OutcomeRejected -Report $transport -Name 'outcome-v2/transport'
    Assert-Match ([string]$transportError) 'invalid|transport|timeout|classification|summary' 'outcome-v2/transport: identical timeout is invalid evidence, never pre-existing'

    # Exercise the producer as well as the validator: structured outcomes must survive in
    # every probe, and the producer must apply the same business/transport distinction.
    $plan = [ordered]@{
        sceneA = [ordered]@{ hostIdentity = 'host-a'; candidateHash = 'candidate-a' }
        sceneB = [ordered]@{ hostIdentity = 'host-b'; candidateHash = 'candidate-b' }
        durationWarningMs = 1000
        probes = @(
            [ordered]@{ id = 'transport-timeout'; tool = 'alpha'; request = [ordered]@{ fixture = 'safe.txt' } },
            [ordered]@{ id = 'business-failure'; tool = 'alpha'; request = [ordered]@{ fixture = 'safe.txt' } },
            [ordered]@{ id = 'business-different'; tool = 'alpha'; request = [ordered]@{ fixture = 'safe.txt' } }
        )
    }
    $runner = {
        param($Scene, $Probe)
        $kind = if ($Probe.id -eq 'transport-timeout') { 'transport' } else { 'business' }
        $signature = if ($kind -eq 'transport') {
            'timeout'
        } elseif ($Probe.id -eq 'business-different') {
            $(if ($Scene.hostIdentity -eq 'host-a') { 'invalid-input-a' } else { 'invalid-input-b' })
        } else {
            'invalid-input'
        }
        return [ordered]@{
            ok = $false; tools = @('alpha'); result = $null; durationMs = 25
            error = [ordered]@{ kind = $kind; signature = $signature }
        }
    }
    $produced = Invoke-AutoUpgradeToolAbMatrix -Plan $plan -ProbeRunner $runner
    Assert-Equal 2 ([int]$produced.schemaVersion) 'outcome-v2/producer: schemaVersion is 2'
    Assert-Equal 'tool-ab-v2' ([string]$produced.kind) 'outcome-v2/producer: kind is tool-ab-v2'
    $producedTransport = Get-OutcomeProbe -Report $produced -Id 'transport-timeout'
    $producedBusiness = Get-OutcomeProbe -Report $produced -Id 'business-failure'
    $producedDifferent = Get-OutcomeProbe -Report $produced -Id 'business-different'
    Assert-Equal 'invalid-evidence' ([string]$producedTransport.classification) 'outcome-v2/producer: shared transport timeout vetoes comparison'
    Assert-Equal $true ([bool]$producedTransport.veto) 'outcome-v2/producer: transport timeout veto'
    Assert-Equal 'pre-existing' ([string]$producedBusiness.classification) 'outcome-v2/producer: shared business failure is pre-existing'
    Assert-Equal $false ([bool]$producedBusiness.veto) 'outcome-v2/producer: business failure has no veto'
    Assert-Equal 'invalid-evidence' ([string]$producedDifferent.classification) 'outcome-v2/producer: different business signatures are not pre-existing'
    Assert-Equal $true ([bool]$producedDifferent.veto) 'outcome-v2/producer: different business signatures veto comparison'
    Assert-Equal 'transport' ([string]$producedTransport.outcomes.A.error.kind) 'outcome-v2/producer: side A structured error kind survives'
    Assert-Equal 'timeout' ([string]$producedTransport.outcomes.B.error.signature) 'outcome-v2/producer: side B structured error signature survives'
    Assert-Equal '<null>' ([string]$producedBusiness.outcomes.A.resultShape) 'outcome-v2/producer: failure result shape survives'
    Assert-Equal 25 ([double]$producedBusiness.outcomes.B.durationMs) 'outcome-v2/producer: duration survives'

    # A legacy v1 report may still be read by an explicit legacy path, but a new core
    # attestation must not mint fresh v1 evidence for Commit.
    $coreBase = Join-Path $tmp 'core'
    $coreLive = Join-Path $coreBase 'package'
    $coreCandidate = Join-Path $coreBase 'candidate'
    New-Item -ItemType Directory -Force -Path $coreLive, $coreCandidate | Out-Null
    Set-Content -LiteralPath (Join-Path $coreLive 'package.json') -Value '{"name":"fixture-core","version":"1.0.0"}' -Encoding utf8
    $coreRecord = New-AutoUpgradeTransaction -DataDir (Join-Path $coreBase 'auto-upgrade') -Profile demo `
        -LivePath $coreLive -CandidatePath $coreCandidate -TargetKind core -TargetPackageRoot $coreLive `
        -Now '2026-11-16T00:00:00Z' -TxnId 'core-v1-legacy'
    $legacyV1 = New-OutcomeReport -OutcomeA $passA -OutcomeB $passB -Kind 'tool-ab-v1' -SchemaVersion 1
    $hostExecutable = Join-Path $coreLive 'dsh.cmd'
    $coreGate = [ordered]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null
        url = 'http://127.0.0.1:1'; status = 200; marker = $true; durationMs = 1; error = $null
        hostExecutable = $hostExecutable
        hostProbe = [ordered]@{
            schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
            endpoint = 'http://127.0.0.1:1/rpc'; durationMs = 1; entryCount = 0; activeCount = 0
            entries = @(); error = $null
        }
    }
    $descriptor = [ordered]@{
        executable = $hostExecutable; version = '1.0.0'; source = 'fixture'
        packageJson = Join-Path $coreLive 'package.json'; packageRoot = $coreLive
        nodeModulesRoot = Join-Path $coreLive 'node_modules'; node = $null; pnpm = $null
    }
    $legacyError = $null
    try {
        $null = Write-AutoUpgradePostcheckAttestation -Record $coreRecord -DshHome $coreBase `
            -Gate $coreGate -HostDescriptor $descriptor -AttemptId 'core-v1-attempt' `
            -Now '2026-11-16T00:00:01Z' -ToolProbe $legacyV1 -RequireToolProbe
    } catch { $legacyError = $_.Exception.Message }
    Assert-Match ([string]$legacyError) 'tool-ab-v2|legacy|core' 'outcome-v2/core: new core Commit evidence rejects legacy v1'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $coreBase 'auto-upgrade\attestations') -Recurse -File -ErrorAction SilentlyContinue).Count 'outcome-v2/core: rejected legacy evidence writes no attestation pair'
} catch {
    Assert-True $false "unhandled tool-outcome-next error: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL tool-outcome-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS tool-outcome-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
