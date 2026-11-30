#requires -Version 7.0
<#
.SYNOPSIS
    A core upgrade must not be judged by plugin evidence, and the plan generator must never
    pretend a core transaction can produce a host A/B matrix.
.DESCRIPTION
    A real rc.5 core run reached `phase=rehearsed` with dump+boot green and was then refused:
    Verify downgraded every target without a tool A/B matrix, although the core route
    (docs/N10-PRODUCTION-EXERCISE.md §3) only requires a real boot. The documented way out was
    the plan generator, but it derives scene A/B from the *profile* layout: for core records
    `livePath`/`candidatePath` are package roots, so it silently produced scene A with
    `dshHome = ...\node_modules`, scene B with the live `dsh.cmd`, and `-Check` still said
    `plan-current`. Both halves are covered here.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.ToolProbe.psm1') -Force

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-core-verify-' + [guid]::NewGuid().ToString('n'))

function New-CoreRecordFixture {
    param([string]$Name, [string]$Profile = 'web', [string]$Spec = '0.2.2-rc.5')
    $homeDir = Join-Path $temp $Name
    $dataDir = Join-Path $homeDir 'auto-upgrade'
    $liveProfile = Join-Path $homeDir "profiles\$Profile"
    $coreDir = Join-Path $dataDir "shadow\$Name\core"
    $packageRoot = Join-Path $coreDir 'packageRoot'
    New-Item -ItemType Directory -Force -Path $liveProfile, $packageRoot, (Join-Path $dataDir 'tx') | Out-Null
    Set-Content -LiteralPath (Join-Path $liveProfile 'package.json') -Value '{"name":"fixture-profile","private":true}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $packageRoot 'package.json') -Value ('{"name":"@deepseek-ai/dsh","version":"' + $Spec + '"}') -Encoding utf8
    $journal = Join-Path $dataDir 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Profile -LivePath $liveProfile -CandidatePath $packageRoot `
        -Now '2026-11-30T01:00:00Z' -TxnId $Name
    $record.target = [ordered]@{ kind = 'core'; name = '@deepseek-ai/dsh'; spec = $Spec; version = $Spec }
    $record = Set-AutoUpgradePhase -Record $record -Phase 'rehearsed' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    [pscustomobject]@{ Home = $homeDir; DataDir = $dataDir; PackageRoot = $packageRoot; Live = $liveProfile; Record = $record; Journal = $journal }
}

try {
    New-Item -ItemType Directory -Force -Path $temp | Out-Null

    # 1. The plan generator refuses a core record instead of emitting scenes that cannot boot.
    $fixture = New-CoreRecordFixture -Name 'core-plan-refusal'
    $refusal = $null
    try {
        $null = New-AutoUpgradeToolProbePlan -Record $fixture.Record -DshCommand 'dsh.cmd' -Probes @([pscustomobject]@{ id = 'p1'; tool = 'time'; request = @{ now = $true } })
    } catch {
        $refusal = $_.Exception.Message
    }
    Assert-True ($null -ne $refusal) 'the plan generator refuses a core transaction'
    Assert-Match ([string]$refusal) '(?i)core' 'the refusal names the core target'
    Assert-Match ([string]$refusal) '(?i)tool ?A/B|boot' 'the refusal says which evidence core actually needs'

    # 2. -Check on a plan claiming to belong to the core record is stale, not current.
    $fakePlan = [ordered]@{
        schemaVersion = 1
        txnId         = 'core-plan-refusal'
        profile       = 'web'
        sceneA        = [ordered]@{ scene = 'A'; dshCommand = 'dsh.cmd'; dshHome = $temp; profilePath = $fixture.Live; hostIdentity = 'live:web'; candidateHash = 'a' * 64 }
        sceneB        = [ordered]@{ scene = 'B'; dshCommand = 'dsh.cmd'; dshHome = $temp; profilePath = $fixture.PackageRoot; hostIdentity = 'candidate:core-plan-refusal'; candidateHash = 'b' * 64 }
        probes        = @([ordered]@{ id = 'p1'; tool = 'time'; request = [ordered]@{ now = $true } })
    }
    $problems = @(Test-AutoUpgradeToolProbePlan -Plan $fakePlan -Record $fixture.Record)
    Assert-True ($problems.Count -ge 1) 'a plan bound to a core record is not accepted'
    Assert-True ((($problems -join ' ') -match '(?i)core')) 'the reported problem names the core target'

    # 3. Plugin plans stay usable and now name the profile explicitly, so the probe never has to
    #    guess it from the last path segment (the guess that produced `--profile packageRoot`).
    $pluginFixture = New-CoreRecordFixture -Name 'plugin-plan-profile' -Spec '0.45.0'
    try {
        $candidateProfile = Join-Path $pluginFixture.DataDir 'shadow\plugin-plan-profile\home\profiles\web'
        New-Item -ItemType Directory -Force -Path $candidateProfile | Out-Null
        Copy-Item (Join-Path $pluginFixture.Live 'package.json') (Join-Path $candidateProfile 'package.json')
        $pluginRecord = New-AutoUpgradeTransaction -DataDir $pluginFixture.DataDir -Profile 'web' -LivePath $pluginFixture.Live -CandidatePath $candidateProfile `
            -Now '2026-11-30T02:00:00Z' -TxnId 'web-plugin-profile'
        $pluginRecord.target = [ordered]@{ plugin = 'dsh-excel-chat'; requestedSpec = '0.45.0'; sourceKind = 'npm'; installedVersion = '0.43.0' }
        $pluginRecord = Set-AutoUpgradePhase -Record $pluginRecord -Phase 'rehearsed' -JournalPath $pluginFixture.Journal
        $pluginRecord = Set-AutoUpgradeCandidateFingerprint -Record $pluginRecord
        $plan = New-AutoUpgradeToolProbePlan -Record $pluginRecord -DshCommand 'dsh.cmd' -Probes @([pscustomobject]@{ id = 'p1'; tool = 'time'; request = @{ now = $true } })
        Assert-Equal 'web' ([string]$plan.sceneA.profile) 'scene A records the profile name'
        Assert-Equal 'web' ([string]$plan.sceneB.profile) 'scene B records the profile name'
    } finally {
        if (Test-Path -LiteralPath $pluginFixture.Home) { try { [System.IO.Directory]::Delete($pluginFixture.Home, $true) } catch { } }
    }

    # 4. The host probe prefers the recorded profile over the last path segment.
    $probeSource = Get-Content -LiteralPath (Join-Path $root 'scripts\lib\AutoUpgrade.HostToolProbe.psm1') -Raw
    Assert-Match $probeSource '\$profileName\s*=\s*if\s*\(' 'the probe resolves the profile name explicitly'
    Assert-Match $probeSource 'ProfileName' 'the scene call accepts an explicit profile name'

    # 5. Verify: core is not gated on a tool A/B matrix, and the rehearsed downgrade excludes core.
    $verifyPath = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
    $verifyText = Get-Content -LiteralPath $verifyPath -Raw
    Assert-Match $verifyText '\$requiresToolProbe\s*=\s*\$SkipInstall[^\r\n]*-not \$isCore' 'a core re-verify does not require tool A/B evidence'
    Assert-Match $verifyText '\$null -eq \$toolProbeEvidence -and -not \$isCore' 'core is not downgraded to rehearsed for a missing matrix'
    Assert-Match $verifyText 'CORE_EVIDENCE_IS_BOOT' 'the core route documents its own evidence basis'
    $nextActionsText = if (Test-Path -LiteralPath (Join-Path $root 'scripts\lib\AutoUpgrade.Isolation.psm1')) { Get-Content -LiteralPath (Join-Path $root 'scripts\lib\AutoUpgrade.Isolation.psm1') -Raw } else { '' }
    Assert-True ($nextActionsText.Length -gt 0) 'the isolation module is present'

    # 6. A rehearsed core transaction of the same version is superseded by the next core verify
    #    (otherwise the lifecycle guard dead-ends every retry), and a different version is not.
    $fixture2 = New-CoreRecordFixture -Name 'core-supersede'
    try {
        $result = Resolve-AutoUpgradeSupersededRehearsal -DataDir $fixture2.DataDir -Profile 'web' -Plugin '@deepseek-ai/dsh' `
            -Spec '0.2.2-rc.5' -CandidatePath $fixture2.PackageRoot -StateOwner $null -TargetKind 'core'
        Assert-True ([bool]$result.superseded) 'a rehearsed core transaction of the same version is superseded'
        $closed = Get-Content -LiteralPath (Join-Path $fixture2.DataDir 'tx\core-supersede.json') -Raw | ConvertFrom-Json
        Assert-Equal 'aborted' ([string]$closed.phase) 'the core rehearsal becomes terminal'
        Assert-Equal 'superseded' ([string]$closed.terminalOutcome) 'the terminal outcome records why'
    # A superseded record must not leave state.json naming it: that pointer makes every later
    # reader believe a dead transaction is still active.
    $verifyText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1') -Raw
    Assert-Equal 2 ([regex]::Matches($verifyText, 'Clear-AutoUpgradeActiveTransaction').Count) 'both supersede branches clear the stale state owner'
        Assert-Equal 0 (@($result.lifecycle.problems).Count) 'the guard is clear after superseding the core rehearsal'
    } finally {
        if (Test-Path -LiteralPath $fixture2.Home) { try { [System.IO.Directory]::Delete($fixture2.Home, $true) } catch { } }
    }

    $fixture3 = New-CoreRecordFixture -Name 'core-supersede-other'
    try {
        $result = Resolve-AutoUpgradeSupersededRehearsal -DataDir $fixture3.DataDir -Profile 'web' -Plugin '@deepseek-ai/dsh' `
            -Spec '0.2.2-rc.6' -CandidatePath $fixture3.PackageRoot -StateOwner $null -TargetKind 'core'
        Assert-True (-not [bool]$result.superseded) 'a rehearsal of another core version is left alone'
        $still = Get-Content -LiteralPath (Join-Path $fixture3.DataDir 'tx\core-supersede-other.json') -Raw | ConvertFrom-Json
        Assert-Equal 'rehearsed' ([string]$still.phase) 'the untouched core record keeps its phase'
    } finally {
        if (Test-Path -LiteralPath $fixture3.Home) { try { [System.IO.Directory]::Delete($fixture3.Home, $true) } catch { } }
    }
    # 6. Finalizing a core verification must not demand the plugin-only tool A/B matrix.
    $fixture4 = New-CoreRecordFixture -Name 'core-finalize' -Spec '0.2.2-rc.5'
    try {
        $reportWithoutMatrix = [ordered]@{ schemaVersion = 6; targetKind = 'core'; toolProbe = $null }
        $txnModule = Get-Module AutoUpgrade.Transaction
        $coreProblems = @(& $txnModule { param($rec, $rep) Get-AutoUpgradeToolAbCommitProblems -Record $rec -Report $rep } $fixture4.Record $reportWithoutMatrix)
        Assert-Equal 0 $coreProblems.Count 'core finalize does not demand a tool A/B matrix'
        $pluginRecord = $fixture4.Record.PSObject.Copy()
        $pluginRecord.target = [ordered]@{ plugin = 'dsh-excel-chat'; requestedSpec = '0.45.0' }
        $pluginProblems = @(& $txnModule { param($rec, $rep) Get-AutoUpgradeToolAbCommitProblems -Record $rec -Report $rep } $pluginRecord $reportWithoutMatrix)
        Assert-True ($pluginProblems.Count -ge 1) 'plugin targets still demand the matrix'
        $verifyText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1') -Raw
        Assert-Match $verifyText '-DeferToolMatrix:\$isCore' 'Verify defers the matrix for core at finalize'
    } finally {
        if (Test-Path -LiteralPath $fixture4.Home) { try { [System.IO.Directory]::Delete($fixture4.Home, $true) } catch { } }
    }
    # 7. A promoted core must be postchecked and committed without a plugin matrix.
    # A live rc.5 run promoted the tree, then Switch -Postcheck threw "the verification
    # report has no tool matrix" and told the operator to Restore a core that had booted.
    $fixture5 = New-CoreRecordFixture -Name 'core-postcheck' -Spec '0.2.2-rc.5'
    try {
        $coreModule = Get-Module AutoUpgrade.Core
        $coreNeedsMatrix = & $coreModule { param($rec) Test-AutoUpgradePostcheckMatrixRequired -Record $rec } $fixture5.Record
        Assert-Equal $false $coreNeedsMatrix 'postcheck on a promoted core does not need a tool matrix'
        $pluginRecord2 = $fixture5.Record.PSObject.Copy()
        $pluginRecord2.target = [ordered]@{ plugin = 'dsh-excel-chat'; requestedSpec = '0.45.0' }
        $pluginNeedsMatrix = & $coreModule { param($rec) Test-AutoUpgradePostcheckMatrixRequired -Record $rec } $pluginRecord2
        Assert-Equal $true $pluginNeedsMatrix 'postcheck on a plugin target still needs a tool matrix'
        $switchText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1') -Raw
        Assert-Match $switchText 'Test-AutoUpgradePostcheckMatrixRequired -Record \$Record' 'Switch guards the matrix demand per target'
        $evidenceText = Get-Content -LiteralPath (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Raw
        Assert-Match $evidenceText "requiresV2 = if \(\`$recordTargetKind -eq 'core'\)" 'postcheck attestation allows a v1 matrix for core'
    } finally {
        if (Test-Path -LiteralPath $fixture5.Home) { try { [System.IO.Directory]::Delete($fixture5.Home, $true) } catch { } }
    }
    # 8. Commit preflight must not ask a core transaction for a plugin tool suite; its
    # evidence is the boot suite plus the live activation record.
    $txnText = Get-Content -LiteralPath (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Raw
    Assert-Match $txnText '\$requiredSuite = \$null' 'commit preflight does not default to a tool suite'
    Assert-Match $txnText 'if \(\$targetKind -ne ''core''\)' 'commit preflight computes the required suite for plugin targets only'
    Assert-Match $txnText '\$null -ne \$requiredSuite -and \$latestSuite -cne \$requiredSuite' 'commit preflight skips the suite comparison when none is required'
    # 9. A terminal live outcome must release the profile owner, otherwise the next
    # upgrade sees a phantom "transaction-active" and refuses to start.
    $supervisorText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeSupervisor.ps1') -Raw
    Assert-Match $supervisorText 'Clear-AutoUpgradeActiveTransaction -DshHome \$home' 'a live commit releases the active transaction owner'
    Assert-Match $supervisorText "artifactsModule = Join-Path \`$PSScriptRoot 'lib\\AutoUpgrade\.Artifacts\.psm1'" 'the supervisor imports the state helpers it calls'
    $stateHome = Join-Path $temp 'state-home'
    New-Item -ItemType Directory -Path (Join-Path $stateHome 'auto-upgrade') -Force | Out-Null
    Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
    $null = Set-AutoUpgradeActiveTransaction -DshHome $stateHome -TxnId 'txn-state-a'
    $null = Clear-AutoUpgradeActiveTransaction -DshHome $stateHome -TxnId 'txn-state-b'
    $mismatchState = Get-Content -LiteralPath (Join-Path $stateHome 'auto-upgrade\state.json') -Raw | ConvertFrom-Json
    Assert-Equal 'txn-state-a' ([string]$mismatchState.activeTransaction) 'clearing another transaction keeps the owner'
    $null = Clear-AutoUpgradeActiveTransaction -DshHome $stateHome -TxnId 'txn-state-a'
    $matchedState = Get-Content -LiteralPath (Join-Path $stateHome 'auto-upgrade\state.json') -Raw | ConvertFrom-Json
    Assert-Equal 'IDLE' ([string]$matchedState.phase) 'clearing the owning transaction returns the state to IDLE'
    Assert-Equal '' ([string]$matchedState.activeTransaction) 'clearing the owning transaction drops the owner'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    if (Test-Path -LiteralPath $temp) { try { [System.IO.Directory]::Delete($temp, $true) } catch { } }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL core-verification: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS core-verification: $($script:Assertions) assertions"
exit 0
