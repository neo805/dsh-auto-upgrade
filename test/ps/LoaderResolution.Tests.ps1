# ASCII-only. Exercises static loader-name resolution: a preset override or agent preset that
# names a module subpath the target core no longer exports must be provable before any host is
# booted, while nested display labels (`name:` under models/presets) must never be treated as
# loader modules.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath))
$module = Join-Path $root 'scripts\lib\AutoUpgrade.LoaderResolution.psm1'
$failures = 0
function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ("$Expected" -ne "$Actual") { $script:failures++; Write-Host "FAIL: $Message (expected '$Expected' actual '$Actual')" -ForegroundColor Red }
}
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { $script:failures++; Write-Host "FAIL: $Message" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('au-loaderes-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$profileDir = Join-Path $work 'profile'
$coreDir = Join-Path $work 'core'
$null = New-Item -ItemType Directory -Path (Join-Path $profileDir 'node_modules\alpha-plugin\presets\alpha\plugins') -Force
$null = New-Item -ItemType Directory -Path (Join-Path $coreDir 'node_modules\@deepseek-ai\dsh-persona') -Force
$null = New-Item -ItemType Directory -Path (Join-Path $coreDir 'node_modules\@deepseek-ai\dsh-tool-subagent-control') -Force

@'
{ "name": "fixture-profile", "dsh": { "profile": { "bundles": ["alpha-plugin", "beta-plugin"] } } }
'@ | Set-Content -LiteralPath (Join-Path $profileDir 'package.json') -Encoding UTF8
@'
{ "name": "alpha-plugin", "version": "2.0.0", "exports": { ".": "./index.js", "./presets/*": "./presets/*" } }
'@ | Set-Content -LiteralPath (Join-Path $profileDir 'node_modules\alpha-plugin\package.json') -Encoding UTF8
'export {};' | Set-Content -LiteralPath (Join-Path $profileDir 'node_modules\alpha-plugin\index.js') -Encoding UTF8
'export {};' | Set-Content -LiteralPath (Join-Path $profileDir 'node_modules\alpha-plugin\presets\alpha\plugins\local.js') -Encoding UTF8
@'
- id: persona
  name: '@deepseek-ai/dsh-persona'
- id: local
  name: 'alpha-plugin/presets/alpha/plugins/local.js'
- id: group
  name: cordis:group
'@ | Set-Content -LiteralPath (Join-Path $profileDir 'node_modules\alpha-plugin\presets\alpha\agent.cordis.yml') -Encoding UTF8
@'
{ "name": "@deepseek-ai/dsh-persona", "version": "0.2.2-rc.3", "exports": { ".": "./index.js" } }
'@ | Set-Content -LiteralPath (Join-Path $coreDir 'node_modules\@deepseek-ai\dsh-persona\package.json') -Encoding UTF8
'export {};' | Set-Content -LiteralPath (Join-Path $coreDir 'node_modules\@deepseek-ai\dsh-persona\index.js') -Encoding UTF8
@'
{ "name": "@deepseek-ai/dsh-tool-subagent-control", "version": "0.2.2-rc.3", "exports": { ".": "./index.js" } }
'@ | Set-Content -LiteralPath (Join-Path $coreDir 'node_modules\@deepseek-ai\dsh-tool-subagent-control\package.json') -Encoding UTF8
'export {};' | Set-Content -LiteralPath (Join-Path $coreDir 'node_modules\@deepseek-ai\dsh-tool-subagent-control\index.js') -Encoding UTF8

$patchPath = Join-Path $profileDir 'cordis.patch.yml'
@'
# host-plane patch: the model display name below is not a loader module
- insert: []
- id: llm-fixture
  name: '@deepseek-ai/dsh-persona'
  config:
    models:
      - id: m1
        name: Display Only
'@ | Set-Content -LiteralPath $patchPath -Encoding UTF8

Import-Module $module -Force

$clean = Resolve-AutoUpgradeLoaderReferences -ProfilePath $profileDir -CorePath $coreDir
Assert-True ([bool]$clean.ok) 'clean profile resolves'
Assert-Equal 3 $clean.referenceCount 'only loader rows are counted (patch + two preset names; cordis:group skipped)'
Assert-Equal 0 $clean.blockingFailureCount 'clean profile has no blocking failures'
Assert-Equal 2 @($clean.references | Where-Object { $_.blocking }).Count 'agent-preset rows are blocking'
$wildcard = @($clean.references | Where-Object { $_.name -eq 'alpha-plugin/presets/alpha/plugins/local.js' })
Assert-Equal 1 $wildcard.Count 'bundle-local subpath reference is collected'
Assert-True ([bool]$wildcard[0].ok) 'multi-segment wildcard export resolves'
Assert-Equal 0 @($clean.references | Where-Object { $_.name -match 'Display Only|^m1$' }).Count 'display labels are not loader references'
Assert-Equal 0 @($clean.references | Where-Object { $_.name -eq 'cordis:group' }).Count 'loader protocol alias is skipped'

# A frozen preset override naming the removed subpath is a blocking failure.
Add-Content -LiteralPath $patchPath -Value @'

# frozen preset override: the target core removed list-agents
- id: preset-stale
  config:
    plugins:
      - id: tool-subagent-list-agents
        name: '@deepseek-ai/dsh-tool-subagent-control/list-agents'
'@ -Encoding UTF8
$stale = Resolve-AutoUpgradeLoaderReferences -ProfilePath $profileDir -CorePath $coreDir
Assert-True (-not [bool]$stale.ok) 'frozen preset override fails resolution'
Assert-Equal 1 $stale.blockingFailureCount 'exactly one blocking failure'
$staleFailure = @($stale.failures | Where-Object { $_.blocking })[0]
Assert-Equal "preset override 'preset-stale'" $staleFailure.scope 'failure names the preset override'
Assert-True ([string]$staleFailure.reason -match 'not exported') 'failure names the missing export'

# An uninstalled package inside a preset is also blocking, with a distinct reason.
$text = [System.IO.File]::ReadAllText($patchPath).Replace(
    "name: '@deepseek-ai/dsh-tool-subagent-control/list-agents'",
    "name: '@scope/not-installed/sub'")
[System.IO.File]::WriteAllText($patchPath, $text, [System.Text.UTF8Encoding]::new($false))
$missing = Resolve-AutoUpgradeLoaderReferences -ProfilePath $profileDir -CorePath $coreDir
Assert-Equal 1 $missing.blockingFailureCount 'uninstalled preset package is blocking'
$missingFailure = @($missing.failures | Where-Object { $_.blocking })[0]
Assert-True ([string]$missingFailure.reason -match 'is not installed') 'failure says the package is not installed'

# A host-plane (root) row for an uninstalled package stays advisory: in the host plane the boot
# gate already fails closed, so it must not pre-empt activation by itself.
Add-Content -LiteralPath $patchPath -Value @'

- id: ghost
  name: '@scope/ghost'
'@ -Encoding UTF8
$advisory = Resolve-AutoUpgradeLoaderReferences -ProfilePath $profileDir -CorePath $coreDir
Assert-Equal 1 $advisory.blockingFailureCount 'advisory failure does not add a blocking one'
Assert-Equal 1 @($advisory.failures | Where-Object { -not $_.blocking }).Count 'advisory failure is recorded'
Assert-True (-not [bool]$advisory.ok) 'blocking failure keeps resolution not-ok'

if ($failures -gt 0) { Write-Host "FAIL loader-resolution: $failures assertion(s)" -ForegroundColor Red; exit 1 }
Write-Host 'PASS loader-resolution'
