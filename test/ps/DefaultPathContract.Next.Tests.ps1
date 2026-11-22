# N9 M2 runbook contract: the documented core path must be a completable live-activation chain.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$skillPath = Join-Path $PSScriptRoot '..\..\skills\dsh-auto-upgrade-apply\SKILL.md'
$text = Get-Content -LiteralPath $skillPath -Raw
$coreMatch = [regex]::Match($text, '(?ms)^### Core 目标\s*$(?<body>.*?)(?=^### |\z)')
Assert-True $coreMatch.Success 'default-core: runbook has an explicit Core target section instead of one ambiguous command chain'
if ($coreMatch.Success) {
    $core = $coreMatch.Groups['body'].Value
    Assert-Match $core 'Invoke-AutoUpgradeSwitch\.ps1[^\r\n]*-Confirm[^\r\n]*-Postcheck' 'default-core: promoted candidate first produces the required postcheck evidence'
    Assert-Match $core 'Invoke-AutoUpgradeSupervisor\.ps1[^\r\n]*-Kind live[^\r\n]*-Start[^\r\n]*-Confirm' 'default-core: default commands invoke the real baseline/batch/final supervisor'
    Assert-True ($core -notmatch 'Invoke-AutoUpgradeSwitch\.ps1[^\r\n]*-Commit') 'default-core: no direct Switch -Commit dead-end after the live supervisor route'
    Assert-True ($core -notmatch '-StagedActivation') 'default-core: legacy candidate-overlay staging is not the default live activation route'
}
Assert-Match $text 'tool-ab-v2' 'default-core: current tool protocol is documented'
Assert-True ($text -notmatch 'tool-ab-v1') 'default-core: stale tool-ab-v1 instructions are removed from the current runbook'

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL default-path-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS default-path-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
