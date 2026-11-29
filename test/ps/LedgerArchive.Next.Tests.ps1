#requires -Version 7.0
<#
.SYNOPSIS
    Historical ledgers can be archived without touching live control files.
.DESCRIPTION
    A fresh exercise must not be able to read the previous exercise's hand-offs (a 0.17.0 run
    reused the 0.45.0 notes). This covers the mover that makes that possible: it moves evidence
    out of <home>/auto-upgrade, keeps policy/state/locks/scripts, and refuses while a resumable
    transaction still exists.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$projectVersion = [string](Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json).version

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-ledger-' + [guid]::NewGuid().ToString('n'))
$script = Join-Path $root 'scripts\Move-AutoUpgradeLedger.ps1'

function New-LedgerFixture {
    param([string]$HomePath)
    $data = Join-Path $HomePath 'auto-upgrade'
    foreach ($dir in @('tx', 'reports', 'shadow', 'scripts', 'locks', 'probe-genui-182902')) {
        New-Item -ItemType Directory -Force -Path (Join-Path $data $dir) | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $data 'policy.yml') -Value 'schemaVersion: 1' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data '.scripts-version') -Value "$projectVersion source" -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'scripts\Invoke-AutoUpgradeScan.ps1') -Value '# scan' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'state.json') -Value '{"schemaVersion":1,"phase":"IDLE","activeTransaction":null}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'journal.jsonl') -Value '{"step":"scan"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'reports\20260101-000000-scan.md') -Value '# report' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'tx\web-20260101000000-aaaaaa.json') -Value '{"phase":"committed"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'PROMOTE-excel-0450-HANDOFF.md') -Value '# handoff' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'chain-excel-0450.ps1') -Value '# chain' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data 'probe-genui-182902\plan.json') -Value '{}' -Encoding utf8
    return $data
}

try {
    $homePath = Join-Path $tmp 'home'
    $data = New-LedgerFixture -HomePath $homePath
    $archive = Join-Path $tmp 'archive'

    $run = Invoke-Script -Arguments @($script, '-DshHome', $homePath, '-Destination', $archive)
    $payload = $null
    try { $payload = $run.text.Trim() | ConvertFrom-Json } catch { $payload = $null }
    Assert-Equal 0 $run.code "archiver exits 0 ($($run.text))"
    Assert-True ($null -ne $payload -and $payload.ok) 'archiver reports ok'
    Assert-Equal $archive ([string]$payload.destination) 'archiver reports the destination'
    foreach ($name in @('tx', 'reports', 'shadow', 'journal.jsonl', 'PROMOTE-excel-0450-HANDOFF.md', 'chain-excel-0450.ps1', 'probe-genui-182902')) {
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $data $name))) "$name left the data directory"
        Assert-True (Test-Path -LiteralPath (Join-Path $archive $name)) "$name arrived in the archive"
    }
    foreach ($name in @('policy.yml', 'state.json', '.scripts-version', 'scripts', 'locks')) {
        Assert-True (Test-Path -LiteralPath (Join-Path $data $name)) "$name stays in the data directory"
    }

    # A second run with a resumable transaction must refuse and move nothing.
    $home2 = Join-Path $tmp 'home2'
    $data2 = New-LedgerFixture -HomePath $home2
    Set-Content -LiteralPath (Join-Path $data2 'state.json') -Value '{"schemaVersion":1,"phase":"STAGED","activeTransaction":"web-20260101000000-bbbbbb"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $data2 'tx\web-20260101000000-bbbbbb.json') -Value '{"phase":"staged"}' -Encoding utf8
    $refuse = Invoke-Script -Arguments @($script, '-DshHome', $home2, '-Destination', (Join-Path $tmp 'archive2'))
    Assert-Equal 3 $refuse.code 'archiver refuses while a transaction is resumable'
    Assert-True (Test-Path -LiteralPath (Join-Path $data2 'reports')) 'refusal leaves the ledger in place'
    Assert-True ($refuse.text -match 'resumable') 'refusal explains why'

    # -WhatIf must not move anything.
    $home3 = Join-Path $tmp 'home3'
    $data3 = New-LedgerFixture -HomePath $home3
    $whatIf = Invoke-Script -Arguments @($script, '-DshHome', $home3, '-Destination', (Join-Path $tmp 'archive3'), '-WhatIf')
    Assert-Equal 0 $whatIf.code 'whatif exits 0'
    Assert-True (Test-Path -LiteralPath (Join-Path $data3 'reports')) 'whatif leaves the ledger in place'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    if (Test-Path -LiteralPath $tmp) { try { [System.IO.Directory]::Delete($tmp, $true) } catch { } }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL ledger-archive: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS ledger-archive: $($script:Assertions) assertions"
exit 0
