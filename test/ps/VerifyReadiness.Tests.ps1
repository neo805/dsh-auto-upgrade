# Verify readiness: bundle activation, root dependency drift, and cause-specific next steps.
# Run: pwsh -File test/ps/VerifyReadiness.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$scripts = Join-Path $root 'scripts'
$verify = Join-Path $scripts 'Invoke-AutoUpgradeVerify.ps1'
$fakeDsh = Join-Path (Split-Path -Parent $PSScriptRoot) 'fixtures\fake-host\bin\dsh.cmd'
$fakePnpm = Join-Path (Split-Path -Parent $PSScriptRoot) 'fixtures\fake-pnpm-success.ps1'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-readiness-' + [guid]::NewGuid().ToString('n'))

function With-Env {
    param([hashtable]$Set, [scriptblock]$Body)
    $saved = @{}
    foreach ($key in $Set.Keys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, [string]$Set[$key])
    }
    try { & $Body } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    }
}

function New-ReadinessHome {
    param([string]$Name, [string[]]$Bundles)
    $testHome = Join-Path $tmp $Name
    $profile = Join-Path $testHome 'profiles\demo'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $profile 'node_modules\demo-plugin')
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $profile 'node_modules\zod')
    Set-Content -LiteralPath (Join-Path $profile 'node_modules\demo-plugin\package.json') -Encoding utf8 -Value '{"name":"demo-plugin","version":"1.0.0"}'
    Set-Content -LiteralPath (Join-Path $profile 'node_modules\zod\package.json') -Encoding utf8 -Value '{"name":"zod","version":"4.6.5"}'
    Set-Content -LiteralPath (Join-Path $profile 'cordis.patch.yml') -Encoding utf8 -Value "- insert: []`n"
    $manifest = [ordered]@{
        name         = 'demo'
        dependencies = [ordered]@{ 'demo-plugin' = '1.0.0' }
        dsh          = [ordered]@{ profile = [ordered]@{ bundles = @($Bundles) } }
    }
    Set-Content -LiteralPath (Join-Path $profile 'package.json') -Encoding utf8 -Value (($manifest | ConvertTo-Json -Depth 8 -Compress))
    return $testHome
}

function Get-ReadinessReportPath {
    param([object]$Summary, [string]$TestRoot)
    # The CLI summary is redacted ($DSH_HOME prefix); the leaf is still exact.
    $leaf = Split-Path -Leaf ([string]$Summary.reportJson)
    return (Join-Path $TestRoot (Join-Path 'auto-upgrade\reports' $leaf))
}

function Invoke-ReadinessVerify {
    param([string]$TestRoot, [string[]]$Extra = @())
    $arguments = @($verify, '-DshHome', $TestRoot, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0',
        '-PnpmCommand', $fakePnpm, '-DshCommand', $fakeDsh, '-NoBoot')
    $arguments += $Extra
    $run = Invoke-Script -Arguments $arguments
    $json = try { $run.json | ConvertFrom-Json -AsHashtable } catch { $null }
    return [pscustomobject]@{ code = $run.code; text = $run.text; json = $json }
}

try {
    # ------------------------------------------------------------ bundle activation fails closed
    $homeA = New-ReadinessHome -Name 'bundle-missing' -Bundles @('other-plugin')
    $missing = Invoke-ReadinessVerify -TestRoot $homeA
    Assert-Equal 2 $missing.code 'activation: verify refuses a plugin the profile would never boot'
    Assert-Match ([string]$missing.json.error) "dsh\.profile\.bundles|never activate" 'activation: error explains the missing bundle row'
    Assert-Equal 'failed' ([string]$missing.json.phase) 'activation: no verified/promoted phase is left behind'

    # ------------------------------------------------------------ -AddBundle records the change
    $homeB = New-ReadinessHome -Name 'bundle-added' -Bundles @('other-plugin')
    $added = Invoke-ReadinessVerify -TestRoot $homeB -Extra @('-AddBundle')
    Assert-Equal 0 $added.code "activation: -AddBundle lets the candidate boot ($($added.json.error))"
    Assert-Equal 'rehearsed' ([string]$added.json.phase) 'activation: -NoBoot stays rehearsed'
    $sourceManifest = Get-Content -LiteralPath (Join-Path $homeB 'profiles\demo\package.json') -Raw | ConvertFrom-Json
    Assert-True (-not (@($sourceManifest.dsh.profile.bundles) -contains 'demo-plugin')) 'activation: live profile bundle list is untouched'
    $reportPath = Get-ReadinessReportPath -Summary $added.json -TestRoot $homeB
    $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
    Assert-Equal 'demo-plugin' (@($report.bundleActivation.added) -join ',') 'activation: report records the added bundle'
    Assert-True ([bool](-not $report.bundleActivation.targetPresent)) 'activation: target was absent before the add'

    # ------------------------------------------------------------ root dependency drift blocks
    $homeC = New-ReadinessHome -Name 'drift' -Bundles @('demo-plugin')
    $drift = With-Env @{ FAKE_PNPM_ROOT_PACKAGES = '{"zod":"3.25.76"}' } { Invoke-ReadinessVerify -TestRoot $homeC }
    Assert-Equal 2 $drift.code 'drift: a root major downgrade fails verification'
    Assert-Match ([string]$drift.json.error) 'root dependency drift' 'drift: error text names the cause'
    Assert-Equal 'failed' ([string]$drift.json.phase) 'drift: candidate is not promotable'
    $driftReport = Get-Content -LiteralPath (Get-ReadinessReportPath -Summary $drift.json -TestRoot $homeC) -Raw | ConvertFrom-Json
    Assert-True ([bool]$driftReport.dependencyDrift.blocking) 'drift: report flags blocking drift'
    Assert-Equal 'zod' ([string]@($driftReport.dependencyDrift.blockingChanges)[0].name) 'drift: blocking change names zod'
    Assert-Equal 'major-downgrade' ([string]@($driftReport.dependencyDrift.blockingChanges)[0].change) 'drift: change kind is major-downgrade'

    # ------------------------------------------------------------ explicit override
    $homeD = New-ReadinessHome -Name 'drift-allowed' -Bundles @('demo-plugin')
    $allowed = With-Env @{ FAKE_PNPM_ROOT_PACKAGES = '{"zod":"3.25.76"}' } {
        Invoke-ReadinessVerify -TestRoot $homeD -Extra @('-AllowDependencyDrift')
    }
    Assert-Equal 0 $allowed.code "drift: -AllowDependencyDrift is an explicit override ($($allowed.json.error))"
    $allowedReport = Get-Content -LiteralPath (Get-ReadinessReportPath -Summary $allowed.json -TestRoot $homeD) -Raw | ConvertFrom-Json
    Assert-True ([bool]$allowedReport.dependencyDrift.blocking) 'drift: override still records the drift'

    # ------------------------------------------------------------ next-step text is cause specific
    $markdown = Get-Content -LiteralPath ([System.IO.Path]::ChangeExtension($reportPath, '.md')) -Raw
    Assert-Match $markdown 'rehearsal（-NoBoot）' 'next-step: -NoBoot rehearsal names the actual cause'
    Assert-Match $markdown 'Invoke-AutoUpgradeHostToolProbe\.ps1' 'next-step: tool evidence path points at the real transport'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL verify-readiness: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS verify-readiness: $($script:Assertions) assertions" -ForegroundColor Green
exit 0


