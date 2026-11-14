# Core impact-domain selection and the v0.3 single policy.yml source.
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
    New-Item -ItemType Directory -Force -Path (Join-Path $profiles 'notes') | Out-Null

    $autoRoot = Join-Path $homeDir 'auto-upgrade'
    New-Item -ItemType Directory -Force -Path $autoRoot | Out-Null
    $policyPath = Join-Path $autoRoot 'policy.yml'
    $legacyPath = Join-Path $autoRoot 'config.json'
    Set-Content -LiteralPath $policyPath -Encoding utf8 -Value @'
schemaVersion: 1
coreImpact:
  skipProfiles:
    - coreprobe
rollout:
  batchSize: 3
  heartbeatSeconds: 7
  recovery: attention
'@

    $config = Get-AutoUpgradeConfig -DshHome $homeDir
    Assert-Equal 1 $config.schemaVersion 'T6-R0: policy schema version'
    Assert-Equal $policyPath $config.path 'T6-R0: policy.yml is the only user config path'
    Assert-Equal 'coreprobe' (@($config.coreImpact.skipProfiles) -join ',') 'T6-R0: skip list is read from policy.yml'
    Assert-Equal 3 $config.rollout.batchSize 'T6-R0: rollout batch size is read from policy.yml'
    Assert-Equal 7 $config.rollout.heartbeatSeconds 'T6-R0: heartbeat is read from policy.yml'
    Assert-Equal 'attention' $config.rollout.recovery 'T6-R0: recovery policy is explicit'

    $selection = Get-AutoUpgradeCoreImpactProfiles -DshHome $homeDir -TargetProfile 'web' -SkipProfiles @($config.coreImpact.skipProfiles)
    Assert-Equal 'headless' (@($selection.profiles | ForEach-Object name) -join ',') 'core-impact: shared profiles are included'
    Assert-Equal $false ([bool]($selection.profiles | Where-Object name -eq 'web')) 'core-impact: target profile is not duplicated'
    Assert-Equal $false ([bool]($selection.profiles | Where-Object name -eq 'desktop')) 'core-impact: desktop is excluded'
    Assert-Equal $false ([bool]($selection.profiles | Where-Object name -eq 'coreprobe')) 'core-impact: configured skip is excluded'
    Assert-Match (($selection.excluded | ConvertTo-Json -Compress)) 'desktop' 'core-impact: exclusion records desktop reason'
    Assert-Match (($selection.excluded | ConvertTo-Json -Compress)) 'coreprobe' 'core-impact: exclusion records skip reason'

    Assert-Equal 'web-boot' (Get-AutoUpgradeCoreImpactRuntime -Bundles @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app')) 'core-impact: web profile gets a boot probe'
    Assert-Equal 'config-only' (Get-AutoUpgradeCoreImpactRuntime -Bundles @('@deepseek-ai/dsh-base')) 'core-impact: headless profile is config-only'

    Remove-Item -LiteralPath $policyPath -Force
    $defaultConfig = Get-AutoUpgradeConfig -DshHome $homeDir
    Assert-Equal 0 (@($defaultConfig.coreImpact.skipProfiles).Count) 'T6-R0: missing policy means no skips'
    Assert-Equal 5 $defaultConfig.rollout.batchSize 'T6-R0: default batch size is five'
    Assert-Equal 5 $defaultConfig.rollout.heartbeatSeconds 'T6-R0: default heartbeat is explicit'
    Assert-Equal 'attention' $defaultConfig.rollout.recovery 'T6-R0: default recovery is ATTENTION'
    $defaultSelection = Get-AutoUpgradeCoreImpactProfiles -DshHome $homeDir -TargetProfile 'web'
    Assert-Equal 'coreprobe,headless' (@($defaultSelection.profiles | ForEach-Object name) -join ',') 'core-impact: default selection includes shared profiles'

    Set-Content -LiteralPath $legacyPath -Encoding utf8 -Value '{"schemaVersion":1,"coreImpact":{"skipProfiles":["coreprobe"]}}'
    $legacyThrew = $false
    try { $null = Get-AutoUpgradeConfig -DshHome $homeDir } catch { $legacyThrew = $true; $legacyMessage = $_.Exception.Message }
    Assert-True $legacyThrew 'T6-R0: legacy config.json is not silently accepted as a second source'
    Assert-Match $legacyMessage 'config\.json.*policy\.yml|policy\.yml.*config\.json' 'T6-R0: legacy config error names the migration target'
    Remove-Item -LiteralPath $legacyPath -Force

    Set-Content -LiteralPath $policyPath -Encoding utf8 -Value "coreImpact:`n  skipProfiles: ["
    $badYaml = $false
    try { $null = Get-AutoUpgradeConfig -DshHome $homeDir } catch { $badYaml = $true; $yamlMessage = $_.Exception.Message }
    Assert-True $badYaml 'T6-R0: malformed YAML fails closed'
    Assert-Match $yamlMessage 'policy\.yml|YAML|yaml' 'T6-R0: malformed YAML names the policy file'

    Set-Content -LiteralPath $policyPath -Encoding utf8 -Value "schemaVersion: 2`ncoreImpact:`n  skipProfiles: []"
    $badSchema = $false
    try { $null = Get-AutoUpgradeConfig -DshHome $homeDir } catch { $badSchema = $true }
    Assert-True $badSchema 'T6-R0: unsupported policy schema fails closed'

    Set-Content -LiteralPath $policyPath -Encoding utf8 -Value "coreImpact:`n  skipProfiles:`n    - '..\\escape'"
    $badProfile = $false
    try { $null = Get-AutoUpgradeConfig -DshHome $homeDir } catch { $badProfile = $true; $profileMessage = $_.Exception.Message }
    Assert-True $badProfile 'T6-R0: invalid skip profile fails closed'
    Assert-Match $profileMessage 'invalid profile name' 'T6-R0: invalid skip profile names the rule'

    foreach ($size in @(0, 6)) {
        Set-Content -LiteralPath $policyPath -Encoding utf8 -Value "rollout:`n  batchSize: $size"
        $badBatch = $false
        try { $null = Get-AutoUpgradeConfig -DshHome $homeDir } catch { $badBatch = $true; $batchMessage = $_.Exception.Message }
        Assert-True $badBatch "T6-R0: batchSize $size fails closed"
        Assert-Match $batchMessage 'batchSize.*1\.\.5|batchSize.*1.*5' "T6-R0: batchSize $size error names the allowed range"
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL core-impact: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS core-impact: $($script:Assertions) assertions"
