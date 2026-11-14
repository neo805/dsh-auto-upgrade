# Bundle isolation planning: map profile bundles to loader entry ids and batch them.
# Run: pwsh -File test/ps/BundleIsolation.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Isolation.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host "FAIL: isolation module not found at $modulePath" -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

$configText = @'
- id: base
  name: '@deepseek-ai/dsh-base'
  config: {}
- id: include:markitdown
  name: dsh-markitdown
  config: {}
- id: web-app
  name: '@deepseek-ai/dsh-web-app'
  config: {}
- id: scoped-tools
  name: '@scope/pkg/tools'
  config: {}
- id: idle
  name: unrelated-plugin
  config: {}
'@

try {
    $entries = ConvertFrom-AutoUpgradeConfigText -Text $configText
    Assert-Equal 5 (@($entries).Count) 'isolation: top-level entries are parsed'
    Assert-Equal 'include:markitdown' ([string]$entries[1].id) 'isolation: id is preserved'

    $groups = Get-AutoUpgradeBundleEntryGroups -Entries $entries -Bundles @(
        '@deepseek-ai/dsh-base', 'dsh-markitdown', '@scope/pkg', '@deepseek-ai/dsh-web-app'
    )
    Assert-Equal 4 (@($groups.mapped).Count) 'isolation: one bundle per matching name'
    Assert-Equal 'include:markitdown' (@($groups.mapped | Where-Object bundle -eq 'dsh-markitdown').ids -join ',') 'isolation: include-style id maps to its bundle'
    Assert-Equal 'scoped-tools' (@($groups.mapped | Where-Object bundle -eq '@scope/pkg').ids -join ',') 'isolation: subpath entry maps to its package'
    Assert-Equal 1 (@($groups.unmapped).Count) 'isolation: undeclared entry is reported'
    Assert-Equal 'idle' ([string]$groups.unmapped[0]) 'isolation: undeclared entry keeps its id'

    $missing = Get-AutoUpgradeBundleEntryGroups -Entries $entries -Bundles @('not-installed')
    Assert-Equal 1 (@($missing.missing).Count) 'isolation: a bundle with no entry fails closed'
    Assert-Equal 'not-installed' ([string]$missing.missing[0]) 'isolation: missing bundle is named'

    $batches = New-AutoUpgradeIsolationBatches -Bundles @('a', 'b', 'c', 'd', 'e') -BatchSize 2
    Assert-Equal 3 (@($batches).Count) 'isolation: batch count follows the size ceiling'
    Assert-Equal 'a,b' (@($batches[0]) -join ',') 'isolation: first batch is ordered'
    Assert-Equal 'e' (@($batches[2]) -join ',') 'isolation: last partial batch is kept'

    $allIds = @($groups.mapped | ForEach-Object { @($_.ids) })
    $enabled = Get-AutoUpgradeIsolationEntryIds -Groups $groups -EnabledBundles @('dsh-markitdown')
    Assert-Equal 'include:markitdown' (@($enabled) -join ',') 'isolation: one enabled bundle exposes only its entries'
    $disabled = Get-AutoUpgradeDisabledEntryIds -AllEntryIds $allIds -EnabledEntryIds $enabled
    Assert-Equal 'base,scoped-tools,web-app' (@($disabled) -join ',') 'isolation: overlay disables every entry not enabled'

    $noIds = Get-AutoUpgradeIsolationEntryIds -Groups $groups -EnabledBundles @()
    Assert-Equal 0 (@($noIds).Count) 'isolation: an empty enabled bundle set yields an empty entry array'
    $allDisabled = Get-AutoUpgradeDisabledEntryIds -AllEntryIds $allIds -EnabledEntryIds $noIds
    Assert-Equal 'base,include:markitdown,scoped-tools,web-app' (@($allDisabled) -join ',') 'isolation: baseline disables every mapped entry without a null array'

    $isoEntries = @(
        [pscustomobject]@{ id = 'a'; name = 'a' }
        [pscustomobject]@{ id = 'b'; name = 'b' }
        [pscustomobject]@{ id = 'c'; name = 'c' }
        [pscustomobject]@{ id = 'd'; name = 'd' }
        [pscustomobject]@{ id = 'e'; name = 'e' }
    )
    $isoGroups = Get-AutoUpgradeBundleEntryGroups -Entries $isoEntries -Bundles @('a', 'b', 'c', 'd', 'e')
    $probe = {
        param([string[]]$Enabled)
        return -not (@($Enabled) -contains 'b')
    }
    $iso = Invoke-AutoUpgradeBundleIsolation -Bundles @('a', 'b', 'c', 'd', 'e') -Groups $isoGroups -BatchSize 2 -Probe $probe
    Assert-Equal 'b' (@($iso.failed) -join ',') 'isolation: the crashing bundle is isolated'
    Assert-Equal 'a,c,d,e' (@($iso.enabled) -join ',') 'isolation: every healthy bundle stays enabled'
    Assert-True (@($iso.probes | Where-Object phase -eq 'baseline').ok) 'isolation: baseline must pass'
    Assert-True (@($iso.probes | Where-Object phase -eq 'final').ok) 'isolation: final selection must pass'

    $baselineFailed = $null
    try {
        $null = Invoke-AutoUpgradeBundleIsolation -Bundles @('a') -Groups $isoGroups -Probe { param([string[]]$Enabled) return $false }
    } catch { $baselineFailed = $_.Exception.Message }
    Assert-Match $baselineFailed 'baseline' 'isolation: an all-disabled boot failure is fatal'

    $isolatable = Get-AutoUpgradeIsolatableBundles -Bundles @(
        '@deepseek-ai/dsh-base', 'dsh-markitdown', '@deepseek-ai/dsh-web-app', 'dsh-notification'
    )
    Assert-Equal 'dsh-markitdown,dsh-notification' (@($isolatable.bundles) -join ',') 'isolation: platform bundles are not disabled'
    Assert-Equal '@deepseek-ai/dsh-base,@deepseek-ai/dsh-web-app' (@($isolatable.kept) -join ',') 'isolation: platform keep-list is reported'
    $allPlatform = Get-AutoUpgradeIsolatableBundles -Bundles @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app')
    Assert-Equal 0 (@($allPlatform.bundles).Count) 'isolation: a platform-only profile has no isolatable bundle'
    $split = Split-AutoUpgradeIsolationBundles -Bundles @('dsh-markitdown', 'dsh-notification', 'dsh-palimpsest') -MissingBundles @('dsh-notification')
    Assert-Equal 'dsh-markitdown,dsh-palimpsest' (@($split.active) -join ',') 'isolation: active bundles are tested'
    Assert-Equal 'dsh-notification' (@($split.inactive) -join ',') 'isolation: declared-but-disabled bundle is reported inactive'

    $overlays = [System.Collections.Generic.List[object]]::new()
    $staged = Invoke-AutoUpgradeStagedActivation -ConfigText $configText -Bundles @(
        '@deepseek-ai/dsh-base', 'dsh-markitdown', '@scope/pkg', '@deepseek-ai/dsh-web-app'
    ) -BatchSize 2 -OverlayWriter {
        param([string[]]$EntryIds)
        $overlays.Add(@($EntryIds))
        return "overlay-$($overlays.Count).yml"
    } -BootProbe {
        param([string[]]$PatchPaths)
        return @($PatchPaths).Count -le 1
    }
    Assert-Equal '@deepseek-ai/dsh-base,dsh-markitdown,@scope/pkg,@deepseek-ai/dsh-web-app' (@($staged.declared) -join ',') 'staged: declared bundle snapshot is preserved'
    Assert-Equal 'dsh-markitdown,@scope/pkg' (@($staged.active) -join ',') 'staged: active bundle snapshot is preserved'
    Assert-Equal 'dsh-markitdown,@scope/pkg' (@($staged.enabled) -join ',') 'staged: every isolatable bundle is enabled after the matrix'
    Assert-Equal '@deepseek-ai/dsh-base,@deepseek-ai/dsh-web-app' (@($staged.kept) -join ',') 'staged: platform keep-list is reported'
    Assert-Equal 3 (@($staged.probes).Count) 'staged: baseline + one batch + final are recorded'
    Assert-Equal 1 ($overlays.Count) 'staged: only the all-disabled baseline needs an overlay'
    Assert-True (@($overlays[0]) -contains 'include:markitdown') 'staged: baseline disables an isolatable entry'
    Assert-True (@($overlays[0]) -contains 'scoped-tools') 'staged: baseline disables every isolatable entry'

    $empty = $null
    try { $null = ConvertFrom-AutoUpgradeConfigText -Text 'not yaml' } catch { $empty = $_.Exception.Message }
    Assert-Match $empty 'no entries' 'isolation: a config without entries fails closed'
} finally {
    Remove-Module AutoUpgrade.Isolation -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL bundle-isolation: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS bundle-isolation: $($script:Assertions) assertions"
