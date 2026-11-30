# NEXT: a bundle that provides a service a platform preset injects must not be staged-disabled.
# Run: pwsh -File test/ps/DesktopPresetDependency.Next.Tests.ps1
#
# Desktop prepare's disable list is "every third-party bundle" (AC-6). That rule silently
# assumed bundles are independent, but a preset row can inject a service that only a
# third-party bundle provides (billion-context/bili-compaction-gate ->
# biliBasicCompactionPolicy). Disabling the provider makes every preset pending, so the
# post-upgrade session -- the very session the resume protocol needs -- cannot be created.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.ServiceDependency.psm1'
$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-preset-dep-' + [guid]::NewGuid().ToString('N').Substring(0, 8))

try {
    Assert-True (Test-Path -LiteralPath $modulePath -PathType Leaf) 'the service dependency module ships with the plugin'
    Import-Module $modulePath -Force

    $profilePath = Join-Path $temp 'profiles\desktop'
    New-Item -ItemType Directory -Path $profilePath -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $profilePath 'package.json') -Encoding utf8 -Value (@{
            name    = 'fixture-profile'
            version = '0.0.0'
            dsh     = @{ profile = @{ bundles = @('@deepseek-ai/dsh-base', 'billion-context', 'alpha-plugin') } }
        } | ConvertTo-Json -Depth 8)

    $providerDir = Join-Path $profilePath 'node_modules\billion-context'
    New-Item -ItemType Directory -Path (Join-Path $providerDir 'dist') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $providerDir 'dsh.bundle.patch.yml') -Encoding utf8 -Value @'
# fixture: this bundle patches the platform presets to inject its own service
- id: preset-standard
  inject: [biliBasicCompactionPolicy]
- id: preset-ptc
  inject: [biliBasicCompactionPolicy]
- id: some-other-row
  disabled: false
'@
    Set-Content -LiteralPath (Join-Path $providerDir 'dist\gate.js') -Encoding utf8 -Value @'
var SERVICE = "biliBasicCompactionPolicy";
function apply(ctx) { ctx.reflect?.provide?.(SERVICE, Object.freeze({ owner: "fixture" })); }
export { apply };
'@

    $consumerDir = Join-Path $profilePath 'node_modules\alpha-plugin'
    New-Item -ItemType Directory -Path (Join-Path $consumerDir 'dist') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $consumerDir 'dsh.bundle.patch.yml') -Encoding utf8 -Value @'
- id: alpha-plugin
  disabled: false
'@
    # A consumer mentions the service but never provides it: it must not be treated as a provider.
    Set-Content -LiteralPath (Join-Path $consumerDir 'dist\index.js') -Encoding utf8 -Value @'
var SERVICE = "biliBasicCompactionPolicy";
export function apply(ctx) { ctx.inject?.([SERVICE], () => {}); }
'@

    $bundles = @('billion-context', 'alpha-plugin', 'dsh-auto-upgrade')
    $demands = @(Get-AutoUpgradeServiceDemands -ProfilePath $profilePath -Bundles $bundles -RowPattern '^preset-')
    Assert-Equal 2 @($demands).Count 'only preset rows carry a platform service demand'
    Assert-Equal 'preset-standard' ([string]$demands[0].rowId) 'the demand names the injecting row'
    Assert-Equal 'billion-context' ([string]$demands[0].scope) 'the demand is attributed to the bundle that patches the row'
    Assert-Equal 1 @($demands[0].services).Count 'the demand lists the injected service'
    Assert-Equal 'biliBasicCompactionPolicy' ([string]$demands[0].services[0]) 'the service name is preserved'

    $providers = @(Resolve-AutoUpgradeServiceProviders -ProfilePath $profilePath -Bundles $bundles -Services @('biliBasicCompactionPolicy'))
    Assert-Equal 1 @($providers).Count 'exactly one bundle provides the preset service'
    Assert-Equal 'billion-context' ([string]$providers[0].bundle) 'the provider is the bundle that calls provide()'
    Assert-True (@($providers[0].services) -contains 'biliBasicCompactionPolicy') 'the provider record names the service'

    $set = Resolve-AutoUpgradeStagedDisableSet -Candidates $bundles -Demands $demands -Providers $providers
    $disableNames = @($set.disable | ForEach-Object { [string]$_.name })
    Assert-True (-not ($disableNames -contains 'billion-context')) 'the preset service provider stays enabled'
    Assert-True ($disableNames -contains 'alpha-plugin') 'an unrelated bundle is still staged-disabled'
    Assert-True ($disableNames -contains 'dsh-auto-upgrade') 'the orchestrator is still staged-disabled'
    Assert-Equal 1 @($set.keptEnabled).Count 'the exemption is reported, not silent'
    Assert-Equal 'billion-context' ([string]$set.keptEnabled[0].name) 'the exemption names the bundle'
    Assert-Match ([string]$set.keptEnabled[0].reason) 'preset|service' 'the exemption explains why'

    # A provider that the rehearsal proved unable to run on the target core is a real conflict:
    # keeping it enabled would break the first boot, disabling it locks every preset.
    $conflict = $null
    try {
        $null = Resolve-AutoUpgradeStagedDisableSet -Candidates $bundles -Demands $demands -Providers $providers `
            -EnabledProven @('alpha-plugin')
    } catch { $conflict = $_.Exception.Message }
    Assert-True ($null -ne $conflict) 'a provider the rehearsal rejected refuses the roster'
    Assert-Match ([string]$conflict) 'PRESET_SERVICE_DEPENDENCY_CONFLICT' 'the conflict carries a stable code'

    # The prepare executor must use the resolver and publish the exemption.
    $prepareText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopPrepare.ps1') -Raw
    Assert-Match $prepareText 'Resolve-AutoUpgradeStagedDisableSet' 'prepare builds its disable set from the dependency resolver'
    Assert-Match $prepareText 'keptEnabled' 'prepare publishes the kept-enabled list'
    Assert-Match $prepareText 'uncoveredEntries' 'prepare reports third-party entries the disable list cannot reach'

    $rehearseText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopRehearse.ps1') -Raw
    Assert-Match $rehearseText 'keptEnabled' 'the rehearsal plan records the same exemptions'
Assert-Match $prepareText 'Get-AutoUpgradeServiceDemands -ProfilePath \$profilePath -Bundles' 'prepare reads demands for the planned bundles, not only the profile patch'
Assert-Match $rehearseText 'Get-AutoUpgradeServiceDemands -ProfilePath \$sourceProfilePath -Bundles' 'the rehearsal reads demands for its own bundle list'
Assert-Equal 2 @($set.keptEnabled[0].rows).Count 'every injecting row is recorded, not just the last one'
    $resumeText = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopResume.ps1') -Raw
    Assert-Match $resumeText 'ListAdapterContract' 'the resume executor can print the adapter contract it needs'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    if (Test-Path -LiteralPath $temp) { try { [System.IO.Directory]::Delete($temp, $true) } catch { } }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL desktop-preset-dependency: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS desktop-preset-dependency: $($script:Assertions) assertions"
exit 0