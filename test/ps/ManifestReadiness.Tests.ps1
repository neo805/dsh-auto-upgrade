# Transaction manifest completion and readiness integration regressions.
# Run: pwsh -File test/ps/ManifestReadiness.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-manifest-ready-' + [guid]::NewGuid().ToString('n'))
$driftStub = $null

function New-ManifestScenario {
    param([Parameter(Mandatory = $true)][string]$Name)
    $base = Join-Path $tmp $Name
    $homeDir = Join-Path $base 'home'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $base 'candidate'
    New-Item -ItemType Directory -Force -Path $live, (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8
    return [pscustomobject]@{ Base = $base; Home = $homeDir; Live = $live; Candidate = $candidate }
}

function Convert-JsonSafe {
    param([string]$Text)
    try { return ($Text | ConvertFrom-Json) } catch { return $null }
}

function Invoke-ManifestVerify {
    param($Scenario)
    $run = Invoke-Script @($verifyScript, '-DshHome', $Scenario.home, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $Scenario.candidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $json = Convert-JsonSafe $run.json
    if ($run.code -ne 0) { throw "scenario verify failed: $($run.text)" }
    return $json
}

function Get-ManifestRecord {
    param($Scenario, [string]$TxnId)
    return (Read-TransactionRecord -Path (Join-Path $Scenario.home "auto-upgrade\tx\$TxnId.json"))
}

function Save-ManifestRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Invoke-ManifestPromote {
    param($Scenario, [string]$TxnId)
    $run = Invoke-Script @($switchScript, '-DshHome', $Scenario.home, '-TxnId', $TxnId, '-Confirm')
    if ($run.code -ne 0) { throw "scenario promotion failed: $($run.text)" }
}

function Get-EntryText {
    param($Scenario)
    $path = Join-Path $Scenario.home 'AUTO-UPGRADE-START-HERE.md'
    return $(if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw } else { '' })
}

try {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    # A fake host that changes live ownership after the probe starts but before attestation identity is read.
    $driftScript = Join-Path $tmp 'fake-dsh-drift.ps1'
    $driftStub = Join-Path $tmp 'fake-dsh-drift.cmd'
    $fakeSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\fixtures\fake-dsh.ps1') -Raw
    $driftInsert = @'
if ($Rest -contains '--port') {
    $liveManifest = Join-Path $env:DSH_HOME 'profiles\demo\package.json'
    if (Test-Path -LiteralPath $liveManifest) {
        Set-Content -LiteralPath $liveManifest -Value '{"name":"demo","dependencies":{"demo-plugin":"9.9.9"}}' -Encoding utf8
    }
'@
    $driftSource = $fakeSource.Replace("if (`$Rest -contains '--port') {", $driftInsert)
    if ($driftSource -eq $fakeSource) { throw 'could not create drift fixture' }
    Set-Content -LiteralPath $driftScript -Value $driftSource -Encoding utf8
    # The drift launcher must itself belong to an installation: R12.3 refuses an explicit
    # host command without an owning package.json instead of falling back to ambient.
    $driftHost = Join-Path $tmp 'fake-host-drift'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\fixtures\fake-host') -Destination $driftHost -Recurse
    $driftStub = Join-Path $driftHost 'bin\dsh-drift.cmd'
    $driftCmd = @"
@echo off
pwsh -NoProfile -File "$driftScript" %*
"@
    Set-Content -LiteralPath $driftStub -Value $driftCmd -Encoding ascii

    # Future schema must be rejected independently by Postcheck with zero new business effects.
    $futurePost = New-ManifestScenario -Name 'future-postcheck'
    $futurePostVerify = Invoke-ManifestVerify -Scenario $futurePost
    Invoke-ManifestPromote -Scenario $futurePost -TxnId $futurePostVerify.txnId
    $futurePostRecord = Get-ManifestRecord -Scenario $futurePost -TxnId $futurePostVerify.txnId
    $futurePostRecord.schemaVersion = 6
    Save-ManifestRecord -Record $futurePostRecord
    $futurePostBefore = Get-Content -LiteralPath $futurePostRecord.recordPath -Raw
    $futurePostEntryBefore = Get-EntryText -Scenario $futurePost
    $futurePostAttestBefore = @(Get-ChildItem -LiteralPath (Join-Path $futurePost.home 'auto-upgrade\attestations') -Recurse -File -ErrorAction SilentlyContinue).Count
    $futurePostRun = Invoke-Script @($switchScript, '-DshHome', $futurePost.home, '-TxnId', $futurePostVerify.txnId, '-Postcheck', '-DshCommand', $stub)
    $futurePostJson = Convert-JsonSafe $futurePostRun.json
    Assert-True ($futurePostRun.code -ne 0) 'future-schema/Postcheck: unsupported record is rejected'
    Assert-Equal $false ([bool]$futurePostJson.ok) 'future-schema/Postcheck: result is not ok'
    Assert-Equal 'SCHEMA_UNSUPPORTED' ([string]$futurePostJson.reasonCode) 'future-schema/Postcheck: structured reason is exposed'
    Assert-Equal $futurePostBefore (Get-Content -LiteralPath $futurePostRecord.recordPath -Raw) 'future-schema/Postcheck: transaction bytes are unchanged'
    Assert-Equal $futurePostEntryBefore (Get-EntryText -Scenario $futurePost) 'future-schema/Postcheck: generic catch does not rewrite entry'
    Assert-Equal $futurePostAttestBefore @(Get-ChildItem -LiteralPath (Join-Path $futurePost.home 'auto-upgrade\attestations') -Recurse -File -ErrorAction SilentlyContinue).Count 'future-schema/Postcheck: no new evidence is written'

    # Direct Commit needs its own schema gate even when a previously valid attestation exists.
    $futureCommit = New-ManifestScenario -Name 'future-commit'
    $futureCommitVerify = Invoke-ManifestVerify -Scenario $futureCommit
    Invoke-ManifestPromote -Scenario $futureCommit -TxnId $futureCommitVerify.txnId
    $null = Invoke-Script @($switchScript, '-DshHome', $futureCommit.home, '-TxnId', $futureCommitVerify.txnId, '-Postcheck', '-DshCommand', $stub)
    $futureCommitRecord = Get-ManifestRecord -Scenario $futureCommit -TxnId $futureCommitVerify.txnId
    $futureCommitRecord.schemaVersion = 6
    Save-ManifestRecord -Record $futureCommitRecord
    $futureCommitBefore = Get-Content -LiteralPath $futureCommitRecord.recordPath -Raw
    $futureCommitEntryBefore = Get-EntryText -Scenario $futureCommit
    $futureCommitRun = Invoke-Script @($switchScript, '-DshHome', $futureCommit.home, '-TxnId', $futureCommitVerify.txnId, '-Commit')
    $futureCommitJson = Convert-JsonSafe $futureCommitRun.json
    Assert-True ($futureCommitRun.code -ne 0) 'future-schema/Commit: direct Commit independently rejects future schema'
    Assert-Equal $false ([bool]$futureCommitJson.ok) 'future-schema/Commit: result is not ok'
    Assert-Equal 'SCHEMA_UNSUPPORTED' ([string]$futureCommitJson.reasonCode) 'future-schema/Commit: structured reason is exposed'
    Assert-Equal $futureCommitBefore (Get-Content -LiteralPath $futureCommitRecord.recordPath -Raw) 'future-schema/Commit: valid old evidence does not authorize unknown schema writes'
    Assert-Equal $futureCommitEntryBefore (Get-EntryText -Scenario $futureCommit) 'future-schema/Commit: entry is not overwritten'

    foreach ($mode in @('standalone', 'confirm')) {
        $drift = New-ManifestScenario -Name "candidate-drift-$mode"
        $driftVerify = Invoke-ManifestVerify -Scenario $drift
        if ($mode -eq 'standalone') {
            Invoke-ManifestPromote -Scenario $drift -TxnId $driftVerify.txnId
            $run = Invoke-Script @($switchScript, '-DshHome', $drift.home, '-TxnId', $driftVerify.txnId, '-Postcheck', '-DshCommand', $driftStub)
        } else {
            $run = Invoke-Script @($switchScript, '-DshHome', $drift.home, '-TxnId', $driftVerify.txnId, '-Confirm', '-Postcheck', '-DshCommand', $driftStub)
        }
        $json = Convert-JsonSafe $run.json
        Assert-True ($run.code -ne 0) "candidate-drift/$mode`: Gate=true with invalid fresh evidence cannot succeed"
        Assert-Equal $false ([bool]$json.ok) "candidate-drift/$mode`: result is not ok"
        Assert-True ([string]$json.next -notmatch '-Commit') "candidate-drift/$mode`: no Commit next is offered"
        $record = Get-ManifestRecord -Scenario $drift -TxnId $driftVerify.txnId
        $health = Test-AutoUpgradePostcheckEvidence -Record $record
        Assert-Equal $false ([bool]$health.ok) "candidate-drift/$mode`: fresh validator proves evidence invalid"
        Assert-Match (Get-Content -LiteralPath (Join-Path $drift.live 'package.json') -Raw) '9\.9\.9' "candidate-drift/$mode`: foreign live is not forcibly rolled back"
        Assert-Match (Get-EntryText -Scenario $drift) 'ATTENTION|FAILED|model-required|manual' "candidate-drift/$mode`: entry does not claim IDLE passed"
    }

    foreach ($mode in @('restore', 'switch')) {
        $baseDrift = New-ManifestScenario -Name "base-drift-$mode"
        $baseVerify = Invoke-ManifestVerify -Scenario $baseDrift
        Invoke-ManifestPromote -Scenario $baseDrift -TxnId $baseVerify.txnId
        if ($mode -eq 'restore') {
            $run = Invoke-Script @($restoreScript, '-DshHome', $baseDrift.home, '-TxnId', $baseVerify.txnId, '-DshCommand', $driftStub)
        } else {
            $run = Invoke-Script @($switchScript, '-DshHome', $baseDrift.home, '-TxnId', $baseVerify.txnId, '-Rollback', '-DshCommand', $driftStub)
        }
        $json = Convert-JsonSafe $run.json
        Assert-True ($run.code -ne 0) "base-drift/$mode`: Gate=true cannot pass an invalid live-base attestation"
        Assert-Equal $false ([bool]$json.ok) "base-drift/$mode`: result is not ok"
        Assert-True ([string]$json.rollback.healthStatus -ne 'passed') "base-drift/$mode`: healthStatus is not passed"
        $record = Get-ManifestRecord -Scenario $baseDrift -TxnId $baseVerify.txnId
        $health = Test-AutoUpgradePostcheckEvidence -Record $record -Scene 'live-base'
        Assert-Equal $false ([bool]$health.ok) "base-drift/$mode`: live-base validator rejects the identity mismatch"
        Assert-Match (Get-EntryText -Scenario $baseDrift) 'ATTENTION' "base-drift/$mode`: entry remains ATTENTION"
        Assert-Match (Get-Content -LiteralPath (Join-Path $baseDrift.live 'package.json') -Raw) '9\.9\.9' "base-drift/$mode`: foreign live remains visible for model recovery"
    }

    # Natural health retry must execute the probe again after a one-shot failure, without manually setting active.
    $retry = New-ManifestScenario -Name 'natural-health-retry'
    $retryVerify = Invoke-ManifestVerify -Scenario $retry
    Invoke-ManifestPromote -Scenario $retry -TxnId $retryVerify.txnId
    $failOnce = Join-Path $retry.base 'fail-base-once'
    $env:FAKE_BOOT_FAIL_ONCE_FILE = $failOnce
    try {
        $firstRetry = Invoke-Script @($restoreScript, '-DshHome', $retry.home, '-TxnId', $retryVerify.txnId, '-DshCommand', $stub)
    } finally {
        Remove-Item Env:FAKE_BOOT_FAIL_ONCE_FILE -ErrorAction SilentlyContinue
    }
    Assert-Equal 2 $firstRetry.code 'health-retry: first live-base failure is explicit'
    Assert-Match (Get-EntryText -Scenario $retry) 'ATTENTION' 'health-retry: first failure leaves ATTENTION'
    $secondRetry = Invoke-Script @($restoreScript, '-DshHome', $retry.home, '-TxnId', $retryVerify.txnId, '-DshCommand', $stub)
    $secondJson = Convert-JsonSafe $secondRetry.json
    Assert-Equal 0 $secondRetry.code 'health-retry: natural retry can succeed after the transient failure'
    Assert-Equal $true ([bool]$secondJson.ok) 'health-retry: second run is not a false noop'
    Assert-Equal 'passed' ([string]$secondJson.rollback.healthStatus) 'health-retry: fresh live-base evidence passes'
    $retryRecord = Get-ManifestRecord -Scenario $retry -TxnId $retryVerify.txnId
    $baseRefs = @($retryRecord.attestations | Where-Object { [string]$_.scene -eq 'live-base' })
    Assert-Equal 2 $baseRefs.Count 'health-retry: failed and fresh passed evidence are both retained'
    Assert-Match (Get-EntryText -Scenario $retry) 'IDLE|已回滚并复验' 'health-retry: successful fresh evidence repairs entry'

    # A terminal "passed" reference is not enough after the current host changes. The natural
    # retry must revalidate the existing evidence against the host asking to recover, then
    # either refresh it or stop; it must not report a false noop.
    $otherHostRoot = Join-Path $retry.base 'other-host'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\fixtures\fake-host') -Destination $otherHostRoot -Recurse
    $fakeBootScript = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\fake-dsh.ps1')).Path
    $otherHostCommand = Join-Path $otherHostRoot 'bin\dsh-other.cmd'
    $otherHostLauncher = "@echo off`r`npwsh -NoProfile -File `"$fakeBootScript`" %*`r`n"
    Set-Content -LiteralPath $otherHostCommand -Value $otherHostLauncher -Encoding ascii
    $hostRepair = Invoke-Script @($restoreScript, '-DshHome', $retry.home, '-TxnId', $retryVerify.txnId, '-DshCommand', $otherHostCommand)
    $hostRepairJson = Convert-JsonSafe $hostRepair.json
    Assert-Equal 0 $hostRepair.code 'health-retry/host: current-host revalidation can repair the terminal site'
    Assert-Equal $true ([bool]$hostRepairJson.ok) 'health-retry/host: result is not a false noop'
    $hostRepairRecord = Get-ManifestRecord -Scenario $retry -TxnId $retryVerify.txnId
    $hostBaseRefs = @($hostRepairRecord.attestations | Where-Object { [string]$_.scene -eq 'live-base' })
    Assert-Equal 3 $hostBaseRefs.Count 'health-retry/host: current-host evidence is appended instead of reusing stale evidence'
    $hostRepairDocument = Get-JsonFile -Path ([string]$hostBaseRefs[-1].path)
    Assert-Equal $otherHostCommand ([string]$hostRepairDocument.hostDescriptor.executable) `
        'health-retry/host: refreshed evidence is bound to the current executable'

    # An evidence-write exception still consumes real health time and must be measured by the outer finalizer.
    $throw = New-ManifestScenario -Name 'health-write-throw'
    $throwVerify = Invoke-ManifestVerify -Scenario $throw
    Invoke-ManifestPromote -Scenario $throw -TxnId $throwVerify.txnId
    Copy-Item -LiteralPath (Join-Path $root 'scripts') -Destination (Join-Path $throw.base 'scripts') -Recurse
    $healthCopy = Join-Path $throw.base 'scripts\lib\AutoUpgrade.Health.psm1'
    $healthText = Get-Content -LiteralPath $healthCopy -Raw
    $writerCall = @'
$reference = Write-AutoUpgradePostcheckAttestation -Record $Record -DshHome $DshHome `
            -Gate $gate -HostDescriptor $descriptor -Scene 'live-base'
'@
    if (-not $healthText.Contains($writerCall)) { throw 'could not locate live-base writer for fault injection' }
    $healthText = $healthText.Replace($writerCall, "throw 'injected live-base attestation write failure'")
    Set-Content -LiteralPath $healthCopy -Value $healthText -Encoding utf8
    $injectedRestore = Join-Path $throw.base 'scripts\Restore-AutoUpgrade.ps1'
    $throwRun = Invoke-Script @($injectedRestore, '-DshHome', $throw.home, '-TxnId', $throwVerify.txnId, '-DshCommand', $stub)
    $throwJson = Convert-JsonSafe $throwRun.json
    Assert-True ($throwRun.code -ne 0) 'health-timing: evidence-write exception is a failed recovery'
    Assert-True ([int]$throwJson.rollback.healthMs -gt 0) 'health-timing: exception path reports nonzero health work'
    Assert-Equal ([int]$throwJson.rollback.physicalMs + [int]$throwJson.rollback.healthMs) ([int]$throwJson.rollback.totalMs) 'health-timing: total is physical plus health'

    # Successful Postcheck binds a fresh attempt/intent to the exact attestation reference and document.
    $attempt = New-ManifestScenario -Name 'postcheck-attempt'
    $attemptVerify = Invoke-ManifestVerify -Scenario $attempt
    Invoke-ManifestPromote -Scenario $attempt -TxnId $attemptVerify.txnId
    $attemptRun = Invoke-Script @($switchScript, '-DshHome', $attempt.home, '-TxnId', $attemptVerify.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $attemptRun.code 'postcheck-attempt: normal Postcheck still succeeds'
    $attemptRecord = Get-ManifestRecord -Scenario $attempt -TxnId $attemptVerify.txnId
    $intents = @($attemptRecord.steps | Where-Object { [string]$_.step -eq 'postcheck-intent' })
    Assert-Equal 1 $intents.Count 'postcheck-attempt: one durable intent is recorded for the fresh attempt'
    $attemptRef = @($attemptRecord.attestations)[-1]
    if ($intents.Count -eq 1) {
        Assert-Equal ([string]$intents[0].attemptId) ([string]$attemptRef.attemptId) 'postcheck-attempt: tx reference binds the same attemptId'
        $attemptDoc = Get-JsonFile -Path ([string]$attemptRef.path)
        Assert-Equal ([string]$intents[0].attemptId) ([string]$attemptDoc.attemptId) 'postcheck-attempt: attestation document binds the same attemptId'
    }

    # v3 candidate evidence without an attempt binding is not a valid standard Postcheck.
    # Remove it coherently from raw/main/tx and re-hash so this is semantic, not file tamper.
    $attemptDoc = Get-JsonFile -Path ([string]$attemptRef.path)
    $attemptRaw = Get-JsonFile -Path ([string]$attemptDoc.rawEvidencePath)
    $attemptDoc.attemptId = $null
    $attemptRaw.attemptId = $null
    Write-TextAtomic -Path ([string]$attemptDoc.rawEvidencePath) -Text ((ConvertTo-CanonicalJson -Value $attemptRaw) + "`n")
    $attemptDoc.rawEvidenceHash = Get-FileHashHex -Path ([string]$attemptDoc.rawEvidencePath)
    Write-TextAtomic -Path ([string]$attemptRef.path) -Text ((ConvertTo-CanonicalJson -Value $attemptDoc) + "`n")
    $unboundRef = [ordered]@{}
    foreach ($key in $attemptRef.Keys) { $unboundRef[$key] = $attemptRef[$key] }
    $unboundRef.attemptId = $null
    $unboundRef.sha256 = Get-FileHashHex -Path ([string]$attemptRef.path)
    $attemptRecord.attestations = @($unboundRef)
    Save-ManifestRecord -Record $attemptRecord
    $unboundHealth = Test-AutoUpgradePostcheckEvidence -Record $attemptRecord
    Assert-Equal $false ([bool]$unboundHealth.ok) 'postcheck-attempt: a missing attemptId invalidates v3 candidate evidence'
    Assert-Match ($unboundHealth.problems -join ';') 'attemptId|attempt' 'postcheck-attempt: missing attempt binding is named'
    $unboundCommit = Invoke-Script @($switchScript, '-DshHome', $attempt.home, '-TxnId', $attemptVerify.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 2 $unboundCommit.code 'postcheck-attempt: Commit refuses unbound v3 evidence'
    Assert-Equal 'promoted' (Get-ManifestRecord -Scenario $attempt -TxnId $attemptVerify.txnId).phase `
        'postcheck-attempt: refused Commit leaves the transaction promoted'
} finally {
    Remove-Item Env:FAKE_BOOT_FAIL_ONCE_FILE -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL manifest-readiness: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS manifest-readiness: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
