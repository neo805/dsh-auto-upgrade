# Postcheck attestation and Commit health-gate tests.
# Run: pwsh -File test/ps/Evidence.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$evidenceModule = Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'

Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force
Import-Module $evidenceModule -Force

function New-Scenario {
    param([string]$Name, [string]$CandidateVersion)
    $base = Join-Path $tmp $Name
    $homeDir = Join-Path $base 'home'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $base 'candidate'
    New-Item -ItemType Directory -Force -Path $live, (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value ('{"name":"demo","dependencies":{"demo-plugin":"' + $CandidateVersion + '"}}') -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\demo-plugin\package.json') -Value ('{"name":"demo-plugin","version":"' + $CandidateVersion + '"}') -Encoding utf8
    return [pscustomobject]@{ base = $base; home = $homeDir; live = $live; candidate = $candidate; version = $CandidateVersion }
}

function Invoke-VerifyScenario {
    param($Scenario)
    $run = Invoke-Script @($verifyScript, '-DshHome', $Scenario.home, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', $Scenario.version, '-SkipInstall', '-CandidatePath', $Scenario.candidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $json = $run.json | ConvertFrom-Json
    if ($run.code -ne 0) { throw "scenario verify failed: $($run.text)" }
    return $json
}

function Get-ScenarioRecord {
    param($Scenario, [string]$TxnId)
    return Read-TransactionRecord -Path (Join-Path $Scenario.home "auto-upgrade\tx\$TxnId.json")
}

function Save-ScenarioRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Update-ScenarioAttestationDocument {
    param($Record, $Reference, $Document)
    Write-TextAtomic -Path $Reference.path -Text ((ConvertTo-CanonicalJson -Value $Document) + "`n")
    $updated = [ordered]@{}
    foreach ($key in $Reference.Keys) { $updated[$key] = $Reference[$key] }
    $updated['sha256'] = Get-FileHashHex -Path $Reference.path
    $Record.attestations = @($updated)
    Save-ScenarioRecord -Record $Record
    return $Record
}

function Update-ScenarioRawAndAttestation {
    param($Record, $Reference, $Document, $RawDocument)
    Write-TextAtomic -Path $Document.rawEvidencePath -Text ((ConvertTo-CanonicalJson -Value $RawDocument) + "`n")
    $Document['rawEvidenceHash'] = Get-FileHashHex -Path $Document.rawEvidencePath
    return (Update-ScenarioAttestationDocument -Record $Record -Reference $Reference -Document $Document)
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-evidence-' + [guid]::NewGuid().ToString('n'))
$savedNoMarker = $env:FAKE_BOOT_NO_MARKER
try {
    # ------------------------------------------------------------ writer rejects non-boolean gate results before writing
    $writerBase = Join-Path $tmp 'writer-contract'
    $writerHome = Join-Path $writerBase 'home'
    $writerLive = Join-Path $writerHome 'profiles\demo'
    $writerCandidate = Join-Path $writerHome 'auto-upgrade\shadow\writer\home\profiles\demo'
    New-Item -ItemType Directory -Force -Path $writerLive, $writerCandidate | Out-Null
    Set-Content -LiteralPath (Join-Path $writerLive 'package.json') -Value '{"name":"demo"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $writerCandidate 'package.json') -Value '{"name":"demo","v":2}' -Encoding utf8
    $writerRecord = New-AutoUpgradeTransaction -DataDir (Join-Path $writerHome 'auto-upgrade') -Profile demo `
        -LivePath $writerLive -CandidatePath $writerCandidate -Now '2026-10-26T12:00:00+08:00' -TxnId 'writer'
    foreach ($badValue in @('false', '0', 0, 1)) {
        $badGate = [pscustomobject]@{
            gate = 'start'; ok = $badValue; exitCode = 0; timedOut = $false; warnings = 0
            note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $false
            durationMs = 1; error = $null; hostExecutable = 'C:\fixture\dsh.cmd'
        }
        $errorText = $null
        try {
            $null = Write-AutoUpgradePostcheckAttestation -Record $writerRecord -DshHome $writerHome `
                -Gate $badGate -HostVersion '0.2.1-rc.2' -HostSource 'test'
        } catch { $errorText = $_.Exception.Message }
        Assert-True ($null -ne $errorText) "attestation-writer: non-boolean ok '$badValue' is rejected"
    }
    $writerAttestations = Join-Path $writerHome 'auto-upgrade\attestations'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath $writerAttestations -Recurse -File -ErrorAction SilentlyContinue).Count 'attestation-writer: rejected results leave no evidence files'

    # ------------------------------------------------------------ missing health evidence blocks Commit
    $missing = New-Scenario -Name 'missing' -CandidateVersion '1.1.0'
    $mj = Invoke-VerifyScenario -Scenario $missing
    $missingConfirm = Invoke-Script @($switchScript, '-DshHome', $missing.home, '-TxnId', $mj.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $missingConfirm.code 'evidence: candidate promotion succeeds before health gate'
    $missingCommit = Invoke-Script @($switchScript, '-DshHome', $missing.home, '-TxnId', $mj.txnId, '-Commit')
    Assert-Equal 2 $missingCommit.code 'evidence: Commit without Postcheck is refused'
    $missingCommitJson = $missingCommit.json | ConvertFrom-Json
    Assert-Equal 'postcheck-required' $missingCommitJson.status 'evidence: missing Postcheck is mapped to a structured status'
    Assert-Match ([string]$missingCommitJson.next) 'Invoke-AutoUpgradeSwitch\.ps1.*-Postcheck' 'evidence: missing Postcheck next command offers standalone Postcheck'
    Assert-True ([string]$missingCommitJson.next -notmatch 'Restore-AutoUpgrade') 'evidence: missing Postcheck does not steer the user into rollback'
    Assert-Match $missingCommit.text 'postcheck|health|attestation' 'evidence: missing health evidence is named'
    $missingRecord = Get-ScenarioRecord -Scenario $missing -TxnId $mj.txnId
    Assert-Equal 'promoted' $missingRecord.phase 'evidence: refused Commit leaves the transaction promoted'
    Assert-Equal 0 @($missingRecord.attestations).Count 'evidence: refused Commit records no attestation'
    Assert-Match (Get-Content -LiteralPath (Join-Path $missing.live 'package.json') -Raw) '1\.1\.0' 'evidence: production remains on the promoted candidate'

    # ------------------------------------------------------------ standalone Postcheck creates a bound attestation
    $pass = New-Scenario -Name 'pass' -CandidateVersion '1.1.0'
    $pj = Invoke-VerifyScenario -Scenario $pass
    $passConfirm = Invoke-Script @($switchScript, '-DshHome', $pass.home, '-TxnId', $pj.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $passConfirm.code 'evidence: pass scenario promotion succeeds'
    $post = Invoke-Script @($switchScript, '-DshHome', $pass.home, '-TxnId', $pj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $post.code 'evidence: standalone Postcheck passes'
    $postj = $post.json | ConvertFrom-Json
    Assert-True ([bool]$postj.postcheck.ok) 'evidence: Postcheck result is returned'
    $passRecord = Get-ScenarioRecord -Scenario $pass -TxnId $pj.txnId
    Assert-Equal 'promoted' $passRecord.phase 'evidence: successful Postcheck does not auto-commit'
    Assert-Equal 1 @($passRecord.attestations).Count 'evidence: successful Postcheck records one attestation'
    $att = @($passRecord.attestations)[0]
    Assert-Equal 'postcheck' $att.type 'evidence: attestation type is postcheck'
    Assert-Equal 'passed' $att.status 'evidence: attestation status is passed'
    Assert-Equal 'live-candidate' $att.scene 'evidence: attestation scene is live-candidate'
    Assert-Equal 'boot-web-v1' $att.suiteId 'evidence: attestation suite is boot-web-v1'
    Assert-True (Test-Path -LiteralPath $att.path) 'evidence: attestation file exists'
    Assert-Equal (Get-FileHashHex -Path $att.path) $att.sha256 'evidence: attestation hash matches the file'
    $attDoc = Get-JsonFile -Path $att.path
    Assert-Equal 4 ([int]$attDoc.probeSuite.version) 'evidence: attestation uses the current host-RPC probe suite version'
    Assert-Equal 'passed' ([string]$attDoc.result.hostProbeStatus) 'evidence: attestation binds the host RPC probe'
    Assert-Equal $pj.txnId ([string]$attDoc.txnId) 'evidence: attestation is bound to the transaction'
    Assert-Equal 'demo' ([string]$attDoc.profile) 'evidence: attestation is bound to the profile'
    Assert-Equal 'live-candidate' ([string]$attDoc.scene) 'evidence: attestation document scene matches'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$attDoc.hostDescriptor.executable)) 'evidence: host executable is recorded'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$attDoc.artifactIdentity.liveOwnership)) 'evidence: live ownership is recorded'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$attDoc.rawEvidencePath)) 'evidence: raw evidence path is recorded'
    Assert-Equal (Get-FileHashHex -Path $attDoc.rawEvidencePath) ([string]$attDoc.rawEvidenceHash) 'evidence: raw evidence hash matches'

    $passCommit = Invoke-Script @($switchScript, '-DshHome', $pass.home, '-TxnId', $pj.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 0 $passCommit.code 'evidence: Commit succeeds with a passed attestation'
    $passRecord = Get-ScenarioRecord -Scenario $pass -TxnId $pj.txnId
    Assert-Equal 'committed' $passRecord.phase 'evidence: transaction is committed after health evidence'

    # ------------------------------------------------------------ semantic scene mismatch and tampering both block
    $semantic = New-Scenario -Name 'semantic' -CandidateVersion '1.1.0'
    $sj = Invoke-VerifyScenario -Scenario $semantic
    $null = Invoke-Script @($switchScript, '-DshHome', $semantic.home, '-TxnId', $sj.txnId, '-Confirm', '-DshCommand', $stub)
    $null = Invoke-Script @($switchScript, '-DshHome', $semantic.home, '-TxnId', $sj.txnId, '-Postcheck', '-DshCommand', $stub)
    $semanticRecord = Get-ScenarioRecord -Scenario $semantic -TxnId $sj.txnId
    $semanticRef = @($semanticRecord.attestations)[0]
    $semanticDoc = Get-JsonFile -Path $semanticRef.path
    $semanticDoc['scene'] = 'shadow-base'
    Write-TextAtomic -Path $semanticRef.path -Text ((ConvertTo-CanonicalJson -Value $semanticDoc) + "`n")
    $newHash = Get-FileHashHex -Path $semanticRef.path
    $semanticRecord.attestations = @([ordered]@{
            type = 'postcheck'; path = $semanticRef.path; sha256 = $newHash
            suiteId = 'boot-web-v1'; status = 'passed'; scene = 'live-candidate'; createdAt = $semanticRef.createdAt
        })
    Save-ScenarioRecord -Record $semanticRecord
    $badSceneCommit = Invoke-Script @($switchScript, '-DshHome', $semantic.home, '-TxnId', $sj.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 2 $badSceneCommit.code 'evidence: wrong scene blocks Commit even with a matching new hash'
    Assert-Match $badSceneCommit.text 'scene|live-candidate' 'evidence: scene mismatch is named'
    Assert-Equal 'promoted' (Get-ScenarioRecord -Scenario $semantic -TxnId $sj.txnId).phase 'evidence: wrong scene leaves the transaction promoted'

    Add-Content -LiteralPath $semanticRef.path -Value ' ' -Encoding utf8
    $tamperCommit = Invoke-Script @($switchScript, '-DshHome', $semantic.home, '-TxnId', $sj.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 2 $tamperCommit.code 'evidence: tampered attestation blocks Commit'
    Assert-Match $tamperCommit.text 'hash|attestation' 'evidence: attestation tampering is named'

    $freshPost = Invoke-Script @($switchScript, '-DshHome', $semantic.home, '-TxnId', $sj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshPost.code 'evidence: a fresh standalone Postcheck recovers from stale evidence'
    $semanticCommit = Invoke-Script @($switchScript, '-DshHome', $semantic.home, '-TxnId', $sj.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 0 $semanticCommit.code 'evidence: newest valid attestation permits Commit'

    # ------------------------------------------------------------ attestation booleans and raw evidence are not decorative
    $contractScenario = New-Scenario -Name 'contract' -CandidateVersion '1.1.0'
    $cj = Invoke-VerifyScenario -Scenario $contractScenario
    $null = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Confirm', '-DshCommand', $stub)
    $null = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $contractDoc['result']['gateOk'] = 'false'
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $stringHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $stringHealth.ok) 'evidence-contract: string gateOk is not a passed health gate'
    Assert-Match ($stringHealth.problems -join ';') 'Boolean|bool|gateOk' 'evidence-contract: non-boolean gateOk is named'

    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-contract: fresh Postcheck restores valid evidence'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $rawDoc = Get-JsonFile -Path $contractDoc.rawEvidencePath
    $rawDoc['gate']['ok'] = $false
    Write-TextAtomic -Path $contractDoc.rawEvidencePath -Text ((ConvertTo-CanonicalJson -Value $rawDoc) + "`n")
    $contractDoc['rawEvidenceHash'] = Get-FileHashHex -Path $contractDoc.rawEvidencePath
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $rawGateHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $rawGateHealth.ok) 'evidence-contract: contradictory raw gate result is refused'
    Assert-Match ($rawGateHealth.problems -join ';') 'raw|gate' 'evidence-contract: raw gate mismatch is named'

    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-contract: second fresh Postcheck succeeds'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $rawDoc = Get-JsonFile -Path $contractDoc.rawEvidencePath
    $rawDoc['txnId'] = 'other-transaction'
    Write-TextAtomic -Path $contractDoc.rawEvidencePath -Text ((ConvertTo-CanonicalJson -Value $rawDoc) + "`n")
    $contractDoc['rawEvidenceHash'] = Get-FileHashHex -Path $contractDoc.rawEvidencePath
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $rawIdentityHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $rawIdentityHealth.ok) 'evidence-contract: cross-transaction raw evidence is refused'
    Assert-Match ($rawIdentityHealth.problems -join ';') 'raw|txnId' 'evidence-contract: raw identity mismatch is named'

    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-contract: third fresh Postcheck succeeds'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $rawDoc = Get-JsonFile -Path $contractDoc.rawEvidencePath
    $rawDoc['scene'] = 'other-scene'
    $rawDoc['hostDescriptor']['version'] = '0.0.0-mismatch'
    Write-TextAtomic -Path $contractDoc.rawEvidencePath -Text ((ConvertTo-CanonicalJson -Value $rawDoc) + "`n")
    $contractDoc['rawEvidenceHash'] = Get-FileHashHex -Path $contractDoc.rawEvidencePath
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $rawScopeHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $rawScopeHealth.ok) 'evidence-contract: raw scene/host mismatch is refused'
    Assert-Match ($rawScopeHealth.problems -join ';') 'raw.*scene|raw.*host' 'evidence-contract: raw scope mismatch is named'

    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-contract: fourth fresh Postcheck succeeds'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    Write-TextAtomic -Path $contractDoc.rawEvidencePath -Text "not-json`n"
    $contractDoc['rawEvidenceHash'] = Get-FileHashHex -Path $contractDoc.rawEvidencePath
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $rawParseHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $rawParseHealth.ok) 'evidence-contract: unparsable raw evidence is refused'
    Assert-Match ($rawParseHealth.problems -join ';') 'raw|unreadable' 'evidence-contract: unreadable raw evidence is named'

    # ------------------------------------------------------------ coherent re-hash cannot rewrite the probe plan
    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-plan: fresh Postcheck before plan tamper succeeds'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $rawDoc = Get-JsonFile -Path $contractDoc.rawEvidencePath
    $rawDoc['hostDescriptor']['executable'] = 'C:\tampered\dsh.cmd'
    $contractDoc['hostDescriptor']['executable'] = 'C:\tampered\dsh.cmd'
    $contractRecord = Update-ScenarioRawAndAttestation -Record $contractRecord -Reference $contractRef -Document $contractDoc -RawDocument $rawDoc
    $planHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $planHealth.ok) 'evidence-plan: changed host executable invalidates the plan hash'
    Assert-Match ($planHealth.problems -join ';') 'planHash|plan' 'evidence-plan: plan mismatch is named'

    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-suite: fresh Postcheck before suite tamper succeeds'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $contractDoc['probeSuite']['version'] = 99
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $suiteHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $suiteHealth.ok) 'evidence-suite: an unknown suite version is refused'
    Assert-Match ($suiteHealth.problems -join ';') 'suite.*version|version' 'evidence-suite: version mismatch is named'

    # rc.5 and earlier produced v2 evidence. It must fail closed and force a fresh Postcheck,
    # not be accepted because its plan shape was otherwise valid.
    $contractDoc['probeSuite']['version'] = 2
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $oldSuiteHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $oldSuiteHealth.ok) 'evidence-suite: old v2 evidence is refused'
    Assert-Match ($oldSuiteHealth.problems -join ';') 'suite.*version|version' 'evidence-suite: v2 mismatch is named'

    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-livepath: fresh Postcheck before path tamper succeeds'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $rawDoc = Get-JsonFile -Path $contractDoc.rawEvidencePath
    $copiedLive = Join-Path $contractScenario.base 'same-content-live'
    Copy-Item -LiteralPath $contractScenario.live -Destination $copiedLive -Recurse
    $rawDoc['artifactIdentity']['livePath'] = $copiedLive
    $contractDoc['artifactIdentity']['livePath'] = $copiedLive
    $contractRecord = Update-ScenarioRawAndAttestation -Record $contractRecord -Reference $contractRef -Document $contractDoc -RawDocument $rawDoc
    $livePathHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord
    Assert-True (-not $livePathHealth.ok) 'evidence-livepath: same-content evidence from another directory is refused'
    Assert-Match ($livePathHealth.problems -join ';') 'livePath|live path' 'evidence-livepath: path mismatch is named'

    $freshContract = Invoke-Script @($switchScript, '-DshHome', $contractScenario.home, '-TxnId', $cj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $freshContract.code 'evidence-shape: fresh Postcheck before shape tamper succeeds'
    $contractRecord = Get-ScenarioRecord -Scenario $contractScenario -TxnId $cj.txnId
    $contractRef = @($contractRecord.attestations)[-1]
    $contractDoc = Get-JsonFile -Path $contractRef.path
    $null = $contractDoc.Remove('result')
    $contractRecord = Update-ScenarioAttestationDocument -Record $contractRecord -Reference $contractRef -Document $contractDoc
    $shapeHealth = $null
    $shapeError = $null
    try { $shapeHealth = Test-AutoUpgradePostcheckEvidence -Record $contractRecord } catch { $shapeError = $_.Exception.Message }
    Assert-Equal $null $shapeError 'evidence-shape: a missing result section returns problems instead of throwing'
    if ($null -ne $shapeHealth) {
        Assert-True (-not $shapeHealth.ok) 'evidence-shape: a missing result section is not passed'
        Assert-Match ($shapeHealth.problems -join ';') 'result' 'evidence-shape: the missing section is named'
    }

    # ------------------------------------------------------------ failed Postcheck persists failure and rolls back
    $failed = New-Scenario -Name 'failed' -CandidateVersion '1.1.0'
    $fj = Invoke-VerifyScenario -Scenario $failed
    $env:FAKE_BOOT_NO_MARKER = '1'
    $failedPost = Invoke-Script @($switchScript, '-DshHome', $failed.home, '-TxnId', $fj.txnId, '-Confirm', '-Postcheck', '-DshCommand', $stub)
    Remove-Item Env:FAKE_BOOT_NO_MARKER -ErrorAction SilentlyContinue
    Assert-Equal 2 $failedPost.code 'evidence: failed Postcheck returns failure'
    $failedRecord = Get-ScenarioRecord -Scenario $failed -TxnId $fj.txnId
    Assert-Equal 'rolled-back' $failedRecord.phase 'evidence: failed Postcheck rolls back'
    Assert-Equal 2 @($failedRecord.attestations).Count 'evidence: failed Postcheck records candidate and restored-base evidence'
    $failedCandidateRef = @($failedRecord.attestations | Where-Object { [string]$_.scene -eq 'live-candidate' })
    $failedBaseRef = @($failedRecord.attestations | Where-Object { [string]$_.scene -eq 'live-base' })
    Assert-Equal 1 $failedCandidateRef.Count 'evidence: failed candidate attestation is retained'
    Assert-Equal 'failed' ([string]$failedCandidateRef[0].status) 'evidence: failed candidate attestation status is failed'
    Assert-Equal 1 $failedBaseRef.Count 'evidence: restored base is probed separately'
    Assert-Equal 'failed' ([string]$failedBaseRef[0].status) 'evidence: base health failure is explicit'
    Assert-Match (Get-Content -LiteralPath (Join-Path $failed.live 'package.json') -Raw) '1\.0\.0' 'evidence: failed Postcheck restores the old live version'

    # ------------------------------------------------------------ v4 promoted records can attach new health evidence
    $legacy = New-Scenario -Name 'legacy' -CandidateVersion '1.1.0'
    $lj = Invoke-VerifyScenario -Scenario $legacy
    $null = Invoke-Script @($switchScript, '-DshHome', $legacy.home, '-TxnId', $lj.txnId, '-Confirm', '-DshCommand', $stub)
    $legacyRecord = Get-ScenarioRecord -Scenario $legacy -TxnId $lj.txnId
    $legacyRecord.schemaVersion = 4
    $legacyRecord.attestations = @()
    Save-ScenarioRecord -Record $legacyRecord
    $legacyPost = Invoke-Script @($switchScript, '-DshHome', $legacy.home, '-TxnId', $lj.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $legacyPost.code 'evidence: v4 promoted transaction can run standalone Postcheck'
    $legacyCommit = Invoke-Script @($switchScript, '-DshHome', $legacy.home, '-TxnId', $lj.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 0 $legacyCommit.code 'evidence: v4 promoted transaction can commit after health evidence'
    Assert-Equal 'committed' (Get-ScenarioRecord -Scenario $legacy -TxnId $lj.txnId).phase 'evidence: v4 transaction reaches committed without schema rewrite'
} finally {
    if ($null -eq $savedNoMarker) { Remove-Item Env:FAKE_BOOT_NO_MARKER -ErrorAction SilentlyContinue } else { $env:FAKE_BOOT_NO_MARKER = $savedNoMarker }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL evidence: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS evidence: $($script:Assertions) assertions" -ForegroundColor Green
exit 0