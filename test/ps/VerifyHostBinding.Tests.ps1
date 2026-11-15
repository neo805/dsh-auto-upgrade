# T0: a verification host is part of the evidence, not ambient session state.
# Run: pwsh -File test/ps/VerifyHostBinding.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force

$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'

function New-HostFixture {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Version
    )

    $homePath = Join-Path $BasePath $Name
    $dependencies = Join-Path $homePath 'dsh-runtimes\dsh-primary-runtime\dependencies'
    $nodeHome = Join-Path $dependencies 'node'
    $nodeModulesRoot = Join-Path $nodeHome 'node_modules'
    $packageRoot = Join-Path $nodeModulesRoot '@deepseek-ai\dsh'
    $packageJson = Join-Path $packageRoot 'package.json'
    $binDir = Join-Path $nodeModulesRoot '.bin'
    $executable = Join-Path $binDir 'dsh.cmd'
    $node = Join-Path $nodeHome 'node.exe'
    $pnpm = Join-Path $dependencies 'pnpm\bin\pnpm.mjs'
    New-Item -ItemType Directory -Force -Path $packageRoot, $binDir, (Split-Path -Parent $pnpm) | Out-Null
    Set-Content -LiteralPath $packageJson -Value (@{ name = '@deepseek-ai/dsh'; version = $Version } | ConvertTo-Json -Compress) -Encoding utf8
    Set-Content -LiteralPath $executable -Value "@echo off`r`nexit /b 0`r`n" -Encoding ascii
    Set-Content -LiteralPath $node -Value '' -Encoding ascii
    Set-Content -LiteralPath $pnpm -Value '// pnpm placeholder' -Encoding utf8

    return [pscustomobject]@{
        home            = $homePath
        executable      = $executable
        version         = $Version
        source          = 'portable-runtime'
        packageJson     = $packageJson
        packageRoot     = $packageRoot
        nodeModulesRoot = $nodeModulesRoot
        node            = $node
        pnpm            = $pnpm
    }
}

function New-HostIdentityDocument {
    param([Parameter(Mandatory = $true)]$Descriptor)
    return [ordered]@{
        executable      = [string]$Descriptor.executable
        version         = [string]$Descriptor.version
        source          = [string]$Descriptor.source
        packageJson     = [string]$Descriptor.packageJson
        packageRoot     = [string]$Descriptor.packageRoot
        nodeModulesRoot = [string]$Descriptor.nodeModulesRoot
        node            = [string]$Descriptor.node
        pnpm            = [string]$Descriptor.pnpm
    }
}

function New-VerifiedRecord {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$HostDescriptor,
        [AllowNull()]$ReportHostDescriptor = $null
    )

    if ($null -eq $ReportHostDescriptor) { $ReportHostDescriptor = $HostDescriptor }

    $dataDir = Join-Path $DshHome 'auto-upgrade'
    $live = Join-Path $DshHome "profiles\$Name"
    $candidate = Join-Path $dataDir "shadow\t0$Name\home\profiles\$Name"
    $journal = Join-Path $dataDir 'journal.jsonl'
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"base","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"candidate","version":"1.1.0"}' -Encoding utf8

    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Name -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-12T13:00:00+08:00' -TxnId "t0-$Name"
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $reportPath = Join-Path $dataDir "reports\$Name-verification.json"
    $reportHostIdentity = ConvertTo-AutoUpgradeSafeValue -Value (New-HostIdentityDocument -Descriptor $ReportHostDescriptor) -DshHome $DshHome
    $verification = [ordered]@{
        schemaVersion      = 3
        txnId              = $record.txnId
        profile            = $record.profile
        gatePassed         = $true
        finalized          = $true
        evidenceComplete   = $true
        readyToPromote     = $true
        verificationLevel  = 'verified'
        hostIdentity       = $reportHostIdentity
    }
    $verification['hostIdentityDigest'] = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $verification['hostIdentity']
    $verification['toolProbe'] = New-TestToolProbeMatrix -Record $record -LivePath $live
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $verification) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal `
        -ReadyToPromote $true -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath) `
        -VerificationLevel 'verified' -HostDescriptor $HostDescriptor
    return $record
}

function New-PromotedRecord {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$HostDescriptor
    )

    $record = New-VerifiedRecord -Name $Name -DshHome $DshHome -HostDescriptor $HostDescriptor
    $journal = Join-Path (Join-Path $DshHome 'auto-upgrade') 'journal.jsonl'
    Invoke-Promote -Record $record -JournalPath $journal -HostDescriptor $HostDescriptor
    return $record
}

function Add-Attestation {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$HostDescriptor,
        [Parameter(Mandatory = $true)][string]$AttemptId
    )

    $gate = [pscustomobject]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
        note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
        durationMs = 1; error = $null; stdoutTail = $null; stderrTail = $null
        hostExecutable = [string]$HostDescriptor.executable
    }
    $reference = Write-AutoUpgradePostcheckAttestation -Record $Record -DshHome $DshHome `
        -Gate $gate -HostDescriptor $HostDescriptor -AttemptId $AttemptId -Now '2026-11-12T13:10:00+08:00'
    $journal = Join-Path (Join-Path $DshHome 'auto-upgrade') 'journal.jsonl'
    return (Add-AutoUpgradeAttestationReference -Record $Record -Reference $reference -JournalPath $journal)
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-verify-host-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    $complete = Get-Command Complete-AutoUpgradeVerification -CommandType Function
    $planner = Get-Command Get-AutoUpgradePromotePlan -CommandType Function
    Assert-True $complete.Parameters.ContainsKey('HostDescriptor') `
        'T0: Complete-AutoUpgradeVerification must bind the verification host'
    Assert-True $planner.Parameters.ContainsKey('HostDescriptor') `
        'T0: Get-AutoUpgradePromotePlan must compare the current host with the verified host'

    $hostA = New-HostFixture -BasePath $tmp -Name 'verify-host-a' -Version '12.4.1'
    $hostB = New-HostFixture -BasePath $tmp -Name 'verify-host-b' -Version '12.4.2'
    $expectedA = New-HostIdentityDocument -Descriptor $hostA
    $expectedB = New-HostIdentityDocument -Descriptor $hostB

    # A verification report must not be finalized under a different host descriptor.
    $mismatchHome = Join-Path $tmp 'mismatch-home'
    $mismatchRecord = $null
    $mismatchError = $null
    try {
        $mismatchRecord = New-VerifiedRecord -Name 'mismatch' -DshHome $mismatchHome -HostDescriptor $hostB -ReportHostDescriptor $hostA
    } catch {
        $mismatchError = $_.Exception.Message
    }
    Assert-True ($null -ne $mismatchError) 'T0: a report naming host A cannot be finalized with host B'
    Assert-Match ([string]$mismatchError) 'host|identity' 'T0: finalizer names the host mismatch'

    # The planner must reject a different current host before any promotion rename.
    $planHome = Join-Path $tmp 'plan-home'
    $verified = New-VerifiedRecord -Name 'plan' -DshHome $planHome -HostDescriptor $hostA
    $expectedSafeA = ConvertTo-AutoUpgradeSafeValue -Value $expectedA -DshHome $planHome
    Assert-Equal ([string]$expectedSafeA.packageRoot) ([string]$verified.verificationHostIdentity.packageRoot) `
        'T0: verified transaction persists the complete host identity'
    $planA = Get-AutoUpgradePromotePlan -Record $verified -HostDescriptor $hostA
    Assert-True ([bool]$planA.canExecute) "T0: the verified host can promote: $(@($planA.errors) -join '; ')"
    $planB = Get-AutoUpgradePromotePlan -Record $verified -HostDescriptor $hostB
    Assert-True (-not [bool]$planB.canExecute) 'T0: a different host is not promotable'
    Assert-Match (@($planB.errors) -join ';') 'host|identity|executable|version' `
        'T0: promotion refusal names the host identity'

    # Postcheck evidence produced by B must not be accepted for a transaction verified on A.
    $driftHome = Join-Path $tmp 'drift-home'
    $promoted = New-PromotedRecord -Name 'drift' -DshHome $driftHome -HostDescriptor $hostA
    $promoted = Add-Attestation -Record $promoted -DshHome $driftHome -HostDescriptor $hostB -AttemptId 't0-host-b'
    $driftEvidence = Test-AutoUpgradePostcheckEvidence -Record $promoted -HostDescriptor $hostB
    Assert-True (-not [bool]$driftEvidence.ok) `
        'T0: host-B postcheck evidence cannot complete a host-A verification'
    Assert-Match (@($driftEvidence.problems) -join ';') 'host|identity|executable|version' `
        'T0: postcheck refusal names the verified/current host difference'

    # Exercise the public Commit entry point: HTTP 200 on B must still leave the tx promoted.
    $commit = Invoke-Script @($switchScript, '-DshHome', $driftHome, '-TxnId', $promoted.txnId, `
            '-Commit', '-DshCommand', $hostB.executable)
    Assert-Equal 2 $commit.code 'T0: Commit rejects a host different from the verified host'
    Assert-Equal 'promoted' (Read-TransactionRecord -Path $promoted.recordPath).phase `
        'T0: refused Commit does not advance the transaction'
} finally {
    if ($env:AU_KEEP_TEST_TMP) { Write-Host "kept: $tmp" } else { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL verify-host-binding: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS verify-host-binding: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
