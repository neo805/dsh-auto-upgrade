# Core candidate node requirement is read from the target manifest, not hardcoded.
# Run: pwsh -File test/ps/CoreEngine.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-core-engine-' + [guid]::NewGuid().ToString('n'))

try {
    $homeDir = Join-Path $tmp 'home'
    $live = Join-Path $homeDir 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $live | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '[]' -Encoding utf8

    $candidate = Join-Path $tmp 'candidate'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidate 'lib'), (Join-Path $candidate 'node_modules\@deepseek-ai\cordis') | Out-Null
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"@deepseek-ai/dsh","version":"9.9.9","dependencies":{},"engines":{"node":">=99.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'lib\bin.js') -Value '// fixture' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\@deepseek-ai\cordis\package.json') -Value '{"name":"@deepseek-ai/cordis","version":"9.9.9"}' -Encoding utf8

    $run = Invoke-Script @($verifyScript, '-DshHome', $homeDir, '-Profile', 'demo', '-TargetType', 'Core', '-Plugin', '@deepseek-ai/dsh', '-Spec', '9.9.9', '-CandidatePath', $candidate, '-SkipInstall', '-NoBoot')
    $json = $run.json | ConvertFrom-Json
    Assert-Equal 2 $run.code 'core-engine: unsatisfied target range exits as a failed candidate'
    Assert-Equal $false ([bool]$json.ok) 'core-engine: result is not ok'
    Assert-Match ([string]$json.error) 'requires node.*>=99\.0\.0' 'core-engine: failure names the target range and resolved node'
    Assert-Match ([string]$json.error) 'resolved node reports' 'core-engine: failure includes the resolved node version'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL core-engine: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS core-engine: $($script:Assertions) assertions"