# M1 evidence integration contract: tool A/B is a distinct, fail-closed postcheck suite.
# Run: pwsh -File test/ps/ToolEvidence.Tests.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-tool-evidence-' + [guid]::NewGuid().ToString('n'))
function New-ToolEvidenceFixture {
    param([string]$Name)
    $base = Join-Path $tmp $Name
    $dshHome = Join-Path $base 'home'
    $live = Join-Path $dshHome 'profiles\demo'
    $candidate = Join-Path $base 'candidate'
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir (Join-Path $dshHome 'auto-upgrade') -Profile demo `
        -LivePath $live -CandidatePath $candidate -Now '2026-11-14T00:00:00Z' -TxnId $Name
    $record.candidateOwnershipFingerprint = Get-ProfileOwnershipFingerprint -ProfilePath $live
    $probe = [ordered]@{
        schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed';
        endpoint = 'http://127.0.0.1:1'; durationMs = 1; entryCount = 1; activeCount = 1;
        entries = @([ordered]@{ entryId = 'include:demo'; moduleName = 'demo-plugin'; enabled = $true; fiberPhase = 'active' }); error = $null
    }
    $gate = [ordered]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null;
        url = 'http://127.0.0.1:1'; status = 200; marker = $true; durationMs = 1; error = $null;
        hostExecutable = 'C:\fixture\dsh.cmd'; hostProbe = $probe
    }
    $sceneA = [ordered]@{ hostIdentity = 'host-a'; candidateHash = 'hash-a' }
    $sceneB = [ordered]@{ hostIdentity = 'host-b'; candidateHash = 'hash-b' }
    $report = [ordered]@{
        schemaVersion = 1
        kind = 'tool-ab-v1'
        sceneA = $sceneA
        sceneB = $sceneB
        summary = [ordered]@{ total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0; preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0 }
        probes = @([ordered]@{
            id = 'markitdown-local'; tool = 'markitdown'; classification = 'pass'; veto = $false
            warningReasons = @(); fixture = 'safe.txt'; durationMsA = 1; durationMsB = 1
            sceneA = $sceneA; sceneB = $sceneB; arguments = [ordered]@{ fixture = 'safe.txt' }
        })
    }
    return [pscustomobject]@{ home = $dshHome; record = $record; gate = $gate; report = $report }
}
try {
    $fixture = New-ToolEvidenceFixture -Name 'TOOL-VALID'
    $reference = $null
    $writeError = $null
    try {
        $reference = Write-AutoUpgradePostcheckAttestation -Record $fixture.record -DshHome $fixture.home `
            -Gate $fixture.gate -HostVersion '0.2.2-rc.2' -HostSource 'fixture' -AttemptId 'attempt-tool-1' `
            -Now '2026-11-14T00:00:01Z' -ToolProbe $fixture.report -RequireToolProbe
    } catch { $writeError = $_.Exception.Message }
    Assert-True ($null -eq $writeError) "M1/evidence: valid tool A/B evidence is writable: $writeError"
    if ($reference) {
        $document = Get-Content -LiteralPath $reference.path -Raw | ConvertFrom-Json
        Assert-Equal 'tool-ab-v1' ([string]$document.probeSuite.id) 'M1/evidence: tool A/B has its own suite id'
        Assert-Equal 5 ([int]$document.probeSuite.version) 'M1/evidence: tool A/B suite version is explicit'
        Assert-Equal 'passed' ([string]$document.result.toolProbeStatus) 'M1/evidence: result binds tool probe status'
        Assert-Equal 1 ([int]$document.result.toolProbeTotal) 'M1/evidence: result binds tool probe count'
        $raw = Get-Content -LiteralPath $document.rawEvidencePath -Raw | ConvertFrom-Json
        Assert-Equal 'markitdown-local' ([string]$raw.gate.toolProbe.probes[0].id) 'M1/evidence: raw report retains probe identity'
        Assert-Equal $false ([bool]$raw.gate.toolProbe.summary.veto) 'M1/evidence: raw report retains veto bit'
        $fixture.record.attestations = @($reference)
        Write-TextAtomic -Path $fixture.record.recordPath -Text ((ConvertTo-CanonicalJson -Value $fixture.record) + "`n")
        $health = Test-AutoUpgradePostcheckEvidence -Record $fixture.record
        Assert-True ($null -ne $health) 'M1/evidence: validator returns a structured result'
        Assert-True ([bool]$health.ok) "M1/evidence: valid tool A/B attestation passes validation: $($health.problems -join ';')"
    } else {
        Assert-True $false 'M1/evidence: no attestation reference was returned'
    }

    $missing = New-ToolEvidenceFixture -Name 'TOOL-MISSING'
    $missingError = $null
    try {
        $null = Write-AutoUpgradePostcheckAttestation -Record $missing.record -DshHome $missing.home `
            -Gate $missing.gate -HostVersion '0.2.2-rc.2' -HostSource 'fixture' -AttemptId 'attempt-tool-2' `
            -Now '2026-11-14T00:00:02Z' -RequireToolProbe
    } catch { $missingError = $_.Exception.Message }
    Assert-True (([string]$missingError -match 'tool|probe|required') -and ([string]$missingError -notmatch '找不到与参数名称|parameter.*not.*found|A parameter cannot be found')) 'M1/evidence: required tool report cannot be omitted'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $missing.home 'auto-upgrade\attestations') -Recurse -File -ErrorAction SilentlyContinue).Count 'M1/evidence: missing tool report writes no evidence'

    $invalid = New-ToolEvidenceFixture -Name 'TOOL-INVALID'
    $invalid.report.Remove('summary')
    $invalidError = $null
    try {
        $null = Write-AutoUpgradePostcheckAttestation -Record $invalid.record -DshHome $invalid.home `
            -Gate $invalid.gate -HostVersion '0.2.2-rc.2' -HostSource 'fixture' -AttemptId 'attempt-tool-3' `
            -Now '2026-11-14T00:00:03Z' -ToolProbe $invalid.report -RequireToolProbe
    } catch { $invalidError = $_.Exception.Message }
    Assert-True (([string]$invalidError -match 'tool|probe|summary|schema') -and ([string]$invalidError -notmatch '找不到与参数名称|parameter.*not.*found|A parameter cannot be found')) 'M1/evidence: malformed tool report fails closed'
} catch {
    Assert-True $false "unhandled tool-evidence test error: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL tool-evidence: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS tool-evidence: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
