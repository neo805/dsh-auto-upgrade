# Core impact-domain selection: all shared profiles by default, config may skip some.
# Run: pwsh -File test/ps/CoreImpact.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host "FAIL: core module not found at $modulePath" -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-core-impact-' + [guid]::NewGuid().ToString('n'))

try {
    $homeDir = Join-Path $tmp 'home'
    $profiles = Join-Path $homeDir 'profiles'
    foreach ($name in @('web', 'headless', 'desktop', 'coreprobe', 'node_modules')) {
        $dir = Join-Path $profiles $name
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'package.json') -Encoding utf8 -Value (@{
                name = $name
                dsh = @{ profile = @{ bundles = @('@deepseek-ai/dsh-base') } }
            } | ConvertTo-Json -Depth 6)
    }
    # A directory that merely exists under profiles/ is not a profile.
    New-Item -ItemType Directory -Force -Path (Join-Path $profiles 'notes') | Out-Null

    $configPath = Join-Path $homeDir 'auto-upgrade\config.json'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $configPath) | Out-Null
    Set-Content -LiteralPath $configPath -Encoding utf8 -Value (@{
            schemaVersion = 1
            coreImpact = @{ skipProfiles = @('coreprobe') }
        } | ConvertTo-Json -Depth 6)

    $config = Get-AutoUpgradeConfig -DshHome $homeDir
    Assert-Equal 1 $config.schemaVersion 'core-impact: config schema version'
    Assert-Equal 'coreprobe' (@($config.coreImpact.skipProfiles) -join ',') 'core-impact: skip list is read'

    $selection = Get-AutoUpgradeCoreImpactProfiles -DshHome $homeDir -TargetProfile 'web' -SkipProfiles @($config.coreImpact.skipProfiles)
    Assert-Equal 'headless' (@($selection.profiles | ForEach-Object name) -join ',') 'core-impact: shared profiles are included'
    Assert-Equal $false ([bool]($selection.profiles | Where-Object name -eq 'web')) 'core-impact: target profile is not duplicated'
    Assert-Equal $false ([bool]($selection.profiles | Where-Object name -eq 'desktop')) 'core-impact: desktop is excluded'
    Assert-Equal $false ([bool]($selection.profiles | Where-Object name -eq 'coreprobe')) 'core-impact: configured skip is excluded'
    Assert-Match (($selection.excluded | ConvertTo-Json -Compress)) 'desktop' 'core-impact: exclusion records desktop reason'
    Assert-Match (($selection.excluded | ConvertTo-Json -Compress)) 'coreprobe' 'core-impact: exclusion records skip reason'

    Assert-Equal 'web-boot' (Get-AutoUpgradeCoreImpactRuntime -Bundles @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app')) 'core-impact: web profile gets a boot probe'
    Assert-Equal 'config-only' (Get-AutoUpgradeCoreImpactRuntime -Bundles @('@deepseek-ai/dsh-base')) 'core-impact: headless profile is config-only'

    # Missing config is the normal case: no skip list, all shared profiles still included.
    Remove-Item -LiteralPath $configPath -Force
    $defaultConfig = Get-AutoUpgradeConfig -DshHome $homeDir
    Assert-Equal 0 (@($defaultConfig.coreImpact.skipProfiles).Count) 'core-impact: missing config means no skips'
    $defaultSelection = Get-AutoUpgradeCoreImpactProfiles -DshHome $homeDir -TargetProfile 'web'
    Assert-Equal 'coreprobe,headless' (@($defaultSelection.profiles | ForEach-Object name) -join ',') 'core-impact: default selection includes shared profiles'

    # A malformed skip entry must fail closed, not silently weaken the impact domain.
    Set-Content -LiteralPath $configPath -Encoding utf8 -Value '{"schemaVersion":1,"coreImpact":{"skipProfiles":["..\\escape"]}}'
    $threw = $false
    try { $null = Get-AutoUpgradeConfig -DshHome $homeDir } catch { $threw = $true; $message = $_.Exception.Message }
    Assert-True $threw 'core-impact: invalid skip profile fails closed'
    Assert-Match $message 'invalid profile name' 'core-impact: invalid skip profile names the rule'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL core-impact: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS core-impact: $($script:Assertions) assertions"
