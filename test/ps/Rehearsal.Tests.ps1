# End-to-end rehearsal: verify (stub gates) -> switch -> restore, on a throwaway home.
# Run: pwsh -File test/ps/Rehearsal.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-dsh.cmd'

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-rehearsal-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$profileDir = Join-Path $fixtureHome 'profiles\demo'
$candidate = Join-Path $tmp 'candidate'
New-Item -ItemType Directory -Force -Path $profileDir, $candidate | Out-Null
Set-Content -Path (Join-Path $profileDir 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value "- insert: []" -Encoding utf8
Set-Content -Path (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
Set-Content -Path (Join-Path $candidate 'cordis.patch.yml') -Value "- insert: []" -Encoding utf8
New-Item -ItemType Directory -Force -Path (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
Set-Content -Path (Join-Path $candidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8

try {
    # ------------------------------------------------------------ verify
    $v = Invoke-Script @($verifyScript, '-DshHome', $fixtureHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $candidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj = $v.json | ConvertFrom-Json
    Assert-Equal 0 $v.code 'verify: exit 0'
    Assert-True $vj.ok 'verify: ok'
    Assert-Equal 'verified' $vj.phase 'verify: phase verified'
    Assert-True ($null -ne $vj.txnId) 'verify: txn id returned'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'verify: production untouched'
    Assert-True (Test-Path (Join-Path $fixtureHome "auto-upgrade\reports")) 'verify: report dir created'

    # ------------------------------------------------------------ switch without confirm is refused
    $refused = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj.txnId)
    Assert-Equal 3 $refused.code 'switch: confirmation required'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'switch: refused leaves live intact'

    # ------------------------------------------------------------ switch
    $s = Invoke-Script @($switchScript, '-DshHome', $fixtureHome, '-TxnId', $vj.txnId, '-Confirm')
    $sj = $s.json | ConvertFrom-Json
    Assert-Equal 0 $s.code 'switch: exit 0'
    Assert-Equal 'promoted' $sj.phase 'switch: phase promoted'
    Assert-File (Join-Path $profileDir 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' 'switch: live replaced'
    $quarantine = Join-Path $fixtureHome "auto-upgrade\quarantine\$($vj.txnId)\original"
    Assert-File (Join-Path $quarantine 'package.json') '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' 'switch: original quarantined'

    # ------------------------------------------------------------ restore
    $r = Invoke-Script @($restoreScript, '-DshHome', $fixtureHome, '-TxnId', $vj.txnId)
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
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL rehearsal: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS rehearsal: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
