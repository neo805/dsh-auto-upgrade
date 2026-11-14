# M2/AC-6: every verified enabled set must reach the live profile atomically.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.ProfileActivation.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host 'FAIL [M2/live-commit] AutoUpgrade.ProfileActivation.psm1 is missing' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

$config = @'
# == @deepseek-ai/dsh-base
- id: base-entry
  name: '@deepseek-ai/dsh-base'
- id: alpha-entry
  name: 'alpha-plugin'
- id: beta-entry
  name: 'beta-plugin'
- id: web-entry
  name: '@deepseek-ai/dsh-web-app'
'@

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-profile-activation-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $temp | Out-Null
try {
    $profile = Join-Path $temp 'profile'
    New-Item -ItemType Directory -Force -Path $profile | Out-Null
    $patch = Join-Path $profile 'cordis.patch.yml'
    $original = "# user comment`n- id: unrelated`n  config:`n    keep: yes`n"
    [System.IO.File]::WriteAllText($patch, $original, [System.Text.UTF8Encoding]::new($false))
    $bundles = @('@deepseek-ai/dsh-base', 'alpha-plugin', 'beta-plugin', '@deepseek-ai/dsh-web-app')

    $first = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $profile -ConfigText $config -Bundles $bundles -EnabledBundles @('alpha-plugin')
    $text = Get-Content -LiteralPath $patch -Raw
    Assert-True ($text.Contains('# user comment')) 'M2: unrelated user comment survives'
    Assert-True ($text.Contains('id: unrelated')) 'M2: unrelated user row survives'
    Assert-True ($text.Contains("- id: 'beta-entry'")) 'M2: unverified bundle is disabled'
    Assert-True (-not $text.Contains("- id: 'alpha-entry'")) 'M2: enabled bundle is not disabled'
    Assert-True (-not $text.Contains("- id: 'base-entry'")) 'M2: platform base stays enabled'
    Assert-True (-not $text.Contains("- id: 'web-entry'")) 'M2: platform web-app stays enabled'
    Assert-Equal 'beta-entry' (@($first.disabledEntryIds) -join ',') 'M2: report names the disabled entry'
    Assert-Equal $original $first.previousText 'M2: previous bytes are returned for rollback'

    $second = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $profile -ConfigText $config -Bundles $bundles -EnabledBundles @()
    $text2 = Get-Content -LiteralPath $patch -Raw
    Assert-Equal 1 ([regex]::Matches($text2, [regex]::Escape('# BEGIN dsh-auto-upgrade managed activation')).Count) 'M2: repeated commits still have one managed block'
    Assert-True ($text2.Contains("- id: 'alpha-entry'")) 'M2: newly disabled bundle is added'
    Assert-True ($text2.Contains("- id: 'beta-entry'")) 'M2: previously disabled bundle remains disabled'

    $third = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $profile -ConfigText $config -Bundles $bundles -EnabledBundles @('alpha-plugin', 'beta-plugin')
    $text3 = Get-Content -LiteralPath $patch -Raw
    Assert-True (-not $text3.Contains("- id: 'alpha-entry'")) 'M2: enabling removes the disable row'
    Assert-True (-not $text3.Contains("- id: 'beta-entry'")) 'M2: enabling removes every disable row'
    Assert-True ($text3.Contains('# user comment')) 'M2: user content remains after enable'

    Restore-AutoUpgradeProfileActivationPatch -ProfilePath $profile -PreviousText $third.previousText | Out-Null
    Assert-Equal (Get-Content -LiteralPath $patch -Raw) $third.previousText 'M2: restore returns the exact previous bytes'

    $missing = $false
    try { Set-AutoUpgradeProfileEnabledBundles -ProfilePath $profile -ConfigText $config -Bundles @('@deepseek-ai/dsh-base', 'ghost-plugin') -EnabledBundles @() | Out-Null } catch { $missing = $true }
    Assert-True $missing 'M2: a declared bundle with no loader entry fails closed'

    $noBlock = Join-Path $temp 'plain'
    New-Item -ItemType Directory -Force -Path $noBlock | Out-Null
    $plain = "# only a comment`n"
    [System.IO.File]::WriteAllText((Join-Path $noBlock 'cordis.patch.yml'), $plain, [System.Text.UTF8Encoding]::new($false))
    $plainResult = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $noBlock -ConfigText $config -Bundles $bundles -EnabledBundles @('alpha-plugin', 'beta-plugin')
    $plainText = Get-Content -LiteralPath (Join-Path $noBlock 'cordis.patch.yml') -Raw
    Assert-True ($plainText.Contains($plain.Trim())) 'M2: a no-op commit preserves the original comment'
    Assert-True ($plainText.Contains('# BEGIN dsh-auto-upgrade managed activation')) 'M2: a no-op commit leaves an explicit managed block'

    $empty = Join-Path $temp 'empty'
    New-Item -ItemType Directory -Force -Path $empty | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $empty 'cordis.patch.yml'), "[]`n", [System.Text.UTF8Encoding]::new($false))
    $null = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $empty -ConfigText $config -Bundles $bundles -EnabledBundles @('alpha-plugin')
    $emptyText = Get-Content -LiteralPath (Join-Path $empty 'cordis.patch.yml') -Raw
    Assert-True (-not ($emptyText -split "`r?`n" | Where-Object { $_.Trim() -eq '[]' })) 'M2: a committed patch has no empty flow sequence'
    Assert-True ($emptyText.Contains("- id: 'beta-entry'")) 'M2: an empty flow sequence is replaced by the disable list'
    $null = Set-AutoUpgradeProfileEnabledBundles -ProfilePath $empty -ConfigText $config -Bundles $bundles -EnabledBundles @('alpha-plugin', 'beta-plugin')
    $emptyText2 = Get-Content -LiteralPath (Join-Path $empty 'cordis.patch.yml') -Raw
    Assert-True (($emptyText2 -split "`r?`n" | Where-Object { $_.Trim() -eq '[]' }).Count -eq 1) 'M2: an empty enabled set emits one valid flow sequence'
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL profile-activation: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS profile-activation: $($script:Assertions) assertions"
