#requires -Version 7.0
<#
.SYNOPSIS
    An installed plugin that is missing from `dsh.profile.bundles` must be visible and repairable.

.DESCRIPTION
    A real upgrade aborted because `dsh-auto-upgrade` stayed in the web profile's
    `dependencies` while its entry vanished from `dsh.profile.bundles`: the host never
    loaded the bundle, so the skills disappeared and the transaction could not run. The
    scanner reported nothing about it, and no tool could put the entry back.

    These assertions cover the registration state, the scan item that names it, and the
    repair CLI: append-only, idempotent, backed up, dry-run safe.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$repairScript = Join-Path $root 'scripts\Repair-AutoUpgradeRegistration.ps1'
Import-Module $coreModule -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-registration-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$projectVersion = [string](Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json).version

function New-Profile {
    param(
        [string]$Name,
        [switch]$Installed,
        [switch]$Bundled
    )
    $profileDir = Join-Path $fixtureHome "profiles\$Name"
    New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
    $bundles = @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app')
    if ($Bundled) { $bundles += 'dsh-auto-upgrade' }
    $dependencies = [ordered]@{}
    if ($Installed) { $dependencies['dsh-auto-upgrade'] = 'file:C:/vendor/dsh-auto-upgrade.tgz' }
    $manifest = [ordered]@{
        name         = "profile-$Name"
        dependencies = $dependencies
        dsh          = [ordered]@{ profile = [ordered]@{ bundles = @($bundles) } }
    }
    Set-Content -LiteralPath (Join-Path $profileDir 'package.json') -Value ($manifest | ConvertTo-Json -Depth 12) -Encoding utf8
    if ($Installed) {
        $pkgDir = Join-Path $profileDir 'node_modules\dsh-auto-upgrade'
        New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
        Set-Content -LiteralPath (Join-Path $pkgDir 'package.json') -Value (@{ name = 'dsh-auto-upgrade'; version = $projectVersion } | ConvertTo-Json -Compress) -Encoding utf8
    }
    return (Join-Path $profileDir 'package.json')
}

function Read-Bundles {
    param([string]$ManifestPath)
    return @((Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json).dsh.profile.bundles)
}

function Invoke-Repair {
    param([string[]]$Arguments)
    $output = & pwsh -NoProfile -File @Arguments 2>&1 | Out-String
    $line = ($output.Trim() -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1)
    return [pscustomobject]@{ code = $LASTEXITCODE; text = $output; json = if ($line) { $line | ConvertFrom-Json } else { $null } }
}

try {
    New-Item -ItemType Directory -Force -Path (Join-Path $fixtureHome 'profiles') | Out-Null
    $alphaManifest = New-Profile -Name 'alpha' -Installed -Bundled
    $betaManifest = New-Profile -Name 'beta' -Installed
    $gammaManifest = New-Profile -Name 'gamma'

    # --- registration state -------------------------------------------------------
    $state = Get-AutoUpgradeRegistrationState -DshHome $fixtureHome
    Assert-True ($null -ne $state) 'registration: state is returned'
    Assert-Equal @('beta') @($state.unregistered) 'registration: the installed-but-unbundled profile is named'
    Assert-Equal 3 @($state.profiles).Count 'registration: every profile with a manifest is described'
    $beta = @($state.profiles | Where-Object { $_.profile -ceq 'beta' })[0]
    Assert-True ([bool]$beta.installed) 'registration: beta is installed'
    Assert-True (-not [bool]$beta.bundled) 'registration: beta is not bundled'
    $gamma = @($state.profiles | Where-Object { $_.profile -ceq 'gamma' })[0]
    Assert-True (-not [bool]$gamma.installed) 'registration: gamma is not installed'

    # --- the scan names the broken registration -----------------------------------
    $scanOut = Join-Path $tmp 'scan-summary.json'
    $null = & pwsh -NoProfile -File $scanScript -DshHome $fixtureHome -Profiles beta -OutputPath $scanOut 2>&1 | Out-String
    $scanSummary = Get-Content -LiteralPath $scanOut -Raw | ConvertFrom-Json
    $reportName = [System.IO.Path]::GetFileNameWithoutExtension([string]$scanSummary.report)
    $scanJson = Get-Content -LiteralPath (Join-Path $fixtureHome "auto-upgrade\reports\$reportName.json") -Raw | ConvertFrom-Json
    $pending = @($scanJson.pending)
    $registration = @($pending | Where-Object { [string]$_.reasonKind -eq 'registration-not-registered' })
    Assert-Equal 1 $registration.Count 'registration: scan adds one pending item for the unbundled plugin'
    Assert-Match ([string]$registration[0].item) 'registration:beta' 'registration: the item names the profile'
    Assert-Match (($registration[0].options) -join ' | ') 'Repair-AutoUpgradeRegistration\.ps1' 'registration: the repair command is offered'

    # --- the deployment state exposes the same fact ------------------------------
    $deployState = Get-AutoUpgradeDeploymentState -ScriptRoot (Join-Path $root 'scripts') -DshHome $fixtureHome
    Assert-Equal @('beta') @($deployState.unregisteredProfiles) 'registration: deployment state lists unregistered profiles before the repair'

    # --- repair: dry run writes nothing ------------------------------------------
    $before = (Get-Item -LiteralPath $betaManifest).LastWriteTimeUtc
    $dry = Invoke-Repair @($repairScript, '-DshHome', $fixtureHome, '-Profile', 'beta', '-DryRun')
    Assert-Equal 0 $dry.code 'registration: dry run exits 0'
    Assert-True (@(Read-Bundles -ManifestPath $betaManifest) -notcontains 'dsh-auto-upgrade') 'registration: dry run does not write'
    Assert-Equal $before (Get-Item -LiteralPath $betaManifest).LastWriteTimeUtc 'registration: dry run leaves the manifest untouched'

    # --- repair: append, back up, idempotent -------------------------------------
    $fix = Invoke-Repair @($repairScript, '-DshHome', $fixtureHome, '-Profile', 'beta')
    Assert-Equal 0 $fix.code 'registration: repair exits 0'
    $afterBundles = Read-Bundles -ManifestPath $betaManifest
    Assert-True ($afterBundles -contains 'dsh-auto-upgrade') 'registration: repair appends the bundle entry'
    Assert-Equal '@deepseek-ai/dsh-base' $afterBundles[0] 'registration: existing bundle order is preserved'
    $afterManifest = Get-Content -LiteralPath $betaManifest -Raw | ConvertFrom-Json
    Assert-True ($null -ne $afterManifest.dependencies.'dsh-auto-upgrade') 'registration: dependencies are preserved'
    $backups = @(Get-ChildItem -LiteralPath (Split-Path -Parent $betaManifest) -Filter 'package.json.bak-au-registration-*')
    Assert-Equal 1 $backups.Count 'registration: one backup is written'

    $again = Invoke-Repair @($repairScript, '-DshHome', $fixtureHome, '-Profile', 'beta')
    Assert-Equal 0 $again.code 'registration: a second repair exits 0'
    Assert-Equal 1 @(Read-Bundles -ManifestPath $betaManifest | Where-Object { $_ -ceq 'dsh-auto-upgrade' }).Count 'registration: repair is idempotent'
    Assert-Equal 1 @(Get-ChildItem -LiteralPath (Split-Path -Parent $betaManifest) -Filter 'package.json.bak-au-registration-*').Count 'registration: idempotent repair writes no second backup'

    # --- repair refuses a profile that never installed us ------------------------
    $gammaBefore = Get-Content -LiteralPath $gammaManifest -Raw
    $refuse = Invoke-Repair @($repairScript, '-DshHome', $fixtureHome, '-Profile', 'gamma')
    Assert-True (-not (Read-Bundles -ManifestPath $gammaManifest | Where-Object { $_ -ceq 'dsh-auto-upgrade' })) 'registration: an uninstalled profile is not bundled'
    Assert-Equal $gammaBefore (Get-Content -LiteralPath $gammaManifest -Raw) 'registration: an uninstalled profile manifest is untouched'

    # --- all profiles ------------------------------------------------------------
    $all = Invoke-Repair @($repairScript, '-DshHome', $fixtureHome, '-AllProfiles')
    Assert-Equal 0 $all.code 'registration: -AllProfiles exits 0'
    Assert-True ((Read-Bundles -ManifestPath $alphaManifest) -contains 'dsh-auto-upgrade') 'registration: bundled profiles stay bundled'

    $deployStateAfter = Get-AutoUpgradeDeploymentState -ScriptRoot (Join-Path $root 'scripts') -DshHome $fixtureHome
    Assert-Equal @() @($deployStateAfter.unregisteredProfiles) 'registration: the repaired profile is no longer unregistered'

    Write-Host 'all registration assertions ran'
}
catch {
    $script:Failures += "unexpected: $($_.Exception.Message)"
    Write-Host "unexpected: $($_.Exception.Message)"
}
finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL registration-repair: $($script:Failures.Count) failure(s)"
    $script:Failures | ForEach-Object { Write-Host "  - $_" }
    exit 1
}
Write-Host "PASS registration-repair: $($script:Assertions) assertions"
exit 0
