# CLI bootstrapping and unexpected-failure exit-code contracts.
# Run: pwsh -File test/ps/CliContract.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$scripts = [ordered]@{
    scan    = @{ Path = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'; Phase = 'SCANNING'; Args = @() }
    verify  = @{ Path = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'; Phase = 'VERIFY'; Args = @() }
    switch  = @{ Path = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'; Phase = 'SWITCH'; Args = @('-TxnId', 'T-MISSING', '-DryRun') }
    revert  = @{ Path = Join-Path $root 'scripts\Invoke-AutoUpgradeRevert.ps1'; Phase = 'REVERT'; Args = @('-TxnId', 'T-MISSING', '-DryRun') }
    restore = @{ Path = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'; Phase = 'RESTORE'; Args = @('-TxnId', 'T-MISSING', '-DryRun') }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-cli-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    # ------------------------------------------------------------ invalid homes stay inside the JSON contract
    $missingHome = Join-Path $tmp 'missing-home'
    foreach ($entry in $scripts.GetEnumerator()) {
        $run = Invoke-Script (@($entry.Value.Path, '-DshHome', $missingHome) + @($entry.Value.Args))
        Assert-Equal 1 $run.code "cli-home/$($entry.Key): invalid home exits 1"
        Assert-Equal 1 @($run.text.Trim() -split "`r?`n").Count "cli-home/$($entry.Key): stdout is exactly one line"
        $json = try { $run.json | ConvertFrom-Json } catch { $null }
        Assert-True ($null -ne $json) "cli-home/$($entry.Key): stdout is parseable JSON"
        if ($null -eq $json) { continue }
        Assert-Equal $false ([bool]$json.ok) "cli-home/$($entry.Key): result is not ok"
        Assert-Equal $entry.Value.Phase ([string]$json.phase) "cli-home/$($entry.Key): phase identifies the CLI"
        Assert-Equal 'invalid-home' ([string]$json.status) "cli-home/$($entry.Key): status is structured"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$json.error)) "cli-home/$($entry.Key): error is present"
        Assert-True (-not $run.text.Contains($missingHome)) "cli-home/$($entry.Key): raw invalid path is not echoed"
        Assert-True (-not (Test-Path -LiteralPath $missingHome)) "cli-home/$($entry.Key): invalid home is never created"
    }

    # Explicit whitespace is not an omitted parameter. It must never fall back
    # to a valid DSH_HOME and accidentally operate on the real production home.
    $oldDshHome = $env:DSH_HOME
    try {
        $blankValues = @(
            @{ Name = 'empty'; Value = '' },
            @{ Name = 'space'; Value = ' ' },
            @{ Name = 'tab'; Value = "`t" }
        )
        foreach ($blank in $blankValues) {
            foreach ($entry in $scripts.GetEnumerator()) {
                $sentinelHome = Join-Path $tmp ("blank-$($blank.Name)-$($entry.Key)")
                New-Item -ItemType Directory -Force -Path $sentinelHome | Out-Null
                Set-Content -LiteralPath (Join-Path $sentinelHome 'sentinel.txt') -Value 'do-not-touch' -Encoding utf8
                $env:DSH_HOME = $sentinelHome
                $run = Invoke-Script (@($entry.Value.Path, '-DshHome', $blank.Value) + @($entry.Value.Args))
                $label = "cli-blank-home/$($blank.Name)/$($entry.Key)"
                Assert-Equal 1 $run.code "$label`: explicit blank exits 1"
                Assert-Equal 1 @($run.text.Trim() -split "`r?`n").Count "$label`: stdout is exactly one line"
                $json = try { $run.json | ConvertFrom-Json } catch { $null }
                Assert-True ($null -ne $json) "$label`: stdout is parseable JSON"
                if ($null -ne $json) {
                    Assert-Equal $false ([bool]$json.ok) "$label`: result is not ok"
                    Assert-Equal 'invalid-home' ([string]$json.status) "$label`: explicit blank is invalid-home"
                    Assert-Equal $entry.Value.Phase ([string]$json.phase) "$label`: phase identifies the CLI"
                }
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $sentinelHome 'auto-upgrade'))) "$label`: environment home is untouched"
            }
        }
    }
    finally {
        $env:DSH_HOME = $oldDshHome
    }

    # ------------------------------------------------------------ unreadable transaction is an unexpected fault
    $corruptHome = Join-Path $tmp 'corrupt-home'
    $corruptTx = Join-Path $corruptHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $corruptTx | Out-Null
    Set-Content -LiteralPath (Join-Path $corruptTx 'T-BAD.json') -Value '{bad-json' -Encoding utf8
    foreach ($name in @('switch', 'revert', 'restore')) {
        $entry = $scripts[$name]
        $run = Invoke-Script (@($entry.Path, '-DshHome', $corruptHome, '-TxnId', 'T-BAD', '-DryRun'))
        Assert-Equal 1 $run.code "cli-unexpected/${name}: corrupt transaction exits 1"
        $json = try { $run.json | ConvertFrom-Json } catch { $null }
        Assert-True ($null -ne $json) "cli-unexpected/${name}: stdout is parseable JSON"
        if ($null -eq $json) { continue }
        Assert-Equal $false ([bool]$json.ok) "cli-unexpected/${name}: corrupt transaction is not ok"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$json.error)) "cli-unexpected/${name}: corrupt transaction error is structured"
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL cli-contract: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS cli-contract: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
