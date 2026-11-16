# N8.1 core activation closure red tests.
# Run: pwsh -NoProfile -File test/ps/CoreActivation.Next.Tests.ps1
# All transaction data, queue jobs, profiles and host descriptors are hermetic fixtures.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$evidenceModule = Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1'
$readinessModule = Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1'
$liveModule = Join-Path $root 'scripts\lib\AutoUpgrade.LiveActivation.psm1'
$webAdapterModule = Join-Path $root 'scripts\lib\AutoUpgrade.WebHostAdapter.psm1'
$supervisorModule = Join-Path $root 'scripts\lib\AutoUpgrade.Supervisor.psm1'
$supervisorScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSupervisor.ps1'

Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force
Import-Module $evidenceModule -Force
Import-Module $readinessModule -Force
Import-Module $liveModule -Force
Import-Module $webAdapterModule -Force
Import-Module $supervisorModule -Force

function Invoke-Behavior {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { Assert-True $false "$Name threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)" }
}

function New-NextCoreRoot {
    param([string]$Path, [string]$Version)
    New-Item -ItemType Directory -Force -Path (Join-Path $Path 'lib'), (Join-Path $Path 'node_modules') | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Encoding utf8 -Value (
        [ordered]@{
            name = '@deepseek-ai/dsh'; version = $Version; bin = @{ dsh = 'bin.js' }
            engines = @{ node = '>=22.0.0 <25.0.0-0' }
        } | ConvertTo-Json -Depth 5 -Compress)
    Set-Content -LiteralPath (Join-Path $Path 'lib\index.js') -Value '// core activation next fixture' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Path 'bin.js') -Value '// dsh fixture' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Path 'node_modules\.package-lock.json') -Value '{"lockfileVersion":3}' -Encoding utf8
}

function New-NextHostDescriptor {
    param($Record, [string]$Version, [string]$Executable = 'C:\fixture\promotion\dsh.cmd')
    $live = [string]$Record.livePath
    return [ordered]@{
        executable = $Executable
        version = $Version
        source = 'core-activation-next-fixture'
        packageJson = Join-Path $live 'package.json'
        packageRoot = $live
        nodeModulesRoot = Split-Path -Parent $live
        node = 'C:\fixture\node.exe'
        pnpm = 'C:\fixture\pnpm.cjs'
    }
}

function Get-NextHostDigest {
    param($Record, $Descriptor)
    $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $Record
    $safe = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $Descriptor) `
        -DshHome (Split-Path -Parent $dataRoot)
    return Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safe
}

function New-NextToolReport {
    param([string]$HostA, [string]$HostB, [string]$HashA, [string]$HashB)
    $sceneA = [ordered]@{ hostIdentity = $HostA; candidateHash = $HashA }
    $sceneB = [ordered]@{ hostIdentity = $HostB; candidateHash = $HashB }
    return [ordered]@{
        schemaVersion = 2; kind = 'tool-ab-v2'; suiteVersion = 6; completed = $true
        sceneA = $sceneA; sceneB = $sceneB
        summary = [ordered]@{
            total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0
            preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0
        }
        probes = @([ordered]@{
            id = 'core-activation-next'; tool = 'markitdown'; classification = 'pass'; veto = $false
            warningReasons = @(); fixture = 'safe.txt'; durationMs = 1; durationMsA = 1; durationMsB = 1
            sceneA = $sceneA; sceneB = $sceneB
            arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
            outcomes = [ordered]@{
                A = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
                B = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
            }
        })
    }
}

function New-NextHealthyGate {
    param([string]$Executable)
    $probe = [ordered]@{
        schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
        endpoint = 'http://127.0.0.1:1'; durationMs = 1; entryCount = 1; activeCount = 1
        entries = @([ordered]@{ entryId = 'alpha-entry'; moduleName = 'alpha-plugin'; enabled = $true; fiberPhase = 'active' })
        error = $null
    }
    return [ordered]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null
        url = 'http://127.0.0.1:1'; status = 200; marker = $true; durationMs = 1; error = $null
        hostExecutable = $Executable; hostProbe = $probe
    }
}

function New-NextPromotedCore {
    param([string]$Name)
    $base = Join-Path $tmp $Name
    $homeDir = Join-Path $base 'home'
    $dataDir = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $base 'live-core'
    $candidate = Join-Path $dataDir "shadow\$Name\core\packageRoot"
    New-NextCoreRoot -Path $live -Version '1.0.0'
    New-NextCoreRoot -Path $candidate -Version '2.0.0'
    $journal = Join-Path $dataDir 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile 'web' -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-16T00:00:00Z' -TxnId $Name -TargetKind 'core' -TargetPackageRoot $live
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $baseDescriptor = New-NextHostDescriptor -Record $record -Version '1.0.0' -Executable 'C:\fixture\base\dsh.cmd'
    $promotionDescriptor = New-NextHostDescriptor -Record $record -Version '2.0.0' -Executable 'C:\fixture\promotion\dsh.cmd'
    $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $record
    $safeBase = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $baseDescriptor) `
        -DshHome (Split-Path -Parent $dataRoot)
    $baseDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeBase
    $promotionDigest = Get-NextHostDigest -Record $record -Descriptor $promotionDescriptor
    $toolReport = New-NextToolReport -HostA $baseDigest -HostB $promotionDigest `
        -HashA ([string](Get-ProfileContentFingerprint -ProfilePath $live).hash) `
        -HashB ([string]$record.candidateContentFingerprint)
    $report = [ordered]@{
        schemaVersion = 3; txnId = $Name; profile = 'web'
        targetKind = 'core'; targetPackageRoot = $live
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        hostIdentity = $safeBase; hostIdentityDigest = $baseDigest
        toolProbe = $toolReport
        toolProbeHash = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $toolReport) -Length 64
    }
    $reportPath = Join-Path $dataDir "reports\$Name-verification.json"
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath) -VerificationLevel 'verified' `
        -HostDescriptor $baseDescriptor -PromotionHostDescriptor $promotionDescriptor
    Invoke-Promote -Record $record -JournalPath $journal -HostDescriptor $baseDescriptor
    $record = Read-TransactionRecord -Path ([string]$record.recordPath)
    $fixture = [pscustomobject]@{
        Name = $Name; Base = $base; Home = $homeDir; DataDir = $dataDir; Journal = $journal
        Record = $record; BaseDescriptor = $baseDescriptor; PromotionDescriptor = $promotionDescriptor
        ToolReport = $toolReport
    }
    $reference = Write-AutoUpgradePostcheckAttestation -Record $record -DshHome $homeDir `
        -Gate (New-NextHealthyGate -Executable ([string]$promotionDescriptor.executable)) `
        -HostDescriptor $promotionDescriptor -AttemptId "$Name-postcheck" -Now '2026-11-16T00:10:00Z' `
        -RequireHostProbe -RequireToolProbe -ToolProbe $toolReport
    $fixture.Record = Add-AutoUpgradeAttestationReference -Record $record -Reference $reference -JournalPath $journal
    return $fixture
}

function Add-NextLiveActivationEvidence {
    <#
    .SYNOPSIS Build one live-activation-v1 raw/main pair and bind it through the real Transaction API.
    .DESCRIPTION This is evidence-fixture construction, not a validator/preflight mock. Mutations are applied
                 before all hashes are calculated so negative cases test semantics, not hash corruption.
    #>
    param([Parameter(Mandatory = $true)]$Fixture, [scriptblock]$Mutate = $null)
    $record = $Fixture.Record
    $identity = Get-AutoUpgradeArtifactIdentitySnapshot -Path ([string]$record.livePath) -TargetKind 'core'
    $artifactIdentity = [ordered]@{
        liveManifest = $identity.manifest
        liveOwnership = $identity.ownership
        livePath = [string]$record.livePath
    }
    $hostDescriptor = Copy-NextDescriptor -Descriptor $Fixture.PromotionDescriptor -Overrides @{}
    $activation = [ordered]@{
        enabledBundles = @('alpha-plugin')
        failedBundles = @()
        finalHost = [ordered]@{
            pid = 4242
            startedAt = '2026-11-16T00:11:00Z'
            executable = [string]$Fixture.PromotionDescriptor.executable
            hostIdentityDigest = [string]$record.promotionHostIdentityDigest
        }
        liveRpc = [ordered]@{
            ok = $true
            status = 'passed'
            entries = @([ordered]@{
                entryId = 'alpha-entry'; moduleName = 'alpha-plugin'; enabled = $true; fiberPhase = 'active'
            })
        }
    }
    $attestationId = "$($record.txnId)-live-activation-final"
    $txDir = Join-Path (Get-AutoUpgradeAttestationRoot -DshHome $Fixture.Home) ([string]$record.txnId)
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null
    $rawPath = Join-Path $txDir "$attestationId-raw.json"
    $mainPath = Join-Path $txDir "$attestationId.json"
    $promotionReference = @($record.attestations | Where-Object { [string]$_.type -eq 'postcheck' })[-1]
    $raw = [ordered]@{
        schemaVersion = 1
        kind = 'live-activation-v1'
        txnId = [string]$record.txnId
        profile = [string]$record.profile
        capturedAt = '2026-11-16T00:12:00Z'
        candidateContentFingerprint = [string]$record.candidateContentFingerprint
        promotionHostIdentityDigest = [string]$record.promotionHostIdentityDigest
        hostDescriptor = $hostDescriptor
        artifactIdentity = $artifactIdentity
        activation = $activation
    }
    $main = [ordered]@{
        schemaVersion = 1
        type = 'live-activation'
        kind = 'live-activation-v1'
        attestationId = $attestationId
        txnId = [string]$record.txnId
        profile = [string]$record.profile
        createdAt = '2026-11-16T00:12:00Z'
        candidateContentFingerprint = [string]$record.candidateContentFingerprint
        promotionHostIdentityDigest = [string]$record.promotionHostIdentityDigest
        hostDescriptor = $hostDescriptor
        artifactIdentity = $artifactIdentity
        activation = $activation
        result = [ordered]@{ status = 'passed'; terminal = 'committed' }
        rawEvidencePath = $rawPath
        rawEvidenceHash = $null
        parentAttestations = @([ordered]@{
            path = [string]$promotionReference.path
            sha256 = [string]$promotionReference.sha256
        })
    }
    if ($null -ne $Mutate) { & $Mutate $raw $main }
    Write-TextAtomic -Path $rawPath -Text ((ConvertTo-CanonicalJson -Value $raw) + "`n")
    $main.rawEvidenceHash = Get-FileHashHex -Path $rawPath
    Write-TextAtomic -Path $mainPath -Text ((ConvertTo-CanonicalJson -Value $main) + "`n")
    $reference = [ordered]@{
        type = 'live-activation'
        kind = 'live-activation-v1'
        path = $mainPath
        sha256 = Get-FileHashHex -Path $mainPath
        status = 'passed'
        terminal = 'committed'
        attemptId = "$($record.txnId)-live-final"
        createdAt = '2026-11-16T00:12:00Z'
    }
    $Fixture.Record = Add-AutoUpgradeAttestationReference -Record $record -Reference $reference -JournalPath $Fixture.Journal
    return [pscustomobject]@{
        Record = $Fixture.Record; RawPath = $rawPath; MainPath = $mainPath
        Reference = $reference; Raw = $raw; Main = $main
    }
}

function New-NextProfile {
    param([string]$Path)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Encoding utf8 -Value (
        '{"dsh":{"profile":{"bundles":["alpha-plugin"]}}}')
    Set-Content -LiteralPath (Join-Path $Path 'cordis.patch.yml') -Encoding utf8 -Value '# original next fixture'
    Set-Content -LiteralPath (Join-Path $Path 'copy-sentinel.txt') -Encoding utf8 -Value 'must not be copied on invalid identity'
}

function Add-NextMarker {
    param([string]$Path, [string]$Name)
    Add-Content -LiteralPath $Path -Value $Name -Encoding utf8
}

function Copy-NextDescriptor {
    param($Descriptor, [hashtable]$Overrides)
    if ($Descriptor -isnot [System.Collections.IDictionary]) { throw 'Copy-NextDescriptor expects an IDictionary' }
    $copy = [ordered]@{}
    foreach ($entry in $Descriptor.GetEnumerator()) { $copy[$entry.Key] = $entry.Value }
    foreach ($entry in $Overrides.GetEnumerator()) { $copy[$entry.Key] = $entry.Value }
    return $copy
}

function Assert-NextPermanentJob {
    param($Job, [string]$Label)
    Assert-Equal 'FAILED' ([string]$Job.state) $Label
    Assert-True ([bool]$Job.terminal -and [bool]$Job.intervention -and [string]$Job.nextAction -eq 'INTERVENTION') `
        "$Label is terminal/permanent, not retryable (terminal=$($Job.terminal), intervention=$($Job.intervention), next=$($Job.nextAction))"
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-core-activation-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    Invoke-Behavior 'N8.1 core Commit requires final live-activation-v1 evidence' {
        $fixture = New-NextPromotedCore -Name 'N81-COMMIT-NO-LIVE-ACTIVATION'
        $record = $fixture.Record
        Assert-Equal 'promoted' ([string]$record.phase) 'fixture: core transaction is promoted'
        Assert-Equal 'tool-ab-v2' ([string]$fixture.ToolReport.kind) 'fixture: valid pre-change tool A/B exists'
        Assert-True (@($record.attestations).Count -gt 0) 'fixture: live-candidate Postcheck attestation exists'
        Assert-Equal 0 @($record.attestations | Where-Object { [string]$_.kind -eq 'live-activation-v1' }).Count `
            'fixture: final live-activation-v1 evidence is deliberately absent'

        $recordPath = [string]$record.recordPath
        $entryPath = Join-Path $fixture.DataDir 'entry.json'
        $recordBefore = Get-ShortHash -Text (Get-Content -LiteralPath $recordPath -Raw) -Length 64
        $journalBefore = Get-ShortHash -Text (Get-Content -LiteralPath $fixture.Journal -Raw) -Length 64
        $entryBefore = if (Test-Path -LiteralPath $entryPath) { Get-Content -LiteralPath $entryPath -Raw } else { $null }
        $liveBefore = Get-FileHashHex -Path (Join-Path ([string]$record.livePath) 'package.json')
        $quarantineBefore = Get-FileHashHex -Path (Join-Path ([string]$record.quarantinePath) 'package.json')

        $readiness = Get-AutoUpgradeReadiness -Action COMMIT -DshHome $fixture.Home -Record $record `
            -HostDescriptor $fixture.PromotionDescriptor -ApplyAuthorized $true
        Assert-True ([string]$readiness.decision -ne 'ready') `
            "core readiness must reject missing live-activation-v1 (actual: $($readiness.decision)/$($readiness.reasonCode))"

        $commitError = $null
        try {
            $null = Complete-Transaction -Record $record -JournalPath $fixture.Journal -HostDescriptor $fixture.PromotionDescriptor
        } catch { $commitError = $_.Exception.Message }
        Assert-True ($null -ne $commitError) 'core Commit must refuse tool-ab/postcheck-only evidence'
        Assert-Match ([string]$commitError) '(?i)live[- ]activation|live-activation-v1' `
            'core Commit refusal identifies the missing final activation evidence'

        $after = Read-TransactionRecord -Path $recordPath
        Assert-Equal 'promoted' ([string]$after.phase) 'refused core Commit remains promoted and recoverable'
        Assert-Equal $recordBefore (Get-ShortHash -Text (Get-Content -LiteralPath $recordPath -Raw) -Length 64) `
            'refused core Commit does not rewrite the transaction record'
        Assert-Equal $journalBefore (Get-ShortHash -Text (Get-Content -LiteralPath $fixture.Journal -Raw) -Length 64) `
            'refused core Commit does not append a journal entry'
        $entryAfter = if (Test-Path -LiteralPath $entryPath) { Get-Content -LiteralPath $entryPath -Raw } else { $null }
        Assert-Equal $entryBefore $entryAfter 'refused core Commit does not publish entry state'
        Assert-Equal $liveBefore (Get-FileHashHex -Path (Join-Path ([string]$record.livePath) 'package.json')) `
            'refused core Commit leaves the promoted live candidate untouched'
        Assert-Equal $quarantineBefore (Get-FileHashHex -Path (Join-Path ([string]$record.quarantinePath) 'package.json')) `
            'refused core Commit leaves quarantine untouched'
    }

    Invoke-Behavior 'N8.1 valid live-activation evidence is accepted by the real Commit path' {
        $fixture = New-NextPromotedCore -Name 'N81-COMMIT-VALID-LIVE-ACTIVATION'
        $evidence = Add-NextLiveActivationEvidence -Fixture $fixture
        $record = $evidence.Record
        Assert-Equal 1 @($record.attestations | Where-Object {
                [string]$_.type -eq 'live-activation' -and [string]$_.kind -eq 'live-activation-v1'
            }).Count 'fixture: one valid final live activation attestation is bound'
        $result = Complete-Transaction -Record $record -JournalPath $fixture.Journal -HostDescriptor $fixture.PromotionDescriptor
        Assert-Equal 'committed' ([string]$result.phase) 'valid final live evidence passes the real Commit path'
        $persisted = Read-TransactionRecord -Path ([string]$record.recordPath)
        Assert-Equal 'committed' ([string]$persisted.phase) 'valid final live evidence persists the committed transaction'
    }

    $liveMutationCases = @(
        [pscustomobject]@{ Name = 'txn'; Mutation = {
                param($Raw, $Main)
                $Raw.txnId = 'WRONG-TXN'; $Main.txnId = 'WRONG-TXN'
            } },
        [pscustomobject]@{ Name = 'profile'; Mutation = {
                param($Raw, $Main)
                $Raw.profile = 'desktop'; $Main.profile = 'desktop'
            } },
        [pscustomobject]@{ Name = 'candidate'; Mutation = {
                param($Raw, $Main)
                $wrong = ('0' * 64) -join ''
                $Raw.candidateContentFingerprint = $wrong; $Main.candidateContentFingerprint = $wrong
            } },
        [pscustomobject]@{ Name = 'promotion'; Mutation = {
                param($Raw, $Main)
                $wrong = ('0' * 64) -join ''
                $Raw.promotionHostIdentityDigest = $wrong; $Main.promotionHostIdentityDigest = $wrong
            } },
        [pscustomobject]@{ Name = 'host'; Mutation = {
                param($Raw, $Main)
                $Main.hostDescriptor.executable = 'C:\fixture\wrong-host\dsh.cmd'
            } },
        [pscustomobject]@{ Name = 'enabled'; Mutation = {
                param($Raw, $Main)
                $Main.activation.enabledBundles = @('alpha-plugin', 'unverified-plugin')
            } },
        [pscustomobject]@{ Name = 'failed'; Mutation = {
                param($Raw, $Main)
                $Main.activation.failedBundles = @('unreported-plugin')
            } },
        [pscustomobject]@{ Name = 'rpc'; Mutation = {
                param($Raw, $Main)
                $Main.activation.liveRpc.ok = $false; $Main.activation.liveRpc.status = 'failed'
            } }
    )
    foreach ($case in $liveMutationCases) {
        Invoke-Behavior "N8.1 Commit rejects semantically wrong live evidence: $($case.Name)" {
            $fixture = New-NextPromotedCore -Name "N81-COMMIT-WRONG-$($case.Name)"
            $evidence = Add-NextLiveActivationEvidence -Fixture $fixture -Mutate $case.Mutation
            $record = $evidence.Record
            Assert-Equal ([string]$evidence.Reference.sha256) (Get-FileHashHex -Path $evidence.MainPath) `
                "$($case.Name) fixture: mutated main evidence has a valid reference hash"
            Assert-Equal ([string]$evidence.Main.rawEvidenceHash) (Get-FileHashHex -Path $evidence.RawPath) `
                "$($case.Name) fixture: mutated raw evidence has a valid raw hash"

            $recordBefore = Get-ShortHash -Text (Get-Content -LiteralPath ([string]$record.recordPath) -Raw) -Length 64
            $journalBefore = Get-ShortHash -Text (Get-Content -LiteralPath $fixture.Journal -Raw) -Length 64
            $commitError = $null
            try {
                $null = Complete-Transaction -Record $record -JournalPath $fixture.Journal -HostDescriptor $fixture.PromotionDescriptor
            } catch { $commitError = $_.Exception.Message }
            Assert-True ($null -ne $commitError -and [string]$commitError -match '(?i)live[- ]activation') `
                "$($case.Name): Commit rejects the semantic binding, not merely a hash (actual: $commitError)"
            $after = Read-TransactionRecord -Path ([string]$record.recordPath)
            Assert-Equal 'promoted' ([string]$after.phase) "$($case.Name): refused evidence leaves the transaction promoted"
            Assert-Equal $recordBefore (Get-ShortHash -Text (Get-Content -LiteralPath ([string]$record.recordPath) -Raw) -Length 64) `
                "$($case.Name): refused evidence does not rewrite the record"
            Assert-Equal $journalBefore (Get-ShortHash -Text (Get-Content -LiteralPath $fixture.Journal -Raw) -Length 64) `
                "$($case.Name): refused evidence does not append a journal entry"
        }
    }

    Invoke-Behavior 'N8.1 Web adapter requires enabled AND active' {
        $webHome = Join-Path $tmp 'web-adapter-home'
        $source = Join-Path $tmp 'web-adapter-source'
        New-NextProfile -Path $source
        $config = @'
- id: failed-entry
  name: failed-plugin
- id: inactive-entry
  name: inactive-plugin
- id: empty-entry
  name: empty-plugin
- id: active-entry
  name: active-plugin
- id: disabled-active-entry
  name: disabled-active-plugin
'@
        $entries = @(
            [pscustomobject]@{ entryId = 'failed-entry'; moduleName = 'failed-plugin'; enabled = $true; fiberPhase = 'failed' },
            [pscustomobject]@{ entryId = 'inactive-entry'; moduleName = 'inactive-plugin'; enabled = $true; fiberPhase = 'inactive' },
            [pscustomobject]@{ entryId = 'empty-entry'; moduleName = 'empty-plugin'; enabled = $true; fiberPhase = '' },
            [pscustomobject]@{ entryId = 'active-entry'; moduleName = 'active-plugin'; enabled = $true; fiberPhase = 'active' },
            [pscustomobject]@{ entryId = 'disabled-active-entry'; moduleName = 'disabled-active-plugin'; enabled = $false; fiberPhase = 'active' }
        )
        $hostProbeModule = Get-Module AutoUpgrade.HostProbe
        $fakeHost = Join-Path $tmp 'controlled-next-host.cmd'
        Set-Content -LiteralPath $fakeHost -Encoding ascii -Value "@echo off`r`necho http://127.0.0.1:39123/?token=controlled-next`r`nexit /b 0`r`n"
        & $hostProbeModule {
            param($fixtureEntries)
            $script:CoreActivationNextEntries = @($fixtureEntries)
            function script:Invoke-AutoUpgradeHostRpcProbe {
                param([string]$Url, [int]$TimeoutSeconds)
                return [pscustomobject]@{
                    ok = $true; entries = @($script:CoreActivationNextEntries)
                    entryCount = @($script:CoreActivationNextEntries).Count; activeCount = 1; error = $null
                }
            }
        } $entries
        try {
            $adapter = New-AutoUpgradeWebHostAdapter -DshCommand $fakeHost -DshHome $webHome `
                -Profile 'next-web' -ProfilePath $source -ConfigText $config `
                -Bundles @('failed-plugin', 'inactive-plugin', 'empty-plugin', 'active-plugin', 'disabled-active-plugin') -TimeoutSeconds 2
            $started = & $adapter.StartHost @{ phase = 'n81-probe'; enabledBundles = @() }
            Assert-True ([bool]$started.ok) "controlled Web adapter start succeeds: $($started.error)"
            $all = & $adapter.ProbeHost @{
                phase = 'n81-probe'
                enabledBundles = @('failed-plugin', 'inactive-plugin', 'empty-plugin', 'active-plugin', 'disabled-active-plugin')
            }
            Assert-True (-not [bool]$all.ok) 'enabled failed/inactive/empty and disabled active entries must not satisfy activation'
            Assert-Equal 'disabled-active-plugin,empty-plugin,failed-plugin,inactive-plugin' (@($all.failedBundles | Sort-Object) -join ',') `
                'active set contains only enabled=true + fiberPhase=active'
            $activeOnly = & $adapter.ProbeHost @{ phase = 'n81-active'; enabledBundles = @('active-plugin') }
            Assert-True ([bool]$activeOnly.ok) "enabled=true + fiberPhase=active remains valid: $($activeOnly.error)"
            Assert-Equal 0 @($activeOnly.failedBundles).Count 'the sole genuinely active bundle is not reported missing'
        } finally {
            if ($null -ne $adapter) { $null = & $adapter.StopHost @{ phase = 'n81-cleanup'; enabledBundles = @() } }
            & $hostProbeModule { Remove-Item -Path Function:script:Invoke-AutoUpgradeHostRpcProbe -Force -ErrorAction SilentlyContinue }
        }
    }

    Invoke-Behavior 'N8.1 portable host without its shim fails closed' {
        $portableHome = Join-Path $tmp 'portable-no-shim-home'
        $nodeHome = Join-Path $portableHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node'
        $nodeModules = Join-Path $nodeHome 'node_modules'
        $packageRoot = Join-Path $nodeModules '@deepseek-ai\dsh'
        $bin = Join-Path $nodeModules '.bin'
        New-Item -ItemType Directory -Force -Path $packageRoot, $bin | Out-Null
        Set-Content -LiteralPath (Join-Path $packageRoot 'package.json') -Encoding utf8 -Value (
            '{"name":"@deepseek-ai/dsh","version":"2.0.0"}')
        Set-Content -LiteralPath (Join-Path $nodeHome 'node.exe') -Encoding ascii -Value ''

        $ambientHome = Join-Path $tmp 'ambient-other-home'
        $ambientModules = Join-Path $ambientHome 'node_modules'
        $ambientRoot = Join-Path $ambientModules '@deepseek-ai\dsh'
        $ambientBin = Join-Path $ambientModules '.bin'
        New-Item -ItemType Directory -Force -Path $ambientRoot, $ambientBin | Out-Null
        Set-Content -LiteralPath (Join-Path $ambientRoot 'package.json') -Encoding utf8 -Value (
            '{"name":"@deepseek-ai/dsh","version":"9.9.9"}')
        $ambientDsh = Join-Path $ambientBin 'dsh.cmd'
        Set-Content -LiteralPath $ambientDsh -Encoding ascii -Value "@echo off`r`nexit /b 0`r`n"

        $oldPath = $env:PATH
        $descriptor = $null
        $resolveError = $null
        try {
            $env:PATH = $ambientBin + [System.IO.Path]::PathSeparator + $oldPath
            try { $descriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $portableHome } catch { $resolveError = $_.Exception.Message }
        } finally { $env:PATH = $oldPath }
        Assert-True ($null -ne $resolveError) 'selected portable packageRoot without .bin/dsh shim must throw instead of using ambient dsh'
        Assert-Equal $null $descriptor 'failed portable resolution never returns a mixed portable/ambient descriptor'
        if ($null -ne $descriptor) {
            Assert-True ([string]$descriptor.executable -ne $ambientDsh) `
                "portable packageRoot must not borrow ambient executable (actual: $($descriptor.executable))"
        }
    }

    Invoke-Behavior 'N8.1 Supervisor rejects fixture bypass and mismatched durable identity before side effects' {
        # Extract the real worker and its durable-payload helpers. Only host/process boundaries
        # are controlled below; the real Supervisor queue, leases, CAS and LiveActivation run.
        # Dynamically extracted functions have no file-backed PSScriptRoot. Bind only that
        # module-location value; the worker's validation and activation logic stay unchanged.
        $script:NextSupervisorScriptRoot = Join-Path $root 'scripts'
        # GetNewClosure() runs the real handler in a dynamic module. These are process-local
        # path/binding fixtures only; no production module or persistent profile is changed.
        $global:liveModule = $liveModule
        $global:webAdapterModule = $webAdapterModule
        $global:coreModule = $coreModule
        $global:gatesModule = Join-Path $root 'scripts\lib\AutoUpgrade.Gates.psm1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($supervisorScript, [ref]$null, [ref]$parseErrors)
        Assert-Equal 0 @($parseErrors).Count 'Supervisor source parses for behavioral extraction'
        foreach ($name in @('Get-SupervisorJobRecord', 'Get-SupervisorPayloadValue', 'Build-SupervisorPayload', 'Invoke-SupervisorWorker')) {
            $functionAst = $ast.Find({ param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
            Assert-True ($null -ne $functionAst) "Supervisor exposes $name"
            if ($null -ne $functionAst) {
                $functionText = $functionAst.Extent.Text
                if ($name -eq 'Invoke-SupervisorWorker') {
                    $functionText = $functionText.Replace('$PSScriptRoot', '$script:NextSupervisorScriptRoot')
                }
                . ([scriptblock]::Create($functionText))
            }
        }

        # The worker normally imports these modules itself. They are already loaded above;
        # suppress only repeated imports so the controlled host boundaries stay in force.
        function global:Import-Module {
            param([Parameter(Position = 0)][string]$Name, [switch]$Force, [switch]$Global)
        }
        function global:Get-AutoUpgradeConfigText {
            param([string]$DshCommand, [string]$Profile, [string]$DshHome, [int]$TimeoutMs)
            return "- id: alpha-entry`n  name: alpha-plugin`n"
        }
        function global:Get-AutoUpgradeConfig {
            param([string]$DshHome)
            return [pscustomobject]@{ rollout = [pscustomobject]@{ batchSize = 1 } }
        }
        function global:Resolve-AutoUpgradeHostDescriptor {
            param([string]$DshHome, [string]$DshCommand, [string]$PnpmCommand)
            return $global:NextResolvedDescriptor
        }
        function global:Resolve-SwitchHostDescriptor {
            param([string]$DshHome, [string]$DshCommand, $HostDescriptor)
            return $global:NextResolvedDescriptor
        }
        function global:New-AutoUpgradeWebHostAdapter {
            param(
                [string]$DshCommand, [string]$DshHome, [string]$Profile, [string]$ProfilePath,
                [string]$ConfigText, [string[]]$Bundles, [int]$TimeoutSeconds
            )
            $marker = $global:NextMarkerPath
            Add-Content -LiteralPath $marker -Encoding utf8 -Value 'Copy'
            $commit = {
                param($Context)
                Add-Content -LiteralPath $marker -Encoding utf8 -Value 'CommitEnabledSet'
                return [pscustomobject]@{ ok = $true; disabledEntryIds = @() }
            }.GetNewClosure()
            $stop = {
                param($Context)
                Add-Content -LiteralPath $marker -Encoding utf8 -Value 'Stop'
                return [pscustomobject]@{ ok = $true; pid = 4242 }
            }.GetNewClosure()
            $start = {
                param($Context)
                Add-Content -LiteralPath $marker -Encoding utf8 -Value 'Start'
                return [pscustomobject]@{ ok = $true; pid = 4242; port = 39124 }
            }.GetNewClosure()
            $probe = {
                param($Context)
                Add-Content -LiteralPath $marker -Encoding utf8 -Value 'Probe'
                $enabled = @($Context.enabledBundles)
                return [pscustomobject]@{
                    ok = $true; failedBundles = @(); entryCount = $enabled.Count; activeCount = $enabled.Count; error = ''
                }
            }.GetNewClosure()
            $rollback = {
                param($Context)
                Add-Content -LiteralPath $marker -Encoding utf8 -Value 'Rollback'
                return [pscustomobject]@{ ok = $true }
            }.GetNewClosure()
            $concurrent = {
                param($Context)
                return [pscustomobject]@{ detected = $false; foreign = $false; ownedByRollout = $false }
            }.GetNewClosure()
            $final = {
                param($Context)
                return [pscustomobject]@{
                    processId = 4242; port = 39124
                    rpc = [pscustomobject]@{ ok = $true; entryCount = 1; activeCount = 1; entries = @() }
                }
            }.GetNewClosure()
            return [pscustomobject]@{
                CommitEnabledSet = $commit; StopHost = $stop; StartHost = $start; ProbeHost = $probe
                RollbackCore = $rollback; DetectConcurrentHost = $concurrent; FinalHostEvidence = $final
            }
        }

        function Invoke-NextSupervisorCase {
            param(
                [string]$Name, [string]$JobTxn, [string]$JobProfile, $Fixture,
                [string]$ProfilePath, [string]$DshCommand, $ResolvedDescriptor,
                [string]$FixtureProfile, [string]$CandidatePackageRoot, [string]$FixtureHome
            )
            $queue = Join-Path $tmp "$Name-queue"
            $global:NextMarkerPath = Join-Path $tmp "$Name-side-effects.log"
            $global:NextResolvedDescriptor = $ResolvedDescriptor
            $script:QueueRoot = $queue
            $script:TxnId = $JobTxn
            $script:Profile = $JobProfile
            $script:DshHome = if ($null -ne $Fixture) { $Fixture.Home } else { $FixtureHome }
            $script:DshCommand = $DshCommand
            $script:CandidatePackageRoot = $CandidatePackageRoot
            $script:FixtureProfile = $FixtureProfile
            $script:TransactionRecordPath = if ($null -ne $Fixture) { [string]$Fixture.Record.recordPath } else { $null }
            $script:ProfilePath = $ProfilePath
            $script:TimeoutSeconds = 5
            $script:Kind = 'live'
            $script:FixtureMode = $null
            $script:Once = $true
            $script:WorkerId = 'n81-worker'
            Invoke-SupervisorWorker -SingleStep
            $jobPath = Join-Path $queue "queue\$JobTxn\job.json"
            $job = Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json
            $markers = if (Test-Path -LiteralPath $global:NextMarkerPath) {
                @(Get-Content -LiteralPath $global:NextMarkerPath | Where-Object { $_.Trim() })
            } else { @() }
            return [pscustomobject]@{ Job = $job; Markers = $markers; MarkerPath = $global:NextMarkerPath }
        }

        $bypassFixture = Join-Path $tmp 'bypass-fixture-profile'
        $bypassCandidate = Join-Path $tmp 'bypass-candidate'
        $bypassHome = Join-Path $tmp 'bypass-home'
        New-NextProfile -Path $bypassFixture
        New-Item -ItemType Directory -Force -Path $bypassCandidate, $bypassHome | Out-Null
        Set-Content -LiteralPath (Join-Path $bypassCandidate 'package.json') -Encoding utf8 -Value '{"version":"2.0.0"}'
        $bypass = Invoke-NextSupervisorCase -Name 'N81-BYPASS' -JobTxn 'N81-BYPASS' -JobProfile 'web' -Fixture $null `
            -ProfilePath $null -DshCommand 'C:\fixture\promotion\dsh.cmd' -ResolvedDescriptor $null `
            -FixtureProfile $bypassFixture -CandidatePackageRoot $bypassCandidate -FixtureHome $bypassHome
        Assert-NextPermanentJob -Job $bypass.Job -Label 'live Supervisor without a transaction record must permanently reject fixture/candidate bypass'
        Assert-Equal 0 @($bypass.Markers).Count 'fixture/candidate bypass refusal occurs before Copy/CommitEnabledSet/Stop/Start'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $bypassHome 'profiles\web\copy-sentinel.txt'))) `
            'fixture refusal never copies FixtureProfile into the live profile'

        $txnFixture = New-NextPromotedCore -Name 'N81-RECORD-TXN'
        $txnProfile = Join-Path $tmp 'record-txn-profile'
        New-NextProfile -Path $txnProfile
        $txnMismatch = Invoke-NextSupervisorCase -Name 'N81-TXN-MISMATCH' -JobTxn 'N81-DIFFERENT-JOB-TXN' -JobProfile 'web' `
            -Fixture $txnFixture -ProfilePath $txnProfile -DshCommand ([string]$txnFixture.PromotionDescriptor.executable) `
            -ResolvedDescriptor $txnFixture.PromotionDescriptor -FixtureProfile $null -CandidatePackageRoot $null -FixtureHome $null
        Assert-NextPermanentJob -Job $txnMismatch.Job -Label 'record.txnId != job.txnId must be a permanent refusal'
        Assert-Equal 0 @($txnMismatch.Markers).Count 'txn mismatch is rejected before any adapter or activation side effect'

        $profileFixture = New-NextPromotedCore -Name 'N81-RECORD-PROFILE'
        $profilePath = Join-Path $tmp 'record-profile-input'
        New-NextProfile -Path $profilePath
        $profileMismatch = Invoke-NextSupervisorCase -Name 'N81-PROFILE-MISMATCH' -JobTxn 'N81-RECORD-PROFILE' -JobProfile 'other-profile' `
            -Fixture $profileFixture -ProfilePath $profilePath -DshCommand ([string]$profileFixture.PromotionDescriptor.executable) `
            -ResolvedDescriptor $profileFixture.PromotionDescriptor -FixtureProfile $null -CandidatePackageRoot $null -FixtureHome $null
        Assert-NextPermanentJob -Job $profileMismatch.Job -Label 'record.profile != job.profile must be a permanent refusal'
        Assert-Equal 0 @($profileMismatch.Markers).Count 'profile mismatch is rejected before any adapter or activation side effect'

        $hostFixture = New-NextPromotedCore -Name 'N81-HOST-MISMATCH'
        $hostProfile = Join-Path $tmp 'host-mismatch-profile'
        New-NextProfile -Path $hostProfile
        $ambientDescriptor = Copy-NextDescriptor -Descriptor $hostFixture.PromotionDescriptor -Overrides @{
            executable = 'C:\ambient\other\dsh.cmd'; version = '9.9.9'; packageRoot = 'C:\ambient\other\package'
            packageJson = 'C:\ambient\other\package\package.json'; source = 'ambient-other'
        }
        $hostMismatch = Invoke-NextSupervisorCase -Name 'N81-HOST-MISMATCH-CASE' -JobTxn 'N81-HOST-MISMATCH' -JobProfile 'web' `
            -Fixture $hostFixture -ProfilePath $hostProfile -DshCommand 'C:\ambient\other\dsh.cmd' `
            -ResolvedDescriptor $ambientDescriptor -FixtureProfile $null -CandidatePackageRoot $null -FixtureHome $null
        Assert-NextPermanentJob -Job $hostMismatch.Job -Label 'worker ambient Host identity must match promotionHostIdentity'
        Assert-Equal 0 @($hostMismatch.Markers).Count 'Host mismatch is rejected before Copy/CommitEnabledSet/Stop/Start'
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL core-activation-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS core-activation-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
