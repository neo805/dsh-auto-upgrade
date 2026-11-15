# Rollback health: physical restoration must be followed by live-base identity evidence.
# Run: pwsh -File test/ps/RollbackHealth.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
. (Join-Path $PSScriptRoot 'ToolEvidenceFixture.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$healthModule = Join-Path $root 'scripts\lib\AutoUpgrade.Health.psm1'
$evidenceModule = Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force
Import-Module $healthModule -Force
Import-Module $evidenceModule -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-rollback-health-' + [guid]::NewGuid().ToString('n'))

function New-HealthScenario {
    param([string]$Name)
    $baseDir = Join-Path $tmp $Name
    $homeDir = Join-Path $baseDir 'home'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $baseDir 'candidate'
    New-Item -ItemType Directory -Force -Path $live, (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8
    return [pscustomobject]@{ base = $baseDir; home = $homeDir; live = $live; candidate = $candidate }
}

function Convert-JsonSafe {
    param([string]$Text)
    try { return ($Text | ConvertFrom-Json) } catch { return $null }
}

function Invoke-HealthVerify {
    param($Scenario)
    $evidence = New-TestToolAbEvidence -DshHome $Scenario.home -LivePath $Scenario.live `
        -CandidatePath $Scenario.candidate -Name ('health-' + (Split-Path -Leaf $Scenario.base))
    $arguments = @($verifyScript, '-DshHome', $Scenario.home, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $Scenario.candidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $run = Invoke-ToolEvidenceScript -Arguments $arguments -ToolEvidence $evidence -Name ('health-' + (Split-Path -Leaf $Scenario.base) + '-verify')
    $json = Convert-JsonSafe $run.json
    if ($run.code -ne 0) { throw "health scenario verify failed: $($run.text)" }
    return $json
}

function Get-HealthRecord {
    param($Scenario, [string]$TxnId)
    return (Read-TransactionRecord -Path (Join-Path $Scenario.home "auto-upgrade\tx\$TxnId.json"))
}

function Save-HealthRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Get-LiveBaseReferences {
    param($Record)
    return @($Record.attestations | Where-Object { [string]$_.type -eq 'postcheck' -and [string]$_.scene -eq 'live-base' })
}

try {
    # ------------------------------------------------------------ core live-base health uses the profile, not the packageRoot
    $coreBase = Join-Path $tmp 'core-health'
    $coreHome = Join-Path $coreBase 'home'
    $coreHost = Join-Path $coreBase 'host'
    $coreRoot = Join-Path $coreHost 'node_modules\@deepseek-ai\dsh'
    $coreProfile = Join-Path $coreHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path (Join-Path $coreHost 'bin'), (Join-Path $coreRoot 'lib'), (Join-Path $coreRoot 'node_modules'), $coreProfile | Out-Null
    Set-Content -LiteralPath (Join-Path $coreRoot 'package.json') -NoNewline -Encoding utf8 `
        -Value '{"name":"@deepseek-ai/dsh","version":"0.2.1-rc.2"}'
    Set-Content -LiteralPath (Join-Path $coreRoot 'lib\bin.js') -Value "console.log('core')" -Encoding utf8
    Set-Content -LiteralPath (Join-Path $coreRoot 'node_modules\.package-lock.json') -NoNewline -Encoding utf8 -Value '{"lockfileVersion":3}'
    Set-Content -LiteralPath (Join-Path $coreProfile 'package.json') -Value '{"name":"demo"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $coreProfile 'settings.yaml') -Value 'runtime: original' -Encoding utf8
    $fakeDsh = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\fake-dsh.ps1')).Path
    $coreShim = Join-Path $coreHost 'bin\dsh.cmd'
    Set-Content -LiteralPath $coreShim -Value "@echo off`r`npwsh -NoProfile -File `"$fakeDsh`" %*" -Encoding ascii
    $coreData = Join-Path $coreHome 'auto-upgrade'
    $coreTxn = New-AutoUpgradeTransaction -DataDir $coreData -Profile 'demo' -LivePath $coreRoot `
        -CandidatePath (Join-Path $coreData 'shadow\core-health\core\packageRoot') `
        -Now '2026-11-12T19:00:00+08:00' -TxnId 'core-health-1' -TargetKind 'core' -TargetPackageRoot $coreRoot
    $savedCoreSettings = $env:FAKE_BOOT_WRITE_SETTINGS
    $env:FAKE_BOOT_WRITE_SETTINGS = 'core-probe'
    try {
        $coreHealth = Invoke-AutoUpgradeLiveBaseHealth -Record $coreTxn -DshHome $coreHome `
            -JournalPath (Join-Path $coreData 'journal.jsonl') -DshCommand $coreShim `
            -TimeoutMs 20000 -ProbeTimeoutSeconds 5 -SettleSeconds 0
    } finally {
        if ($null -eq $savedCoreSettings) { Remove-Item Env:FAKE_BOOT_WRITE_SETTINGS -ErrorAction SilentlyContinue } else { $env:FAKE_BOOT_WRITE_SETTINGS = $savedCoreSettings }
    }
    Assert-Equal 'passed' ([string]$coreHealth.Status) "core health: probe and binding pass ($(@($coreHealth.Problems) -join '; '))"
    Assert-Equal 'runtime: original' ((Get-Content -LiteralPath (Join-Path $coreProfile 'settings.yaml') -Raw).Trim()) `
        'core health: the live profile runtime state is restored byte-for-byte'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $coreRoot 'settings.yaml'))) `
        'core health: the packageRoot never receives profile runtime files'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $coreRoot 'compatibility.json'))) `
        'core health: the packageRoot never receives profile compatibility state'

    # Core evidence is only meaningful when the descriptor that produced it points at the
    # renamed packageRoot. An ambient executable that happens to be reachable must not be
    # able to attest another prefix.
    $coreDescriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $coreHome -DshCommand $coreShim
    $otherDescriptor = [ordered]@{}
    foreach ($property in $coreDescriptor.PSObject.Properties) { $otherDescriptor[$property.Name] = $property.Value }
    $otherDescriptor.packageRoot = $coreProfile
    $mismatchError = $null
    try {
        $null = Write-AutoUpgradePostcheckAttestation -Record $coreHealth.Record -DshHome $coreHome `
            -Gate $coreHealth.Gate -HostDescriptor $otherDescriptor -Scene 'live-base'
    } catch { $mismatchError = $_.Exception.Message }
    Assert-Match $mismatchError 'packageRoot|livePath' 'core evidence: a descriptor for another packageRoot cannot write evidence'
    $unbound = Test-AutoUpgradePostcheckEvidence -Record $coreHealth.Record -Scene 'live-base' -HostDescriptor $null
    Assert-True (-not [bool]$unbound.ok) 'core evidence: validation without a fresh descriptor fails closed'
    Assert-Match (@($unbound.problems) -join '; ') 'descriptor|packageRoot' 'core evidence: the missing host binding is named'

    # ------------------------------------------------------------ Switch -Rollback writes passed live-base evidence
    $switchScenario = New-HealthScenario -Name 'switch-rollback'
    $switchVerify = Invoke-HealthVerify -Scenario $switchScenario
    $switchConfirm = Invoke-Script @($switchScript, '-DshHome', $switchScenario.home, '-TxnId', $switchVerify.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $switchConfirm.code 'rollback-health/switch: promotion succeeds'
    $switchRollback = Invoke-Script @($switchScript, '-DshHome', $switchScenario.home, '-TxnId', $switchVerify.txnId, '-Rollback', '-DshCommand', $stub)
    $switchJson = Convert-JsonSafe $switchRollback.json
    Assert-True ($null -ne $switchJson) 'rollback-health/switch: rollback output is parseable JSON'
    Assert-Equal 0 $switchRollback.code 'rollback-health/switch: successful base health keeps rollback successful'
    Assert-Equal 'rolled-back' ([string]$switchJson.phase) 'rollback-health/switch: phase remains rolled-back'
    Assert-Equal 'passed' ([string]$switchJson.rollback.healthStatus) 'rollback-health/switch: CLI reports passed base health'
    Assert-True ([int]$switchJson.rollback.physicalMs -ge 0) 'rollback-health/switch: physical rename duration is reported'
    Assert-True ([int]$switchJson.rollback.healthMs -ge 0) 'rollback-health/switch: health duration is reported'
    Assert-True ([int]$switchJson.rollback.totalMs -ge [int]$switchJson.rollback.healthMs) 'rollback-health/switch: total covers health'
    $switchRecord = Get-HealthRecord -Scenario $switchScenario -TxnId $switchVerify.txnId
    $switchRefs = @(Get-LiveBaseReferences -Record $switchRecord)
    Assert-Equal 1 $switchRefs.Count 'rollback-health/switch: one live-base attestation is recorded'
    if ($switchRefs.Count -eq 1) {
        Assert-Equal 'passed' ([string]$switchRefs[0].status) 'rollback-health/switch: live-base attestation passed'
        Assert-Equal (Get-FileHashHex -Path ([string]$switchRefs[0].path)) ([string]$switchRefs[0].sha256) 'rollback-health/switch: evidence hash matches'
    }

    # A terminal Switch retry must revalidate reused evidence against the current host, not
    # return a noop merely because the reference status says "passed".
    $otherHostRoot = Join-Path $switchScenario.base 'other-host'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\fixtures\fake-host') -Destination $otherHostRoot -Recurse
    $fakeBootScript = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\fake-dsh.ps1')).Path
    $otherHostCommand = Join-Path $otherHostRoot 'bin\dsh-other.cmd'
    Set-Content -LiteralPath $otherHostCommand -Value "@echo off`r`npwsh -NoProfile -File `"$fakeBootScript`" %*`r`n" -Encoding ascii
    $switchRepair = Invoke-Script @($switchScript, '-DshHome', $switchScenario.home, '-TxnId', $switchVerify.txnId, `
            '-Rollback', '-DshCommand', $otherHostCommand)
    $switchRepairJson = Convert-JsonSafe $switchRepair.json
    Assert-Equal 0 $switchRepair.code 'rollback-health/switch-host: terminal retry can refresh live-base evidence'
    Assert-Equal $true ([bool]$switchRepairJson.ok) 'rollback-health/switch-host: result is not a false noop'
    $switchRepairRecord = Get-HealthRecord -Scenario $switchScenario -TxnId $switchVerify.txnId
    $switchRepairRefs = @(Get-LiveBaseReferences -Record $switchRepairRecord)
    Assert-Equal 2 $switchRepairRefs.Count 'rollback-health/switch-host: current-host evidence is appended'
    $switchRepairDocument = Get-JsonFile -Path ([string]$switchRepairRefs[-1].path)
    Assert-Equal $otherHostCommand ([string]$switchRepairDocument.hostDescriptor.executable) `
        'rollback-health/switch-host: new evidence is bound to the current executable'

    # ------------------------------------------------------------ Restore runs health before claiming production is usable
    $restoreScenario = New-HealthScenario -Name 'restore'
    Set-Content -LiteralPath (Join-Path $restoreScenario.live 'settings.yaml') -Value 'runtime: original' -Encoding utf8
    $restoreVerify = Invoke-HealthVerify -Scenario $restoreScenario
    $null = Invoke-Script @($switchScript, '-DshHome', $restoreScenario.home, '-TxnId', $restoreVerify.txnId, '-Confirm', '-DshCommand', $stub)
    $savedProbeSettings = $env:FAKE_BOOT_WRITE_SETTINGS
    $env:FAKE_BOOT_WRITE_SETTINGS = 'rollback-health-probe'
    try {
        $restoreRun = Invoke-Script @($restoreScript, '-DshHome', $restoreScenario.home, '-TxnId', $restoreVerify.txnId, '-DshCommand', $stub)
    } finally {
        if ($null -eq $savedProbeSettings) { Remove-Item Env:FAKE_BOOT_WRITE_SETTINGS -ErrorAction SilentlyContinue } else { $env:FAKE_BOOT_WRITE_SETTINGS = $savedProbeSettings }
    }
    $restoreJson = Convert-JsonSafe $restoreRun.json
    Assert-True ($null -ne $restoreJson) 'rollback-health/restore: output is parseable JSON'
    Assert-Equal 0 $restoreRun.code 'rollback-health/restore: successful base health keeps restore successful'
    Assert-Equal 'rolled-back' ([string]$restoreJson.phase) 'rollback-health/restore: phase remains rolled-back'
    Assert-Equal 'passed' ([string]$restoreJson.rollback.healthStatus) 'rollback-health/restore: CLI reports passed base health'
    $restoreRecord = Get-HealthRecord -Scenario $restoreScenario -TxnId $restoreVerify.txnId
    Assert-Equal 1 @(Get-LiveBaseReferences -Record $restoreRecord).Count 'rollback-health/restore: live-base evidence is recorded'
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $restoreScenario.home).activeTransaction 'rollback-health/restore: active owner is cleared after health'
    Assert-File (Join-Path $restoreScenario.live 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'rollback-health/restore: live is the original version'
    Assert-Equal 'runtime: original' ((Get-Content -LiteralPath (Join-Path $restoreScenario.live 'settings.yaml') -Raw).Trim()) 'rollback-health/restore: probe does not leave runtime settings behind'

    # ------------------------------------------------------------ failed base health is explicit, not a second rollback
    $failedScenario = New-HealthScenario -Name 'health-failed'
    $failedVerify = Invoke-HealthVerify -Scenario $failedScenario
    $null = Invoke-Script @($switchScript, '-DshHome', $failedScenario.home, '-TxnId', $failedVerify.txnId, '-Confirm', '-DshCommand', $stub)
    $savedNoMarker = $env:FAKE_BOOT_NO_MARKER
    $env:FAKE_BOOT_NO_MARKER = '1'
    try {
        $failedRun = Invoke-Script @($restoreScript, '-DshHome', $failedScenario.home, '-TxnId', $failedVerify.txnId, '-DshCommand', $stub)
    } finally {
        if ($null -eq $savedNoMarker) { Remove-Item Env:FAKE_BOOT_NO_MARKER -ErrorAction SilentlyContinue } else { $env:FAKE_BOOT_NO_MARKER = $savedNoMarker }
    }
    $failedJson = Convert-JsonSafe $failedRun.json
    Assert-True ($null -ne $failedJson) 'rollback-health/failed: output is parseable JSON'
    Assert-Equal 2 $failedRun.code 'rollback-health/failed: failed base health is a failed recovery'
    Assert-Equal $false ([bool]$failedJson.ok) 'rollback-health/failed: result is not ok'
    Assert-Equal 'rolled-back' ([string]$failedJson.phase) 'rollback-health/failed: physical rollback remains recorded'
    Assert-Equal 'failed' ([string]$failedJson.rollback.healthStatus) 'rollback-health/failed: CLI reports failed base health'
    $failedRecord = Get-HealthRecord -Scenario $failedScenario -TxnId $failedVerify.txnId
    $failedRefs = @(Get-LiveBaseReferences -Record $failedRecord)
    Assert-Equal 1 $failedRefs.Count 'rollback-health/failed: failed evidence is retained'
    if ($failedRefs.Count -eq 1) {
        Assert-Equal 'failed' ([string]$failedRefs[0].status) 'rollback-health/failed: failed attestation status is explicit'
    }
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $failedScenario.home).activeTransaction 'rollback-health/failed: active owner is cleared'
    $failedEntry = Get-Content -LiteralPath (Join-Path $failedScenario.home 'AUTO-UPGRADE-START-HERE.md') -Raw
    Assert-Match $failedEntry 'ATTENTION|健康|health' 'rollback-health/failed: entry does not claim production is healthy'
    Assert-File (Join-Path $failedScenario.live 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'rollback-health/failed: live remains the original version'

    # ------------------------------------------------------------ automatic rollback after candidate health failure also checks base
    $autoScenario = New-HealthScenario -Name 'auto-rollback'
    $autoVerify = Invoke-HealthVerify -Scenario $autoScenario
    $failOnceFile = Join-Path $autoScenario.base 'boot-failed-once'
    $savedFailOnce = $env:FAKE_BOOT_FAIL_ONCE_FILE
    $env:FAKE_BOOT_FAIL_ONCE_FILE = $failOnceFile
    try {
        $autoRun = Invoke-Script @($switchScript, '-DshHome', $autoScenario.home, '-TxnId', $autoVerify.txnId, '-Confirm', '-Postcheck', '-DshCommand', $stub)
    } finally {
        if ($null -eq $savedFailOnce) { Remove-Item Env:FAKE_BOOT_FAIL_ONCE_FILE -ErrorAction SilentlyContinue } else { $env:FAKE_BOOT_FAIL_ONCE_FILE = $savedFailOnce }
    }
    $autoJson = Convert-JsonSafe $autoRun.json
    Assert-True ($null -ne $autoJson) 'rollback-health/auto: output is parseable JSON'
    Assert-Equal 2 $autoRun.code 'rollback-health/auto: candidate health failure still fails the operation'
    Assert-Equal 'rolled-back' ([string]$autoJson.phase) 'rollback-health/auto: candidate is rolled back'
    Assert-Equal 'passed' ([string]$autoJson.rollback.healthStatus) 'rollback-health/auto: restored base is health-checked separately'
    $autoRecord = Get-HealthRecord -Scenario $autoScenario -TxnId $autoVerify.txnId
    $candidateRefs = @($autoRecord.attestations | Where-Object { [string]$_.scene -eq 'live-candidate' })
    $baseRefs = @(Get-LiveBaseReferences -Record $autoRecord)
    Assert-Equal 1 $candidateRefs.Count 'rollback-health/auto: failed candidate evidence is retained'
    if ($candidateRefs.Count -eq 1) {
        Assert-Equal 'failed' ([string]$candidateRefs[0].status) 'rollback-health/auto: candidate evidence records failure'
    }
    Assert-Equal 1 $baseRefs.Count 'rollback-health/auto: restored base evidence is added'
    if ($baseRefs.Count -eq 1) {
        Assert-Equal 'passed' ([string]$baseRefs[0].status) 'rollback-health/auto: restored base evidence passes'
    }

    # ------------------------------------------------------------ terminal retry can repair missing health evidence
    $restoreRecord.attestations = @()
    Save-HealthRecord -Record $restoreRecord
    $null = Set-AutoUpgradeActiveTransaction -DshHome $restoreScenario.home -TxnId $restoreVerify.txnId
    $retryRun = Invoke-Script @($restoreScript, '-DshHome', $restoreScenario.home, '-TxnId', $restoreVerify.txnId, '-DshCommand', $stub)
    $retryJson = Convert-JsonSafe $retryRun.json
    Assert-True ($null -ne $retryJson) 'rollback-health/retry: output is parseable JSON'
    Assert-Equal 0 $retryRun.code 'rollback-health/retry: terminal restore retry succeeds'
    Assert-Equal 'passed' ([string]$retryJson.rollback.healthStatus) 'rollback-health/retry: missing terminal health is repaired'
    $retryRecord = Get-HealthRecord -Scenario $restoreScenario -TxnId $restoreVerify.txnId
    Assert-Equal 1 @(Get-LiveBaseReferences -Record $retryRecord).Count 'rollback-health/retry: retry adds live-base evidence'
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $restoreScenario.home).activeTransaction 'rollback-health/retry: retry clears repaired active owner'
} finally {
    Remove-Item Env:FAKE_BOOT_NO_MARKER -ErrorAction SilentlyContinue
    Remove-Item Env:FAKE_BOOT_FAIL_ONCE_FILE -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL rollback-health: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS rollback-health: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
