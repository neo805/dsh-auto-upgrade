# Target-aware transaction tests: a DSH packageRoot uses the same rename state machine as
# a profile but a different path and identity policy. Run: pwsh -File test/ps/TargetAwareTransaction.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Transaction.psm1') -Force

function New-CoreRoot {
    param([string]$Path, [string]$Version)
    New-Item -ItemType Directory -Force -Path (Join-Path $Path 'lib'), (Join-Path $Path 'node_modules') | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -NoNewline -Encoding utf8 -Value (
        [ordered]@{ name = '@deepseek-ai/dsh'; version = $Version } | ConvertTo-Json -Compress)
    Set-Content -LiteralPath (Join-Path $Path 'lib\bin.js') -NoNewline -Encoding utf8 -Value "console.log('$Version')"
    Set-Content -LiteralPath (Join-Path $Path 'node_modules\.package-lock.json') -NoNewline -Encoding utf8 -Value '{"lockfileVersion":3}'
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-target-' + [guid]::NewGuid().ToString('n'))
$data = Join-Path $tmp 'auto-upgrade'
$live = Join-Path $tmp 'prefix\node_modules\@deepseek-ai\dsh'
$txnId = 'core-test-1'
$journal = Join-Path $data 'journal.jsonl'
$evidencePath = Join-Path $tmp 'core-report.json'
New-CoreRoot -Path $live -Version '0.2.1-rc.2'

try {
    $before = Get-AutoUpgradeArtifactIdentitySnapshot -Path $live -TargetKind 'core'
    Set-Content -LiteralPath (Join-Path $live 'node_modules\.package-lock.json') -NoNewline -Encoding utf8 -Value '{"lockfileVersion":3,"changed":true}'
    $afterLock = Get-AutoUpgradeArtifactIdentitySnapshot -Path $live -TargetKind 'core'
    Assert-Equal $before.manifest $afterLock.manifest 'core identity: dependency lock does not change the version manifest'
    Assert-True ($before.ownership -ne $afterLock.ownership) 'core identity: dependency lock changes ownership'
    Set-Content -LiteralPath (Join-Path $live 'package.json') -NoNewline -Encoding utf8 -Value '{"name":"@deepseek-ai/dsh","version":"0.2.2-rc.2"}'
    $afterVersion = Get-AutoUpgradeArtifactIdentitySnapshot -Path $live -TargetKind 'core'
    Assert-True ($before.manifest -ne $afterVersion.manifest) 'core identity: version declaration changes the manifest'
    New-CoreRoot -Path $live -Version '0.2.1-rc.2'

    $expectedCandidate = Join-Path $data "shadow\$txnId\core\packageRoot"
    $txn = New-AutoUpgradeTransaction -DataDir $data -Profile 'web' -LivePath $live -CandidatePath $expectedCandidate `
        -Now '2026-11-12T19:00:00+08:00' -TxnId $txnId -TargetKind 'core' -TargetPackageRoot $live
    Assert-Equal 'core' $txn.targetKind 'core txn: targetKind recorded'
    Assert-Equal $live $txn.targetPackageRoot 'core txn: package root recorded'
    Assert-Match $txn.fingerprintVersion 'core-package-v1' 'core txn: core fingerprint algorithm recorded'
    $contextProblems = @(Get-AutoUpgradeTransactionContextProblems -Record $txn -DshHome $tmp -DataDir $data)
    Assert-Equal 0 $contextProblems.Count "core txn: context paths are accepted ($($contextProblems -join '; '))"

    New-CoreRoot -Path $txn.candidatePath -Version '0.2.2-rc.2'
    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journal
    $txn = Set-AutoUpgradeCandidateFingerprint -Record $txn
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$txn.candidateContentFingerprint)) 'core txn: candidate content frozen'

    $baseHost = [ordered]@{
        executable = (Join-Path $tmp 'bin\dsh.cmd'); version = '0.2.1-rc.2'; source = 'global-npm'
        packageJson = (Join-Path $live 'package.json'); packageRoot = $live
        nodeModulesRoot = (Join-Path $live 'node_modules'); node = 'C:\nodejs\node.exe'; pnpm = $null
    }
    $promotionHost = [ordered]@{
        executable = $baseHost.executable; version = '0.2.2-rc.2'; source = 'global-npm'
        packageJson = $baseHost.packageJson; packageRoot = $live
        nodeModulesRoot = $baseHost.nodeModulesRoot; node = $baseHost.node; pnpm = $null
    }
    $safeBaseHost = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $baseHost) -DshHome $tmp
    $evidence = [ordered]@{
        schemaVersion = 3; txnId = $txn.txnId; profile = $txn.profile
        targetKind = 'core'
        targetPackageRoot = ConvertTo-AutoUpgradeSafeValue -Value $live -DshHome $tmp
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        hostIdentity = $safeBaseHost; hostIdentityDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeBaseHost
        toolProbe = New-TestToolProbeMatrix -Record $txn -LivePath $live -V2
    }
    Write-TextAtomic -Path $evidencePath -Text ((ConvertTo-CanonicalJson -Value $evidence) + "`n")
    $txn = Complete-AutoUpgradeVerification -Record $txn -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $evidencePath -ReportHash (Get-FileHashHex -Path $evidencePath) `
        -HostDescriptor $baseHost -PromotionHostDescriptor $promotionHost
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$txn.promotionHostIdentityDigest)) 'core txn: promotion host identity recorded'
    Assert-True ($txn.promotionHostIdentityDigest -ne $txn.verificationHostIdentityDigest) 'core txn: promotion host is distinct from the base host'
    $plan = Get-AutoUpgradePromotePlan -Record $txn -HostDescriptor $baseHost
    Assert-True $plan.canExecute "core txn: verified candidate is promotable ($($plan.errors -join '; '))"
    Assert-True ($plan.steps[0] -match 'quarantine') 'core txn: plan uses the shared rename state machine'

    Set-Content -LiteralPath (Join-Path $live 'package.json') -NoNewline -Encoding utf8 -Value '{"name":"@deepseek-ai/dsh","version":"9.9.9"}'
    $stalePlan = Get-AutoUpgradePromotePlan -Record $txn -HostDescriptor $baseHost
    Assert-True (-not $stalePlan.canExecute) 'core txn: changed live package.json is rejected'
    Assert-Match (($stalePlan.errors -join '; ')) 'stale transaction' 'core txn: stale identity reports the live mismatch'
    New-CoreRoot -Path $live -Version '0.2.1-rc.2'

    $tampered = [ordered]@{}
    foreach ($key in $txn.Keys) { $tampered[$key] = $txn[$key] }
    $tampered.targetPackageRoot = Join-Path $tmp 'elsewhere\dsh'
    $tamperedProblems = @(Get-AutoUpgradeTransactionContextProblems -Record $tampered -DshHome $tmp -DataDir $data)
    Assert-True ($tamperedProblems.Count -gt 0) 'core txn: a moved package root fails context validation'

    Invoke-Promote -Record $txn -JournalPath $journal -HostDescriptor $baseHost
    Assert-Equal 'promoted' $txn.phase 'core txn: promoted'
    Assert-File (Join-Path $live 'package.json') '{"name":"@deepseek-ai/dsh","version":"0.2.2-rc.2"}' 'core txn: candidate packageRoot is live'
    Assert-File (Join-Path $txn.quarantinePath 'package.json') '{"name":"@deepseek-ai/dsh","version":"0.2.1-rc.2"}' 'core txn: original packageRoot is quarantined'
    $postOwnership = Get-AutoUpgradeFingerprintOwnership -Record $txn
    Assert-True ($postOwnership.quarantineMatchesBaseOwnership) 'core txn: quarantine matches the verified base ownership'

    $commitWithPromotion = Get-AutoUpgradeCommitPreflight -Record $txn -HostDescriptor $promotionHost
    Assert-True (($commitWithPromotion.problems -join '; ') -notmatch 'does not match the host that verified') `
        'core commit: the promoted host is compared with the promotion identity'
    $commitWithBase = Get-AutoUpgradeCommitPreflight -Record $txn -HostDescriptor $baseHost
    Assert-Match (($commitWithBase.problems -join '; ')) 'does not match the host that verified' `
        'core commit: the base host cannot authorize the promoted packageRoot'

    $revertRecord = [ordered]@{}
    foreach ($key in $txn.Keys) { $revertRecord[$key] = $txn[$key] }
    $revertRecord.kind = 'revert'
    $revertRecord.Remove('promotionHostIdentity')
    $revertRecord.Remove('promotionHostIdentityDigest')
    $revertRecord.Remove('verificationHostIdentity')
    $revertRecord.Remove('verificationHostIdentityDigest')
    $revertPreflight = Get-AutoUpgradeCommitPreflight -Record $revertRecord -HostDescriptor $promotionHost
    Assert-True (($revertPreflight.problems -join '; ') -notmatch 'no promotion host identity') `
        'core revert commit: a revert has no promotion identity and is not rejected for missing it'

    $corePaths = Get-AutoUpgradeExpectedArtifactPaths -Record ([ordered]@{
        targetKind = 'core'; txnId = $txnId; profile = 'web'; targetPackageRoot = $live
    }) -DshHome $tmp -DataDir $data
    Assert-Equal (Join-Path $data "shadow\$txnId\core\packageRoot") $corePaths.candidatePath 'core paths: upgrade candidate is target-aware'
    $revertPaths = Get-AutoUpgradeExpectedArtifactPaths -Record ([ordered]@{
        targetKind = 'core'; kind = 'revert'; revertOf = $txnId; txnId = 'core-revert-1'; profile = 'web'; targetPackageRoot = $live
    }) -DshHome $tmp -DataDir $data
    Assert-Equal (Join-Path $data "quarantine\$txnId\original") $revertPaths.candidatePath 'core paths: revert candidate is the source quarantine'
    Assert-Equal $live $revertPaths.livePath 'core paths: revert still targets the package root'

    $profile = [ordered]@{ schemaVersion = 4; targetKind = $null; txnId = 'legacy-1'; profile = 'web' }
    Assert-Equal 'profile' (Get-AutoUpgradeTargetKind -TargetKind ([string]$profile.targetKind)) 'target kind: legacy records remain profiles'
    $invalidKind = $null
    try { $null = Get-AutoUpgradeTargetKind -TargetKind 'runtime' } catch { $invalidKind = $_.Exception.Message }
    Assert-Match $invalidKind 'profile or core' 'target kind: unknown values fail closed'
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "FAIL: $failure" -ForegroundColor Red }
    Write-Host "FAIL target-aware transaction: $($script:Failures.Count) of $script:Assertions assertions" -ForegroundColor Red
    exit 1
}
Write-Host "PASS target-aware transaction: $script:Assertions assertions" -ForegroundColor Green
