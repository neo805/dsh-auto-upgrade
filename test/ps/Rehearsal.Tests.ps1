# End-to-end rehearsal: verify (stub gates) -> switch -> restore, on a throwaway home.
# Run: pwsh -File test/ps/Rehearsal.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
. (Join-Path $PSScriptRoot 'ToolEvidenceFixture.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$fakePnpm = Join-Path $PSScriptRoot '..\fixtures\fake-pnpm-success.cmd'

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-rehearsal-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$profileDir = Join-Path $fixtureHome 'profiles\demo'
$pnpmLog = Join-Path $tmp 'pnpm-log.json'
New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
Set-Content -Path (Join-Path $profileDir 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value "- insert: []" -Encoding utf8

try {
    # ------------------------------------------------------------ verify through the real install path
    $env:FAKE_PNPM_LOG = $pnpmLog
    $v = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-PnpmCommand', $fakePnpm, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj = $v.json | ConvertFrom-Json
    $dbgCand = Join-Path $fixtureHome "auto-upgrade\shadow\$($vj.txnId)\home\profiles\demo"
    Assert-Equal 0 $v.code 'verify: exit 0'
    Assert-True $vj.ok 'verify: ok'
    Assert-Equal 'rehearsed' $vj.phase 'verify: fresh install stays rehearsed until staged tool A/B evidence is attached'
    Assert-True ($null -ne $vj.txnId) 'verify: txn id returned'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'verify: production untouched'
    Assert-True (Test-Path (Join-Path $fixtureHome "auto-upgrade\reports")) 'verify: report dir created'
    $candidateProfile = Join-Path $fixtureHome "auto-upgrade\shadow\$($vj.txnId)\home\profiles\demo"
    $installLog = Get-Content -LiteralPath $pnpmLog -Raw | ConvertFrom-Json
    Assert-Equal ([System.IO.Path]::GetFullPath($candidateProfile)) ([System.IO.Path]::GetFullPath([string]$installLog.cwd)) 'install: pnpm ran in the candidate profile'
    Assert-True (@($installLog.arguments) -contains 'install' -and @($installLog.arguments) -contains '--ignore-scripts' -and @($installLog.arguments) -contains '--prefer-offline') 'install: pnpm received the controlled arguments'
    Assert-Equal '1.1.0' (Get-Content -LiteralPath (Join-Path $candidateProfile 'package.json') -Raw | ConvertFrom-Json).dependencies.'demo-plugin' 'install: candidate manifest was rewritten'
    Assert-Match (Get-Content -LiteralPath (Join-Path $candidateProfile 'node_modules\demo-plugin\package.json') -Raw) '"version":"1\.1\.0"' 'install: package was materialised in the candidate'
    $candidateModules = Get-Content -LiteralPath (Join-Path $candidateProfile 'node_modules\.modules.yaml') -Raw | ConvertFrom-Json
    Assert-Equal ([System.IO.Path]::GetFullPath((Join-Path $profileDir 'node_modules\.pnpm'))) ([System.IO.Path]::GetFullPath([string]$candidateModules.virtualStoreDir)) 'install: pnpm virtual store points at the post-promotion profile'

    # ------------------------------------------------------------ switch without confirm is refused
    $refused = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj.txnId)
    Assert-Equal 3 $refused.code 'switch: confirmation required'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'switch: refused leaves live intact'

    # ------------------------------------------------------------ switch
    $evidence = New-TestToolAbEvidence -DshHome $fixtureHome -LivePath $profileDir -CandidatePath $candidateProfile -Name 'rehearsal-promote'
    $s = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj.txnId, '-Confirm', '-DshCommand', $stub, '-ToolProbePath', $evidence.Path)
    $sj = $s.json | ConvertFrom-Json
    Assert-Equal 0 $s.code 'switch: exit 0'
    Assert-Equal 'promoted' $sj.phase 'switch: phase promoted'
    Assert-Equal '1.1.0' (Get-Content -LiteralPath (Join-Path $profileDir 'package.json') -Raw | ConvertFrom-Json).dependencies.'demo-plugin' 'switch: live replaced by the installed candidate'
    $liveModules = Get-Content -LiteralPath (Join-Path $profileDir 'node_modules\.modules.yaml') -Raw | ConvertFrom-Json
    Assert-Equal ([System.IO.Path]::GetFullPath((Join-Path $profileDir 'node_modules\.pnpm'))) ([System.IO.Path]::GetFullPath([string]$liveModules.virtualStoreDir)) 'switch: pnpm virtual store remains valid after promotion'
    $quarantine = Join-Path $fixtureHome "auto-upgrade\quarantine\$($vj.txnId)\original"
    Assert-File (Join-Path $quarantine 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'switch: original quarantined'

    # ------------------------------------------------------------ restore
    $r = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $vj.txnId, '-DshCommand', $stub)
    $rj = $r.json | ConvertFrom-Json
    Assert-Equal 0 $r.code 'restore: exit 0'
    Assert-Equal 'rolled-back' $rj.phase 'restore: phase rolled-back'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'restore: live restored'

    # ------------------------------------------------------------ journal + entry file
    $journal = Join-Path $fixtureHome 'auto-upgrade\journal.jsonl'
    Assert-True (Test-Path $journal) 'journal: created'
    $text = Get-Content $journal -Raw
    Assert-True ($text -match 'promote\.quarantine') 'journal: promote step recorded'
    Assert-True ($text -match 'rollback\.restore') 'journal: rollback step recorded'
    $entry = Join-Path $fixtureHome 'AUTO-UPGRADE-START-HERE.md'
    Assert-True (Test-Path $entry) 'entry: written'
    Assert-True ((Get-Content $entry -Raw) -match '已恢复') 'entry: reflects restore'
} finally {
    Remove-Item Env:FAKE_PNPM_LOG -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL rehearsal: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS rehearsal: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
