# Core post-switch identity and production tool-A/B closure tests.
# Run: pwsh -File test/ps/CoreIdentityClosure.Tests.ps1
# All hosts, descriptors, RPC probes and package roots are hermetic fixtures.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$evidenceModule = Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$revertScript = Join-Path $root 'scripts\Invoke-AutoUpgradeRevert.ps1'
Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force
Import-Module $evidenceModule -Force

function New-CoreRoot {
    param([string]$Path, [string]$Version)
    New-Item -ItemType Directory -Force -Path (Join-Path $Path 'lib'), (Join-Path $Path 'node_modules') | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Encoding utf8 -Value (
        [ordered]@{
            name = '@deepseek-ai/dsh'; version = $Version; bin = @{ dsh = 'bin.js' }
            engines = @{ node = '>=22.0.0 <25.0.0-0' }
        } | ConvertTo-Json -Depth 5 -Compress)
    Set-Content -LiteralPath (Join-Path $Path 'lib\index.js') -Value '// core fixture' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Path 'bin.js') -Value '// dsh fixture' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Path 'node_modules\.package-lock.json') -Value '{"lockfileVersion":3}' -Encoding utf8
}

function New-TestHostDescriptor {
    param($Record, [string]$Version)
    $live = [string]$Record.livePath
    return [ordered]@{
        executable = 'C:\fixture\dsh.cmd'
        version = $Version
        source = 'core-identity-fixture'
        packageJson = Join-Path $live 'package.json'
        packageRoot = $live
        nodeModulesRoot = Split-Path -Parent $live
        node = 'C:\fixture\node.exe'
        pnpm = 'C:\fixture\pnpm.cjs'
    }
}

function Get-TestHostDigest {
    param($Record, $Descriptor)
    $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $Record
    $safe = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $Descriptor) `
        -DshHome (Split-Path -Parent $dataRoot)
    return Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safe
}

function New-ToolReport {
    param([string]$HostA, [string]$HostB, [string]$HashA, [string]$HashB)
    $sceneA = [ordered]@{ hostIdentity = $HostA; candidateHash = $HashA }
    $sceneB = [ordered]@{ hostIdentity = $HostB; candidateHash = $HashB }
    return [ordered]@{
        schemaVersion = 2
        kind = 'tool-ab-v2'
        suiteVersion = 6
        completed = $true
        sceneA = $sceneA
        sceneB = $sceneB
        summary = [ordered]@{
            total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0
            preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0
        }
        probes = @([ordered]@{
            id = 'markitdown-local'; tool = 'markitdown'; classification = 'pass'; veto = $false
            warningReasons = @(); fixture = 'safe.txt'; durationMsA = 1; durationMsB = 1
            sceneA = $sceneA; sceneB = $sceneB
            arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
            outcomes = [ordered]@{
                A = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
                B = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
            }
        })
    }
}

function New-CoreVerifiedFixture {
    param([string]$Name, [bool]$IncludeToolAB = $true)
    $base = Join-Path $tmp $Name
    $homeDir = Join-Path $base 'home'
    $dataDir = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $base 'live-core'
    $candidate = Join-Path $dataDir "shadow\$Name\core\packageRoot"
    New-CoreRoot -Path $live -Version '0.2.1-rc.2'
    New-CoreRoot -Path $candidate -Version '0.2.2-rc.2'
    $journal = Join-Path $dataDir 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile 'web' -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-15T00:00:00Z' -TxnId $Name -TargetKind 'core' -TargetPackageRoot $live
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $baseDescriptor = New-TestHostDescriptor -Record $record -Version '0.2.1-rc.2'
    $promotionDescriptor = New-TestHostDescriptor -Record $record -Version '0.2.2-rc.2'
    $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $record
    $safeBase = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $baseDescriptor) `
        -DshHome (Split-Path -Parent $dataRoot)
    $report = [ordered]@{
        schemaVersion = 3; txnId = $Name; profile = 'web'
        targetKind = 'core'; targetPackageRoot = $live
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        hostIdentity = $safeBase
        hostIdentityDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeBase
    }
    $toolReport = $null
    if ($IncludeToolAB) {
        # Production promotion evidence binds the real base/candidate identities frozen
        # by this transaction, not arbitrary report-generated scene labels.
        $hostA = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeBase
        $hostB = Get-TestHostDigest -Record $record -Descriptor $promotionDescriptor
        $baseHash = [string](Get-ProfileContentFingerprint -ProfilePath $live).hash
        $toolReport = New-ToolReport -HostA $hostA -HostB $hostB -HashA $baseHash -HashB ([string]$record.candidateContentFingerprint)
        $report['toolAB'] = $toolReport
    }
    $reportPath = Join-Path $dataDir "reports\$Name-verification.json"
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath) -VerificationLevel 'verified' `
        -HostDescriptor $baseDescriptor -PromotionHostDescriptor $promotionDescriptor
    return [pscustomobject]@{
        Name = $Name; Base = $base; Home = $homeDir; DataDir = $dataDir; Journal = $journal
        Record = $record; BaseDescriptor = $baseDescriptor; PromotionDescriptor = $promotionDescriptor
        ToolReport = $toolReport
    }
}

function New-HealthyGate {
    param([string]$Executable)
    $probe = [ordered]@{
        schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
        endpoint = 'http://127.0.0.1:1'; durationMs = 1; entryCount = 1; activeCount = 1
        entries = @([ordered]@{ entryId = 'include:demo'; moduleName = 'demo-plugin'; enabled = $true; fiberPhase = 'active' })
        error = $null
    }
    return [ordered]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null
        url = 'http://127.0.0.1:1'; status = 200; marker = $true; durationMs = 1; error = $null
        hostExecutable = $Executable; hostProbe = $probe
    }
}

function Write-CoreAttestation {
    param($Fixture, $Descriptor, [string]$AttemptId, [bool]$WithToolAB = $true)
    $gate = New-HealthyGate -Executable ([string]$Descriptor.executable)
    $parameters = @{
        Record = $Fixture.Record; DshHome = $Fixture.Home; Gate = $gate; HostDescriptor = $Descriptor
        AttemptId = $AttemptId; Now = '2026-11-15T00:10:00Z'; RequireHostProbe = $true
    }
    if ($WithToolAB) {
        $parameters['ToolProbe'] = $Fixture.ToolReport
        $parameters['RequireToolProbe'] = $true
    }
    $reference = Write-AutoUpgradePostcheckAttestation @parameters
    $Fixture.Record = Add-AutoUpgradeAttestationReference -Record $Fixture.Record -Reference $reference -JournalPath $Fixture.Journal
    if ($WithToolAB) {
        $activation = [ordered]@{
            enabledBundles = @('demo-plugin')
            failedBundles  = @()
            finalHost      = [ordered]@{
                pid = 4242; startedAt = '2026-11-15T00:11:00Z'; executable = [string]$Descriptor.executable
                hostIdentityDigest = [string]$Fixture.Record.promotionHostIdentityDigest
            }
            liveRpc        = [ordered]@{
                ok = $true; status = 'passed'
                entries = @([ordered]@{ entryId = 'include:demo'; moduleName = 'demo-plugin'; enabled = $true; fiberPhase = 'active' })
            }
        }
        $liveReference = Write-AutoUpgradeLiveActivationAttestation -Record $Fixture.Record -DshHome $Fixture.Home `
            -HostDescriptor $Descriptor -Activation $activation -AttemptId "$AttemptId-live" -Now '2026-11-15T00:12:00Z'
        $Fixture.Record = Add-AutoUpgradeAttestationReference -Record $Fixture.Record -Reference $liveReference -JournalPath $Fixture.Journal
    }
    return $reference
}

function Invoke-Behavior {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { Assert-True $false "$Name threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)" }
}

# Extract the actual Switch function, but replace only process/host resolution with controlled
# fakes. The real Evidence writer/validator and Transaction functions remain under test.
$parseErrors = $null
$switchAst = [System.Management.Automation.Language.Parser]::ParseFile($switchScript, [ref]$null, [ref]$parseErrors)
Assert-Equal 0 @($parseErrors).Count 'Switch source parses'
foreach ($functionName in @('Add-SwitchStep', 'Invoke-PostcheckEvidence')) {
    $functionAst = $switchAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
    }, $true)
    Assert-True ($null -ne $functionAst) "Switch exposes $functionName for behavioral extraction"
    if ($null -ne $functionAst) { . ([scriptblock]::Create($functionAst.Extent.Text)) }
}

$script:ResolverCalls = 0
$script:PostSwitchDescriptor = $null
function Resolve-SwitchHostDescriptor {
    param([string]$DshHome, [string]$DshCommand, $HostDescriptor)
    $script:ResolverCalls++
    return $script:PostSwitchDescriptor
}
function Invoke-BootGate {
    param(
        [string]$DshCommand, [string]$Profile, [string]$DshHome, [switch]$HostProbe,
        [int]$TimeoutMs, [int]$SettleSeconds
    )
    return New-HealthyGate -Executable $DshCommand
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-core-identity-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    Invoke-Behavior 'standalone core Postcheck' {
        $fixture = New-CoreVerifiedFixture -Name 'CORE-POSTCHECK-INDEPENDENT'
        Invoke-Promote -Record $fixture.Record -JournalPath $fixture.Journal -HostDescriptor $fixture.BaseDescriptor
        $script:ResolverCalls = 0
        $script:PostSwitchDescriptor = $fixture.PromotionDescriptor
        $script:resolvedHome = $fixture.Home
        $script:DshCommand = 'C:\fixture\dsh.cmd'
        $script:profileName = 'web'
        $result = Invoke-PostcheckEvidence -Record $fixture.Record -JournalPath $fixture.Journal
        Assert-Equal 1 $script:ResolverCalls 'standalone Postcheck resolves a fresh post-switch host'
        Assert-True ([bool]$result.Ok) "standalone Postcheck evidence completes: $($result.Problems -join '; ')"
        $document = Get-JsonFile -Path $result.Reference.path
        Assert-Equal '0.2.2-rc.2' ([string]$document.hostDescriptor.version) 'standalone evidence persists the post-switch host identity, not base'
        Assert-Equal 'passed' ([string]$document.result.status) 'standalone evidence is completed and passed'

        # Commit has only one valid core identity: promotion. The base descriptor must not pass.
        $fixture.Record = Read-TransactionRecord -Path $fixture.Record.recordPath
        $null = Write-CoreAttestation -Fixture $fixture -Descriptor $fixture.PromotionDescriptor -AttemptId 'upgrade-commit-tool'
        $baseCommit = Get-AutoUpgradeCommitPreflight -Record $fixture.Record -HostDescriptor $fixture.BaseDescriptor
        $promotionCommit = Get-AutoUpgradeCommitPreflight -Record $fixture.Record -HostDescriptor $fixture.PromotionDescriptor
        Assert-True (-not [bool]$baseCommit.ok) 'upgrade Commit rejects the pre-switch base identity'
        Assert-True ([bool]$promotionCommit.ok) "upgrade Commit accepts only promotion identity: $($promotionCommit.problems -join '; ')"
        $committed = Complete-Transaction -Record $fixture.Record -JournalPath $fixture.Journal -HostDescriptor $fixture.PromotionDescriptor
        Assert-Equal 'committed' ([string]$committed.phase) 'upgrade Commit reaches committed with promotion identity and tool-ab-v1/v5'
    }

    Invoke-Behavior 'Confirm Postcheck without StagedActivation' {
        $fixture = New-CoreVerifiedFixture -Name 'CORE-POSTCHECK-CONFIRM'
        Invoke-Promote -Record $fixture.Record -JournalPath $fixture.Journal -HostDescriptor $fixture.BaseDescriptor
        $script:ResolverCalls = 0
        $script:PostSwitchDescriptor = $fixture.PromotionDescriptor
        $script:resolvedHome = $fixture.Home
        $script:DshCommand = 'C:\fixture\dsh.cmd'
        $script:profileName = 'web'
        # Confirm holds this base descriptor before rename. No StagedActivation helper is
        # involved; the real Postcheck function must not reuse the script-scope base value.
        $script:hostDescriptor = $fixture.BaseDescriptor
        $result = Invoke-PostcheckEvidence -Record $fixture.Record -JournalPath $fixture.Journal
        Assert-Equal 1 $script:ResolverCalls 'Confirm -Postcheck refreshes its base descriptor without StagedActivation'
        Assert-True ([bool]$result.Ok) "Confirm -Postcheck produces completed evidence: $($result.Problems -join '; ')"
        $document = Get-JsonFile -Path $result.Reference.path
        Assert-Equal '0.2.2-rc.2' ([string]$document.hostDescriptor.version) 'Confirm evidence never retains the base version'
    }

    Invoke-Behavior 'production tool A/B gates' {
        # A core upgrade carries boot evidence, not a tool A/B matrix: absence must not block
        # Promote. A matrix that IS present is still validated (tampered case below).
        $missing = New-CoreVerifiedFixture -Name 'CORE-PROMOTE-NO-TOOLAB' -IncludeToolAB $false
        $promoteError = $null
        try {
            Invoke-Promote -Record $missing.Record -JournalPath $missing.Journal -HostDescriptor $missing.BaseDescriptor
        } catch { $promoteError = $_.Exception.Message }
        Assert-True ($null -eq $promoteError) "core upgrade without a tool A/B matrix promotes on boot evidence: $promoteError"
        $liveManifest = Get-JsonFile -Path (Join-Path $missing.Record.livePath 'package.json')
        Assert-Equal '0.2.2-rc.2' ([string]$liveManifest.version) 'matrix-less core Promote installs the candidate'
        Assert-True (Test-Path -LiteralPath $missing.Record.quarantinePath) 'matrix-less core Promote keeps the quarantine copy'

        # A syntactically complete report is still unauthorized when its scene-B hash
        # does not match the candidate content frozen in this transaction.
        $tampered = New-CoreVerifiedFixture -Name 'CORE-PROMOTE-WRONG-CANDIDATE-HASH'
        $tamperedReport = Get-JsonFile -Path $tampered.Record.reportPath
        $tamperedReport.toolAB.sceneB.candidateHash = 'not-the-transaction-candidate'
        $tamperedReport.toolAB.probes[0].sceneB.candidateHash = 'not-the-transaction-candidate'
        Write-TextAtomic -Path $tampered.Record.reportPath -Text ((ConvertTo-CanonicalJson -Value $tamperedReport) + "`n")
        $tampered.Record.reportHash = Get-FileHashHex -Path $tampered.Record.reportPath
        Write-TextAtomic -Path $tampered.Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $tampered.Record) + "`n")
        $tamperedError = $null
        try {
            Invoke-Promote -Record $tampered.Record -JournalPath $tampered.Journal -HostDescriptor $tampered.BaseDescriptor
        } catch { $tamperedError = $_.Exception.Message }
        Assert-True ($null -ne $tamperedError) 'Promote rejects a complete A/B plan bound to the wrong candidate hash'
        Assert-Equal '0.2.1-rc.2' ([string](Get-JsonFile -Path (Join-Path $tampered.Record.livePath 'package.json')).version) `
            'wrong-candidate evidence refusal leaves the base core live'

        # A core upgrade's evidence is boot; the matrix is a plugin-only gate. A legacy core
        # report without toolAB must therefore stay committable, while the boot-only v4 case
        # below proves a missing *boot* attestation is still refused.
        $missingCommit = New-CoreVerifiedFixture -Name 'CORE-COMMIT-NO-TOOLAB'
        Invoke-Promote -Record $missingCommit.Record -JournalPath $missingCommit.Journal -HostDescriptor $missingCommit.BaseDescriptor
        $legacyReport = Get-JsonFile -Path $missingCommit.Record.reportPath
        $legacyReport.Remove('toolAB')
        Write-TextAtomic -Path $missingCommit.Record.reportPath -Text ((ConvertTo-CanonicalJson -Value $legacyReport) + "`n")
        $missingCommit.Record.reportHash = Get-FileHashHex -Path $missingCommit.Record.reportPath
        Write-TextAtomic -Path $missingCommit.Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $missingCommit.Record) + "`n")
        $null = Write-CoreAttestation -Fixture $missingCommit -Descriptor $missingCommit.PromotionDescriptor -AttemptId 'missing-preprod-ab'
        $missingPreflight = Get-AutoUpgradeCommitPreflight -Record $missingCommit.Record -HostDescriptor $missingCommit.PromotionDescriptor
        Assert-True ([bool]$missingPreflight.ok) "core Commit accepts a boot-attested upgrade without a tool A/B matrix: $([string]$missingPreflight.reasonCode)"

        # boot-web-v1/v4 is useful health evidence, but is not a core upgrade A/B gate.
        $bootOnly = New-CoreVerifiedFixture -Name 'CORE-COMMIT-BOOT-ONLY'
        Invoke-Promote -Record $bootOnly.Record -JournalPath $bootOnly.Journal -HostDescriptor $bootOnly.BaseDescriptor
        $null = Write-CoreAttestation -Fixture $bootOnly -Descriptor $bootOnly.PromotionDescriptor -AttemptId 'boot-only-v4' -WithToolAB $false
        $bootCommitError = $null
        try {
            $null = Complete-Transaction -Record $bootOnly.Record -JournalPath $bootOnly.Journal -HostDescriptor $bootOnly.PromotionDescriptor
        } catch { $bootCommitError = $_.Exception.Message }
        Assert-True ($null -ne $bootCommitError) 'boot-only v4 cannot Commit a new core upgrade'
        $bootRecord = Read-TransactionRecord -Path $bootOnly.Record.recordPath
        Assert-Equal 'promoted' ([string]$bootRecord.phase) 'boot-only refusal leaves the transaction promoted, not committed'
    }

    Invoke-Behavior 'core Revert post-switch identity' {
        $source = New-CoreVerifiedFixture -Name 'CORE-REVERT-SOURCE'
        Invoke-Promote -Record $source.Record -JournalPath $source.Journal -HostDescriptor $source.BaseDescriptor
        $null = Write-CoreAttestation -Fixture $source -Descriptor $source.PromotionDescriptor -AttemptId 'revert-source-commit'
        # The source is committed through the real public gate. T2 itself is created by the
        # real Revert CLI, so its post-switch identity direction is exercised end to end.
        $null = Complete-Transaction -Record $source.Record -JournalPath $source.Journal -HostDescriptor $source.PromotionDescriptor
        $revert = Invoke-Script @($revertScript, '-DshHome', $source.Home, '-TxnId', $source.Name, '-Confirm')
        Assert-Equal 0 $revert.code "Revert fixture creation succeeds without invoking DSH: $($revert.text)"
        $revertJson = $revert.json | ConvertFrom-Json
        $revertRecord = Read-TransactionRecord -Path (Join-Path $source.DataDir "tx\$($revertJson.txnId).json")
        $oldDescriptor = $source.BaseDescriptor
        $newDescriptor = $source.PromotionDescriptor
        $oldDigest = Get-TestHostDigest -Record $revertRecord -Descriptor $oldDescriptor
        $newDigest = Get-TestHostDigest -Record $revertRecord -Descriptor $newDescriptor
        Assert-Equal $oldDigest ([string]$revertRecord.promotionHostIdentityDigest) 'Revert binds promotion identity to the old core being restored'
        Assert-True ([string]$revertRecord.promotionHostIdentityDigest -cne $newDigest) 'Revert identity direction is not accidentally the newer pre-revert core'

        # Give T2 its own valid pre-change A/B plan (new core -> restored old core), so
        # the identity-direction assertions remain reachable after the N1 Promote gate.
        $revertTool = New-ToolReport -HostA $newDigest -HostB $oldDigest `
            -HashA ([string](Get-ProfileContentFingerprint -ProfilePath $revertRecord.livePath).hash) `
            -HashB ([string]$revertRecord.candidateContentFingerprint)
        $revertReport = Get-JsonFile -Path ([string]$revertRecord.reportPath)
        $revertReport['toolAB'] = $revertTool
        Write-TextAtomic -Path ([string]$revertRecord.reportPath) -Text ((ConvertTo-CanonicalJson -Value $revertReport) + "`n")
        $revertRecord.reportHash = Get-FileHashHex -Path ([string]$revertRecord.reportPath)
        Write-TextAtomic -Path ([string]$revertRecord.recordPath) -Text ((ConvertTo-CanonicalJson -Value $revertRecord) + "`n")
        $revertFixture = [pscustomobject]@{
            Record = $revertRecord; Home = $source.Home; Journal = $source.Journal; ToolReport = $revertTool
        }
        Invoke-Promote -Record $revertFixture.Record -JournalPath $source.Journal -HostDescriptor $newDescriptor
        $null = Write-CoreAttestation -Fixture $revertFixture -Descriptor $oldDescriptor -AttemptId 'revert-old-core'
        $oldCommit = Get-AutoUpgradeCommitPreflight -Record $revertFixture.Record -HostDescriptor $oldDescriptor
        $newCommit = Get-AutoUpgradeCommitPreflight -Record $revertFixture.Record -HostDescriptor $newDescriptor
        Assert-True ([bool]$oldCommit.ok) "Revert Commit accepts the restored old post-switch host: $($oldCommit.problems -join '; ')"
        Assert-True (-not [bool]$newCommit.ok) 'Revert Commit rejects the newer pre-revert host identity'
        $revertCommitted = Complete-Transaction -Record $revertFixture.Record -JournalPath $source.Journal -HostDescriptor $oldDescriptor
        Assert-Equal 'committed' ([string]$revertCommitted.phase) 'Revert reaches committed only in the old-core direction'
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL core-identity-closure: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS core-identity-closure: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
