#requires -Version 7.0
<#
.SYNOPSIS
    Re-verifying a frozen candidate with the tool A/B matrix must not dead-end on the guard.
.DESCRIPTION
    The documented chain is: Verify (rehearsed) -> build plan -> run the two probes -> re-Verify
    with -SkipInstall -CandidatePath + -ToolProbePath. The first Verify leaves a non-terminal
    transaction, so the lifecycle guard used to reject the second one and operators had to copy
    the candidate and run Restore by hand. A matrix re-verification of the *same bytes* now
    supersedes that rehearsed record (it never touched live). Anything else must stay untouched.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force

function New-SupersedeFixture {
    param(
        [string]$Name,
        [string]$Profile = 'web',
        [string]$Plugin = 'dsh-excel-chat',
        [string]$Spec = '0.45.0',
        [string]$Phase = 'rehearsed'
    )
    $homeDir = Join-Path ([System.IO.Path]::GetTempPath()) ('au-supersede-' + [guid]::NewGuid().ToString('n'))
    $dataDir = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir "profiles\$Profile"
    $candidate = Join-Path $dataDir "shadow\$Name\home\profiles\$Profile"
    New-Item -ItemType Directory -Force -Path $live, $candidate, (Join-Path $dataDir 'tx') | Out-Null
    foreach ($dir in @($live, $candidate)) {
        Set-Content -LiteralPath (Join-Path $dir 'package.json') -Value '{"name":"fixture-profile","private":true}' -Encoding utf8
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'node_modules\@fixture\plugin') | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'node_modules\@fixture\plugin\index.js') -Value 'module.exports = 1;' -Encoding utf8
    }
    $journal = Join-Path $dataDir 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Profile -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-29T00:00:00Z' -TxnId $Name
    $record.target = [ordered]@{ plugin = $Plugin; requestedSpec = $Spec; sourceKind = 'npm'; installedVersion = '0.43.0' }
    $record = Set-AutoUpgradePhase -Record $record -Phase $Phase -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    [pscustomobject]@{
        Home = $homeDir; DataDir = $dataDir; Candidate = $candidate; Live = $live
        Journal = $journal; Record = $record
    }
}

try {
    # 1. The same bytes, profile, plugin and spec are superseded.
    $fixture = New-SupersedeFixture -Name 'web-supersede-1'
    try {
        $result = Resolve-AutoUpgradeSupersededRehearsal -DataDir $fixture.DataDir -Profile 'web' `
            -Plugin 'dsh-excel-chat' -Spec '0.45.0' -CandidatePath $fixture.Candidate -StateOwner $null
        Assert-True ([bool]$result.superseded) 'same frozen candidate supersedes the rehearsed transaction'
        Assert-Equal 'web-supersede-1' ([string]$result.txnId) 'the superseded transaction is reported'
        $closed = Get-Content -LiteralPath (Join-Path $fixture.DataDir 'tx\web-supersede-1.json') -Raw | ConvertFrom-Json
        Assert-Equal 'aborted' ([string]$closed.phase) 'the rehearsed record becomes terminal'
        Assert-Equal 'superseded' ([string]$closed.terminalOutcome) 'the terminal outcome records why'
        Assert-True (@($closed.steps | Where-Object { $_.step -eq 'superseded' }).Count -ge 1) 'a superseded step is recorded'
        Assert-True ((@($closed.error) -join '') -match 'tool A/B') 'the reason names the tool A/B re-verification'
        Assert-Equal 0 (@($result.lifecycle.problems).Count) 'the guard is clear after superseding'
    } finally {
        if (Test-Path -LiteralPath $fixture.Home) { try { [System.IO.Directory]::Delete($fixture.Home, $true) } catch { } }
    }

    # 2. A different spec must not be closed by a re-verification of another upgrade.
    $fixture = New-SupersedeFixture -Name 'web-supersede-2'
    try {
        $result = Resolve-AutoUpgradeSupersededRehearsal -DataDir $fixture.DataDir -Profile 'web' `
            -Plugin 'dsh-excel-chat' -Spec '0.46.0' -CandidatePath $fixture.Candidate -StateOwner $null
        Assert-True (-not [bool]$result.superseded) 'a different spec is left alone'
        $still = Get-Content -LiteralPath (Join-Path $fixture.DataDir 'tx\web-supersede-2.json') -Raw | ConvertFrom-Json
        Assert-Equal 'rehearsed' ([string]$still.phase) 'the untouched record keeps its phase'
        Assert-True (@($result.lifecycle.problems).Count -gt 0) 'the guard still reports the active transaction'
    } finally {
        if (Test-Path -LiteralPath $fixture.Home) { try { [System.IO.Directory]::Delete($fixture.Home, $true) } catch { } }
    }

    # 3. Different candidate bytes are not the same artifact.
    $fixture = New-SupersedeFixture -Name 'web-supersede-3'
    try {
        $other = Join-Path $fixture.Home 'other-candidate'
        Copy-Item -LiteralPath $fixture.Candidate -Destination $other -Recurse -Force
        Add-Content -LiteralPath (Join-Path $other 'node_modules\@fixture\plugin\index.js') -Value '// changed'
        $result = Resolve-AutoUpgradeSupersededRehearsal -DataDir $fixture.DataDir -Profile 'web' `
            -Plugin 'dsh-excel-chat' -Spec '0.45.0' -CandidatePath $other -StateOwner $null
        Assert-True (-not [bool]$result.superseded) 'changed candidate bytes are not superseded'
    } finally {
        if (Test-Path -LiteralPath $fixture.Home) { try { [System.IO.Directory]::Delete($fixture.Home, $true) } catch { } }
    }

    # 4. A verified record (already terminal for the guard's purposes) is never rewound.
    $fixture = New-SupersedeFixture -Name 'web-supersede-4' -Phase 'staged'
    try {
        $result = Resolve-AutoUpgradeSupersededRehearsal -DataDir $fixture.DataDir -Profile 'web' `
            -Plugin 'dsh-excel-chat' -Spec '0.45.0' -CandidatePath $fixture.Candidate -StateOwner $null
        Assert-True (-not [bool]$result.superseded) 'a non-rehearsed record is not superseded'
    } finally {
        if (Test-Path -LiteralPath $fixture.Home) { try { [System.IO.Directory]::Delete($fixture.Home, $true) } catch { } }
    }
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL transaction-supersede: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS transaction-supersede: $($script:Assertions) assertions"
exit 0
