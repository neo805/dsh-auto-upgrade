# Deterministic tool-level A/B matrix: regression, absorption, warning and evidence safety.
# Run: pwsh -File test/ps/ToolProbe.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.ToolProbe.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host "FAIL tool-probe: target module is missing: $modulePath (0 assertions executed)" -ForegroundColor Red
    exit 1
}
try {
    Import-Module $modulePath -Force -ErrorAction Stop
} catch {
    Write-Host "FAIL tool-probe: target module import failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
if (-not (Get-Command Invoke-AutoUpgradeToolAbMatrix -ErrorAction SilentlyContinue)) {
    Write-Host 'FAIL tool-probe: missing command: Invoke-AutoUpgradeToolAbMatrix (0 assertions executed)' -ForegroundColor Red
    exit 1
}

function New-ToolProbePlan {
    param([array]$Probes)
    return @{
        sceneA = @{
            hostIdentity = 'host-a'
            candidateHash = 'candidate-a'
            token = 'dummy-scene-token'
        }
        sceneB = @{
            hostIdentity = 'host-b'
            candidateHash = 'candidate-b'
            cookie = 'dummy-scene-cookie'
        }
        # A deterministic warning threshold avoids wall-clock timing or implementation-specific ratios.
        durationWarningMs = 1000
        probes = @($Probes)
    }
}

function New-ToolProbe {
    param(
        [string]$Id,
        [string]$Tool = 'alpha',
        $Request = @{ fixture = 'shared-fixture' }
    )
    return @{ id = $Id; tool = $Tool; request = $Request }
}

function Get-ToolProbeResult {
    param($Report, [string]$Id)
    return @($Report.probes | Where-Object { $_.id -eq $Id })[0]
}

function Assert-ToolClassification {
    param($Report, [string]$Id, [string]$Classification, [bool]$Veto, [string]$Name)
    $probe = Get-ToolProbeResult -Report $Report -Id $Id
    Assert-True ($null -ne $probe) "$Name`: probe result exists"
    Assert-Equal $Classification $probe.classification "$Name`: classification"
    Assert-Equal $Veto $probe.veto "$Name`: veto"
}

function Assert-NoToolSecrets {
    param($Report, [string[]]$Sentinels, [string]$Name)
    $json = $Report | ConvertTo-Json -Depth 30 -Compress
    foreach ($sentinel in $Sentinels) {
        Assert-True ($json -notmatch [regex]::Escape($sentinel)) "$Name`: '$sentinel' is absent from the report"
    }
    Assert-Match $json 'shared-fixture' "$Name`: non-sensitive fixture evidence remains reviewable"
}

try {
    # ---------------------------------------------------- identical plan, stable per-scene order, bound evidence
    $plainRequest = [pscustomobject]@{
        fixture = 'shared-fixture'
        token = 'dummy-request-token'
        nested = @{
            cookie = 'dummy-request-cookie'
            secret = 'dummy-request-secret'
        }
    }
    $orderedPlan = New-ToolProbePlan -Probes @(
        (New-ToolProbe -Id 'probe-1' -Tool 'alpha' -Request $plainRequest),
        (New-ToolProbe -Id 'probe-2' -Tool 'beta' -Request $plainRequest),
        (New-ToolProbe -Id 'probe-3' -Tool 'gamma' -Request $plainRequest)
    )
    $calls = [System.Collections.Generic.List[string]]::new()
    $orderedRunner = {
        param($Scene, $Probe)
        $calls.Add("$($Scene.hostIdentity)/$($Probe.id)/$($Probe.request.fixture)")
        return @{
            ok = $true
            tools = @('alpha', 'beta', 'gamma')
            result = @{
                value = 'ok'
                token = 'dummy-result-token'
                cookie = 'dummy-result-cookie'
                secret = 'dummy-result-secret'
                path = 'C:\private\fixture.txt'
            }
            durationMs = 100
            error = $null
        }
    }.GetNewClosure()
    $orderedReport = Invoke-AutoUpgradeToolAbMatrix -Plan $orderedPlan -ProbeRunner $orderedRunner
    Assert-Equal 6 $calls.Count 'order: every probe runs once in each scene'
    $aOrder = @($calls | Where-Object { $_.StartsWith('host-a/') } | ForEach-Object { ($_ -split '/')[1] }) -join ','
    $bOrder = @($calls | Where-Object { $_.StartsWith('host-b/') } | ForEach-Object { ($_ -split '/')[1] }) -join ','
    Assert-Equal 'probe-1,probe-2,probe-3' $aOrder 'order: scene A follows plan order'
    Assert-Equal 'probe-1,probe-2,probe-3' $bOrder 'order: scene B follows the same plan order'
    Assert-Equal 6 @($calls | Where-Object { $_.EndsWith('/shared-fixture') }).Count 'plain-object args: every call receives the same request payload'
    Assert-Equal 3 @($orderedReport.probes).Count 'report: one comparison per probe'
    Assert-Equal 3 $orderedReport.summary.total 'summary: total probe count'
    Assert-Equal $false $orderedReport.summary.veto 'summary: matching matrix has no veto'
    Assert-Equal $true $orderedReport.summary.passed 'summary: valid matching matrix passes'
    foreach ($id in @('probe-1', 'probe-2', 'probe-3')) {
        Assert-ToolClassification -Report $orderedReport -Id $id -Classification 'pass' -Veto $false -Name "match/$id"
    }
    Assert-Equal 'host-a' $orderedReport.sceneA.hostIdentity 'evidence: report binds scene A host identity'
    Assert-Equal 'candidate-a' $orderedReport.sceneA.candidateHash 'evidence: report binds scene A candidate hash'
    Assert-Equal 'host-b' $orderedReport.sceneB.hostIdentity 'evidence: report binds scene B host identity'
    Assert-Equal 'candidate-b' $orderedReport.sceneB.candidateHash 'evidence: report binds scene B candidate hash'
    $boundProbe = Get-ToolProbeResult -Report $orderedReport -Id 'probe-1'
    Assert-Equal 'probe-1' $boundProbe.id 'evidence: probe id is bound'
    Assert-Equal 'alpha' $boundProbe.tool 'evidence: tool name is bound'
    Assert-Equal 'host-a' $boundProbe.sceneA.hostIdentity 'evidence: per-probe scene A host identity'
    Assert-Equal 'candidate-a' $boundProbe.sceneA.candidateHash 'evidence: per-probe scene A candidate hash'
    Assert-Equal 'host-b' $boundProbe.sceneB.hostIdentity 'evidence: per-probe scene B host identity'
    Assert-Equal 'candidate-b' $boundProbe.sceneB.candidateHash 'evidence: per-probe scene B candidate hash'
    Assert-NoToolSecrets -Report $orderedReport -Name 'redaction' -Sentinels @(
        'dummy-scene-token', 'dummy-scene-cookie', 'dummy-request-token', 'dummy-request-cookie',
        'dummy-request-secret', 'dummy-result-token', 'dummy-result-cookie', 'dummy-result-secret', 'C:\private\fixture.txt'
    )

    # ---------------------------------------------------- disappearance is a regression (not an empty-list parse case)
    $disappearPlan = New-ToolProbePlan -Probes @((New-ToolProbe -Id 'disappear' -Tool 'alpha'))
    $disappearRunner = {
        param($Scene, $Probe)
        $isA = $Scene.hostIdentity -eq 'host-a'
        return @{
            ok = $true
            tools = $(if ($isA) { @('alpha', 'other') } else { @('other') })
            result = @{ value = 'ok' }
            durationMs = 100
            error = $null
        }
    }.GetNewClosure()
    $disappearReport = Invoke-AutoUpgradeToolAbMatrix -Plan $disappearPlan -ProbeRunner $disappearRunner
    Assert-ToolClassification -Report $disappearReport -Id 'disappear' -Classification 'regression' -Veto $true -Name 'regression/tool-disappeared'
    Assert-Equal $true $disappearReport.summary.veto 'regression/tool-disappeared: summary vetoes rollout'
    Assert-Equal $false $disappearReport.summary.passed 'regression/tool-disappeared: summary cannot pass'
    Assert-Equal 1 $disappearReport.summary.regressions 'regression/tool-disappeared: summary count'

    # ---------------------------------------------------- a new B error and a B timeout are both regressions
    $failurePlan = New-ToolProbePlan -Probes @(
        (New-ToolProbe -Id 'new-error' -Tool 'alpha'),
        (New-ToolProbe -Id 'new-timeout' -Tool 'beta')
    )
    $failureRunner = {
        param($Scene, $Probe)
        $failed = $Scene.hostIdentity -eq 'host-b'
        $error = $null
        if ($failed -and $Probe.id -eq 'new-error') { $error = 'RPC failed in candidate' }
        if ($failed -and $Probe.id -eq 'new-timeout') { $error = 'timeout after 30000ms' }
        return @{
            ok = (-not $failed)
            tools = @('alpha', 'beta')
            result = $(if ($failed) { $null } else { @{ value = 'ok' } })
            durationMs = $(if ($Probe.id -eq 'new-timeout') { 30000 } else { 100 })
            error = $error
        }
    }.GetNewClosure()
    $failureReport = Invoke-AutoUpgradeToolAbMatrix -Plan $failurePlan -ProbeRunner $failureRunner
    Assert-ToolClassification -Report $failureReport -Id 'new-error' -Classification 'regression' -Veto $true -Name 'regression/new-error'
    Assert-ToolClassification -Report $failureReport -Id 'new-timeout' -Classification 'regression' -Veto $true -Name 'regression/new-timeout'
    Assert-Equal 2 $failureReport.summary.regressions 'regression/new-failures: summary counts both'
    Assert-Equal $true $failureReport.summary.veto 'regression/new-failures: summary veto'
    Assert-Equal $false $failureReport.summary.passed 'regression/new-failures: summary cannot pass'

    # ---------------------------------------------------- explicit official absorption is non-veto
    $absorptionPlan = New-ToolProbePlan -Probes @((New-ToolProbe -Id 'absorbed' -Tool 'alpha'))
    $absorptionPlan.officialAbsorptionMap = @{ alpha = 'official.alpha' }
    $absorptionRunner = {
        param($Scene, $Probe)
        $isA = $Scene.hostIdentity -eq 'host-a'
        return @{
            ok = $true
            tools = $(if ($isA) { @('alpha', 'other') } else { @('official.alpha', 'other') })
            result = @{ value = 'ok' }
            durationMs = 100
            error = $null
        }
    }.GetNewClosure()
    $absorptionReport = Invoke-AutoUpgradeToolAbMatrix -Plan $absorptionPlan -ProbeRunner $absorptionRunner
    Assert-ToolClassification -Report $absorptionReport -Id 'absorbed' -Classification 'official-absorption' -Veto $false -Name 'official-absorption'
    Assert-Equal $false $absorptionReport.summary.veto 'official-absorption: summary non-veto'
    Assert-Equal $true $absorptionReport.summary.passed 'official-absorption: explicit absorption can pass'
    Assert-Equal 1 $absorptionReport.summary.officialAbsorptions 'official-absorption: summary count'

    # ---------------------------------------------------- the same existing failure is not a candidate regression
    $existingPlan = New-ToolProbePlan -Probes @((New-ToolProbe -Id 'existing' -Tool 'alpha'))
    $existingRunner = {
        param($Scene, $Probe)
        return @{
            ok = $false
            tools = @('alpha')
            result = $null
            durationMs = 100
            error = [ordered]@{ kind = 'business'; signature = 'the same fixture failure in both scenes' }
        }
    }
    $existingReport = Invoke-AutoUpgradeToolAbMatrix -Plan $existingPlan -ProbeRunner $existingRunner
    Assert-ToolClassification -Report $existingReport -Id 'existing' -Classification 'pre-existing' -Veto $false -Name 'pre-existing'
    Assert-Equal $false $existingReport.summary.veto 'pre-existing: summary non-veto'
    Assert-Equal 1 $existingReport.summary.preExisting 'pre-existing: summary count'

    # ---------------------------------------------------- schema and large duration changes are warnings only
    $warningPlan = New-ToolProbePlan -Probes @(
        (New-ToolProbe -Id 'schema-change' -Tool 'alpha'),
        (New-ToolProbe -Id 'duration-change' -Tool 'beta')
    )
    $warningRunner = {
        param($Scene, $Probe)
        $isA = $Scene.hostIdentity -eq 'host-a'
        $result = @{ value = 'ok' }
        if ($Probe.id -eq 'schema-change' -and $isA) { $result = @{ value = 'ok'; count = 1 } }
        $duration = 100
        if ($Probe.id -eq 'duration-change') { $duration = $(if ($isA) { 10 } else { 5000 }) }
        return @{
            ok = $true
            tools = @('alpha', 'beta')
            result = $result
            durationMs = $duration
            error = $null
        }
    }.GetNewClosure()
    $warningReport = Invoke-AutoUpgradeToolAbMatrix -Plan $warningPlan -ProbeRunner $warningRunner
    Assert-ToolClassification -Report $warningReport -Id 'schema-change' -Classification 'warning' -Veto $false -Name 'warning/schema'
    Assert-ToolClassification -Report $warningReport -Id 'duration-change' -Classification 'warning' -Veto $false -Name 'warning/duration'
    $schemaWarning = Get-ToolProbeResult -Report $warningReport -Id 'schema-change'
    $durationWarning = Get-ToolProbeResult -Report $warningReport -Id 'duration-change'
    Assert-True (@($schemaWarning.warningReasons) -contains 'schema') 'warning/schema: reason is machine-readable'
    Assert-True (@($durationWarning.warningReasons) -contains 'duration') 'warning/duration: reason is machine-readable'
    Assert-Equal 2 $warningReport.summary.warnings 'warning: summary count'
    Assert-Equal $false $warningReport.summary.veto 'warning: summary non-veto'
    Assert-Equal $true $warningReport.summary.passed 'warning: warnings do not fail an otherwise valid matrix'

    # ---------------------------------------------------- empty inventory is invalid evidence, never an all-pass
    $emptyPlan = New-ToolProbePlan -Probes @((New-ToolProbe -Id 'empty-tools' -Tool 'alpha'))
    $emptyRunner = {
        param($Scene, $Probe)
        return @{ ok = $true; tools = @(); result = $null; durationMs = 0; error = $null }
    }
    $emptyReport = Invoke-AutoUpgradeToolAbMatrix -Plan $emptyPlan -ProbeRunner $emptyRunner
    Assert-ToolClassification -Report $emptyReport -Id 'empty-tools' -Classification 'invalid-evidence' -Veto $true -Name 'invalid/empty-tools'
    Assert-Equal $true $emptyReport.summary.veto 'invalid/empty-tools: fail-closed summary veto'
    Assert-Equal $false $emptyReport.summary.passed 'invalid/empty-tools: cannot be reported as all-pass'
    Assert-Equal 1 $emptyReport.summary.invalidEvidence 'invalid/empty-tools: summary count'

    # A tools/list parse failure is not a pre-existing tool failure: there is no trustworthy
    # baseline evidence to compare, so even A=parse failure / B=success must fail closed.
    $parsePlan = New-ToolProbePlan -Probes @((New-ToolProbe -Id 'parse-failure' -Tool 'alpha'))
    $parseRunner = {
        param($Scene, $Probe)
        $isA = $Scene.hostIdentity -eq 'host-a'
        return @{
            ok = (-not $isA)
            tools = $(if ($isA) { $null } else { @('alpha') })
            result = $(if ($isA) { $null } else { @{ value = 'ok' } })
            durationMs = 100
            error = $(if ($isA) { 'tools/list parse failure: invalid JSON' } else { $null })
        }
    }.GetNewClosure()
    $parseReport = Invoke-AutoUpgradeToolAbMatrix -Plan $parsePlan -ProbeRunner $parseRunner
    Assert-ToolClassification -Report $parseReport -Id 'parse-failure' -Classification 'invalid-evidence' -Veto $true -Name 'invalid/parse-failure'
    Assert-Equal $true $parseReport.summary.veto 'invalid/parse-failure: fail-closed summary veto'
    Assert-Equal $false $parseReport.summary.passed 'invalid/parse-failure: cannot be reported as all-pass'
    Assert-Equal 1 $parseReport.summary.invalidEvidence 'invalid/parse-failure: summary count'
} catch {
    Assert-True $false "unhandled tool-probe test error: $($_.Exception.Message)"
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL tool-probe: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS tool-probe: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
