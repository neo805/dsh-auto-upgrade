#Requires -Version 7.4
# N10 red-first: a plugin upgrade is a profile transaction whose target.name identifies the
# plugin. It must consume tool-ab-v2, while legacy tool-ab-v1/suite-v5 stays read-only.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force

function Invoke-N10Behavior {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { Assert-True $false "$Name threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)" }
}

function New-N10PluginProfile {
    param([string]$Path, [string]$Version, [string]$PluginVersion)
    $pluginRoot = Join-Path $Path 'node_modules\@fixture\plugin'
    New-Item -ItemType Directory -Force -Path $Path, $pluginRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Encoding utf8 -Value (
        [ordered]@{
            name = 'demo-profile'; version = $Version
            dependencies = [ordered]@{ '@fixture/plugin' = $PluginVersion }
        } | ConvertTo-Json -Depth 5 -Compress)
    Set-Content -LiteralPath (Join-Path $Path 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $pluginRoot 'package.json') -Encoding utf8 -Value (
        [ordered]@{
            name = '@fixture/plugin'; version = $PluginVersion
            engines = [ordered]@{ dsh = '>=0.2.0-rc.1 <0.3.0-0' }
        } | ConvertTo-Json -Depth 5 -Compress)
    Set-Content -LiteralPath (Join-Path $pluginRoot 'index.js') -Value "// plugin $PluginVersion" -Encoding utf8
}

function New-N10ToolReport {
    param(
        [Parameter(Mandatory = $true)][string]$HostA,
        [Parameter(Mandatory = $true)][string]$HostB,
        [Parameter(Mandatory = $true)][string]$HashA,
        [Parameter(Mandatory = $true)][string]$HashB,
        [ValidateSet(1, 2)][int]$SchemaVersion = 2
    )
    $sceneA = [ordered]@{ hostIdentity = $HostA; candidateHash = $HashA }
    $sceneB = [ordered]@{ hostIdentity = $HostB; candidateHash = $HashB }
    $probe = [ordered]@{
        id = 'markitdown-local'; tool = 'markitdown'; classification = 'pass'; veto = $false
        warningReasons = @(); fixture = 'safe.txt'; durationMsA = 1; durationMsB = 1
        sceneA = $sceneA; sceneB = $sceneB
        arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
    }
    $report = [ordered]@{
        schemaVersion = $SchemaVersion
        kind = if ($SchemaVersion -eq 2) { 'tool-ab-v2' } else { 'tool-ab-v1' }
        sceneA = $sceneA; sceneB = $sceneB
        summary = [ordered]@{
            total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0
            preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0
        }
    }
    if ($SchemaVersion -eq 2) {
        $report.suiteVersion = 6
        $report.completed = $true
        $probe.outcomes = [ordered]@{
            A = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
            B = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
        }
    }
    $report.probes = @($probe)
    return $report
}

function New-N10PluginVerifiedFixture {
    # The promote preflight refuses while any host shows `--profile <name>`. A fixture named
    # `web` therefore fails on a developer machine that legitimately runs a Web host, so the
    # fixture uses a profile name no real host ever uses; the layout under test is unchanged.
    param([string]$Name)
    $homeDir = Join-Path $tmp $Name
    $dataDir = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\n10pluginfixture'
    $candidate = Join-Path $dataDir "shadow\$Name\home\profiles\n10pluginfixture"
    New-N10PluginProfile -Path $live -Version '1.0.0' -PluginVersion '1.0.0'
    New-N10PluginProfile -Path $candidate -Version '1.1.0' -PluginVersion '1.1.0'
    $journal = Join-Path $dataDir 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile 'n10pluginfixture' -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-23T00:00:00Z' -TxnId $Name
    $record.target = [ordered]@{
        kind = 'plugin'; name = '@fixture/plugin'; spec = '1.1.0'; version = '1.1.0'
    }
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $toolReport = New-N10ToolReport -HostA 'fixture-host-a' -HostB 'fixture-host-b' `
        -HashA ([string](Get-ProfileContentFingerprint -ProfilePath $live).hash) `
        -HashB ([string]$record.candidateContentFingerprint)
    $report = [ordered]@{
        schemaVersion = 3; txnId = $Name; profile = 'n10pluginfixture'; targetKind = 'profile'
        target = $record.target
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        toolAB = $toolReport
    }
    $reportPath = Join-Path $dataDir "reports\$Name-verification.json"
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath) -VerificationLevel 'verified'
    return [pscustomobject]@{
        Name = $Name; Home = $homeDir; DataDir = $dataDir; Journal = $journal
        Record = $record; ToolReport = $toolReport
    }
}

function New-N10HealthyGate {
    param([string]$Executable)
    return [ordered]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null
        url = 'http://127.0.0.1:1'; status = 200; marker = $true; durationMs = 1; error = $null
        hostExecutable = $Executable
        hostProbe = [ordered]@{
            schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
            endpoint = 'http://127.0.0.1:1/rpc'; durationMs = 1; entryCount = 1; activeCount = 1
            entries = @([ordered]@{ entryId = 'include:demo'; moduleName = '@fixture/plugin'; enabled = $true; fiberPhase = 'active' })
            error = $null
        }
    }
}

$script:N10HostDescriptor = [pscustomobject]@{
    executable = 'C:\fixture\dsh.cmd'; version = '0.2.2-rc.5'; source = 'n10-plugin-fixture'
    packageJson = 'C:\fixture\dsh\package.json'; packageRoot = 'C:\fixture\dsh'
    nodeModulesRoot = 'C:\fixture'; node = 'C:\fixture\node.exe'; pnpm = 'C:\fixture\pnpm.cjs'
}
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-n10-plugin-evidence-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    Invoke-N10Behavior 'plugin v2 and candidate-content-v2 pass the real Commit preflight' {
        $fixture = New-N10PluginVerifiedFixture -Name 'N10-PLUGIN-V2-COMMIT'
        Assert-Equal 'profile' ([string]$fixture.Record.targetKind) 'plugin upgrade retains the real profile transaction layout'
        Assert-Equal '@fixture/plugin' ([string]$fixture.Record.target.name) 'target.name identifies the plugin inside the profile'
        Assert-Match ([string]$fixture.Record.fingerprintVersion) '(^|\+)candidate-content-v2($|\+)' `
            'plugin transaction freezes candidate-content-v2 before promotion'
        Invoke-Promote -Record $fixture.Record -JournalPath $fixture.Journal
        $reference = Write-AutoUpgradePostcheckAttestation -Record $fixture.Record -DshHome $fixture.Home `
            -Gate (New-N10HealthyGate -Executable ([string]$script:N10HostDescriptor.executable)) `
            -HostDescriptor $script:N10HostDescriptor -AttemptId 'n10-plugin-v2' -Now '2026-11-23T00:10:00Z' `
            -RequireHostProbe -ToolProbe $fixture.ToolReport -RequireToolProbe
        Assert-Equal 'tool-ab-v2' ([string]$reference.suiteId) 'new plugin postcheck persists tool-ab-v2'
        $fixture.Record = Add-AutoUpgradeAttestationReference -Record $fixture.Record -Reference $reference -JournalPath $fixture.Journal
        $fixture.Record = Read-TransactionRecord -Path ([string]$fixture.Record.recordPath)
        $preflight = Get-AutoUpgradeCommitPreflight -Record $fixture.Record -HostDescriptor $script:N10HostDescriptor
        Assert-True ([bool]$preflight.ok) "plugin tool-ab-v2 must pass real Commit preflight: $(@($preflight.problems) -join '; ')"
    }

    Invoke-N10Behavior 'new plugin v1 evidence is rejected before any attestation write' {
        $homeDir = Join-Path $tmp 'N10-PLUGIN-V1-REJECT'
        $dataDir = Join-Path $homeDir 'auto-upgrade'
        $live = Join-Path $homeDir 'profiles\n10pluginfixture'
        $candidate = Join-Path $dataDir 'shadow\N10-PLUGIN-V1-REJECT\home\profiles\n10pluginfixture'
        New-N10PluginProfile -Path $live -Version '1.0.0' -PluginVersion '1.0.0'
        New-N10PluginProfile -Path $candidate -Version '1.1.0' -PluginVersion '1.1.0'
        $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile 'n10pluginfixture' -LivePath $live -CandidatePath $candidate `
            -Now '2026-11-23T00:11:00Z' -TxnId 'N10-PLUGIN-V1-REJECT'
        $record.target = [ordered]@{
            kind = 'plugin'; name = '@fixture/plugin'; spec = '1.1.0'; version = '1.1.0'
        }
        $legacy = New-N10ToolReport -HostA 'legacy-host-a' -HostB 'legacy-host-b' `
            -HashA 'legacy-a' -HashB 'legacy-b' -SchemaVersion 1
        $writeError = $null
        try {
            $null = Write-AutoUpgradePostcheckAttestation -Record $record -DshHome $homeDir `
                -Gate (New-N10HealthyGate -Executable ([string]$script:N10HostDescriptor.executable)) `
                -HostDescriptor $script:N10HostDescriptor -AttemptId 'n10-plugin-v1-reject' `
                -Now '2026-11-23T00:11:00Z' -RequireHostProbe -ToolProbe $legacy -RequireToolProbe
        } catch { $writeError = $_.Exception.Message }
        Assert-Match ([string]$writeError) 'tool-ab-v2|legacy' `
            "new plugin tool-ab-v1 must be rejected as legacy (actual: $writeError)"
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $homeDir 'auto-upgrade\attestations') -Recurse -File -ErrorAction SilentlyContinue).Count `
            'rejected new plugin v1 writes no raw/main attestation pair'
    }

    Invoke-N10Behavior 'legacy tool-ab-v1 remains readable without minting new evidence' {
        $legacy = New-N10ToolReport -HostA 'legacy-host-a' -HostB 'legacy-host-b' `
            -HashA 'legacy-candidate-a' -HashB 'legacy-candidate-b' -SchemaVersion 1
        $parsed = ConvertTo-ToolProbeEvidence -Report $legacy
        Assert-Equal 1 ([int]$parsed.schemaVersion) 'legacy read path keeps schemaVersion 1'
        Assert-Equal 'tool-ab-v1' ([string]$parsed.kind) 'legacy read path keeps tool-ab-v1; existing suite-v5 receipts are not rewritten'
        Assert-Equal 'pass' ([string]$parsed.probes[0].classification) 'legacy evidence semantics are not degraded'
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL n10-plugin-evidence-closure: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS n10-plugin-evidence-closure: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
