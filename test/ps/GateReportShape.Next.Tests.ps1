#requires -Version 7.0
<#
.SYNOPSIS
    Every gate report that reaches evidence must carry the factory's shape.
.DESCRIPTION
    A real rc.5 run died on a headless profile: Invoke-AutoUpgradeVerify.ps1 built its own
    skip/config-only boot object, ConvertTo-GateEvidence read `failingEntries` under
    Set-StrictMode -Version Latest, and the whole verify aborted with
    "找不到属性 failingEntries". Hand-rolled gate objects are the defect; the factory plus a
    tolerant conversion are the fix, and this test pins both.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$gates = Join-Path $root 'scripts\lib\AutoUpgrade.Gates.psm1'
$verify = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
Import-Module $gates -Force

try {
    # 1. The headless shape a real run needed: config-only runtime gate, no web app.
    $configOnly = New-AutoUpgradeGateReport -Gate 'runtime' -Status 'config-only' -Ok $true `
        -Reason 'profile has no @deepseek-ai/dsh-web-app; configuration-only evidence'
    Assert-Equal 'config-only' $configOnly.status 'factory: status is set'
    Assert-True ([bool]$configOnly.ok) 'factory: ok is set'
    Assert-Equal 'runtime' $configOnly.gate 'factory: gate name is set'

    $configEvidence = ConvertTo-GateEvidence -Gate $configOnly
    Assert-Equal 'config-only' $configEvidence['status'] 'config-only boot converts under strict mode'
    Assert-Equal 0 @($configEvidence['failingEntries']).Count 'config-only boot carries an empty failingEntries array'
    Assert-Equal 0 @($configEvidence['activationDiagnostics']).Count 'config-only boot carries an empty diagnostics array'
    Assert-True ($null -eq $configEvidence['refusalClass']) 'config-only boot has no refusal class'
    Assert-Match ([string]$configEvidence['note']) 'configuration-only evidence' 'the reason survives into the evidence note'

    # 2. The skipped shape (NoBoot / dump failed / config failed).
    $skipped = New-AutoUpgradeGateReport -Gate 'start' -Status 'skipped' -Reason 'dump gate failed'
    $skippedEvidence = ConvertTo-GateEvidence -Gate $skipped
    Assert-Equal 'skipped' $skippedEvidence['status'] 'skipped boot converts under strict mode'
    Assert-Match ([string]$skippedEvidence['note']) 'dump gate failed' 'the skip reason survives'

    # 3. Legacy/partial objects (older persisted evidence, or any future hand-built one)
    #    must convert instead of throwing: losing a run over a missing optional field is worse
    #    than defaulting it.
    $partial = [pscustomobject]@{ gate = 'start'; ok = $false; status = 'skipped' }
    $partialEvidence = ConvertTo-GateEvidence -Gate $partial
    Assert-Equal 'skipped' $partialEvidence['status'] 'a partial gate object still converts'
    Assert-True ($false -eq [bool]$partialEvidence['timedOut']) 'missing booleans default to false'
    Assert-Equal 0 @($partialEvidence['skippedBundles']).Count 'missing collections default to empty'

    # 4. The production script must not build its own gate literals again.
    $verifyText = Get-Content -LiteralPath $verify -Raw
    Assert-True ($verifyText -match 'New-AutoUpgradeGateReport') 'Verify builds gate evidence through the factory'
    Assert-True (-not ($verifyText -match "gate\s*=\s*'config-only'")) 'no hand-rolled config-only gate literal'
    Assert-True (-not ($verifyText -match "reason\s*=\s*'profile has no")) 'no hand-rolled skip reason literal'
    # 5. The classification helper and the factory must agree for the two impact shapes.
    $core = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
    Import-Module $core -Force
    Assert-Equal 'web-boot' (Get-AutoUpgradeCoreImpactRuntime -Bundles @('x', '@deepseek-ai/dsh-web-app')) 'a profile with the web app boots over HTTP'
    Assert-Equal 'config-only' (Get-AutoUpgradeCoreImpactRuntime -Bundles @('x', 'y')) 'a headless profile is config-only'
    $headlessEvidence = ConvertTo-GateEvidence -Gate (New-AutoUpgradeGateReport -Gate 'runtime' -Status 'config-only' -Ok $true -Reason 'headless')
    Assert-Equal 'config-only' $headlessEvidence['status'] 'the headless impact gate converts under strict mode'

    # 6. No third hand-rolled boot literal may come back.
    Assert-True (-not ($verifyText.Contains("gate = 'start'; ok = " + [char]36 + "false"))) 'no hand-rolled skipped gate literal remains'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL gate-report-shape: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS gate-report-shape: $($script:Assertions) assertions"
exit 0
