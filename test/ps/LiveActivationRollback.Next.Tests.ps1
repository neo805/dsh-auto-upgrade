#requires -Version 7.0
<#
.SYNOPSIS
    NEXT-STAGE red tests for baseline RollbackCore failure handling.
.DESCRIPTION
    Pure in-memory Web LiveActivation fixtures. No real Host, Desktop, profile, or production
    file is touched. A failed or throwing RollbackCore must never be reported as rolled-back,
    and its original failure reason must survive in the structured result.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

function Invoke-Behavior {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { Assert-True $false "$Name threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)" }
}

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.LiveActivation.psm1') -Force -ErrorAction Stop

function Invoke-NextBaselineRollbackFailure {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('return-failure', 'throw')][string]$Mode
    )
    $state = @{
        Mode = $Mode
        RollbackCalls = 0
        BaselineProbeCalls = 0
    }
    $commit = {
        param($Context)
        return @{ ok = $true; disabledEntryIds = @() }
    }
    $stop = {
        param($Context)
        return @{ ok = $true; pid = 4242 }
    }
    $start = {
        param($Context)
        return @{ ok = $true; pid = 4242; port = 39124 }
    }
    $probe = {
        param($Context)
        if ([string]$Context.phase -eq 'baseline') {
            $state.BaselineProbeCalls++
            return @{ ok = $false; failedBundles = @(); error = 'controlled all-disabled baseline probe failure' }
        }
        return @{ ok = $true; failedBundles = @(); entries = @() }
    }.GetNewClosure()
    $rollback = {
        param($Context)
        $state.RollbackCalls++
        if ($state.Mode -eq 'throw') {
            throw 'injected RollbackCore transport exception'
        }
        return @{ ok = $false; error = 'injected RollbackCore returned failure' }
    }.GetNewClosure()
    $detect = {
        param($Context)
        return @{ detected = $false; foreign = $false; ownedByRollout = $false }
    }

    $result = Invoke-AutoUpgradeLiveStagedActivation `
        -ConfigText "- id: alpha-entry`n  name: alpha-plugin`n" `
        -Bundles @('alpha-plugin') -BatchSize 1 `
        -CommitEnabledSet $commit -StopHost $stop -StartHost $start -ProbeHost $probe `
        -RollbackCore $rollback -DetectConcurrentHost $detect
    return [pscustomobject]@{ Result = $result; State = $state }
}

function Assert-NextRollbackNotSuccessful {
    param(
        [Parameter(Mandatory = $true)]$Case,
        [Parameter(Mandatory = $true)][string]$ExpectedReason
    )
    $result = $Case.Result
    Assert-Equal 1 $Case.State.BaselineProbeCalls 'the failing all-disabled baseline probe was actually exercised'
    Assert-Equal 1 $Case.State.RollbackCalls 'baseline failure invoked RollbackCore exactly once'
    $terminal = if ($null -eq $result) { $null } else { [string]$result.terminal }
    Assert-True ($terminal -in @('rollback-failed', 'attention')) `
        "RollbackCore failure must end in rollback-failed or attention, never rolled-back (actual terminal: $terminal)"
    $json = if ($null -eq $result) { '' } else { ConvertTo-Json -InputObject $result -Depth 10 -Compress }
    Assert-Match $json ([regex]::Escape($ExpectedReason)) `
        "the terminal result preserves the RollbackCore failure reason (actual result: $json)"
}

Invoke-Behavior 'NEXT-STAGE baseline RollbackCore ok=false cannot become rolled-back' {
    $case = Invoke-NextBaselineRollbackFailure -Mode return-failure
    Assert-NextRollbackNotSuccessful -Case $case -ExpectedReason 'injected RollbackCore returned failure'
}

Invoke-Behavior 'NEXT-STAGE baseline RollbackCore exception becomes attention with reason' {
    $case = Invoke-NextBaselineRollbackFailure -Mode throw
    Assert-NextRollbackNotSuccessful -Case $case -ExpectedReason 'injected RollbackCore transport exception'
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL live-activation-rollback-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS live-activation-rollback-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
