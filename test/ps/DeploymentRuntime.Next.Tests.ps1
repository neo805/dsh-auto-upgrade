#requires -Version 7.0
<#
.SYNOPSIS
    The deployed script copy must be materialized, versioned and refused when stale.

.DESCRIPTION
    Reports and skills tell the operator (and the model) to run scripts from
    `$DSH_HOME/auto-upgrade/scripts`. Nothing created that copy, so it was missing or old;
    a `0.1.5-rc.1` copy verified a `0.2.2-rc.5` candidate while `0.1.5-agent.6` was
    installed. These assertions cover the drift decision, the refusal to run a stale copy,
    the materializer, and the scan report that surfaces the drift.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$installScript = Join-Path $root 'scripts\Install-AutoUpgradeRuntime.ps1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$stub = Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd'
Import-Module $coreModule -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-deploy-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$scriptsRoot = Join-Path $root 'scripts'
# the materializer stamps the project's own version, so never hardcode it in assertions
$projectVersion = [string](Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json).version

function New-InstalledPlugin {
    param([string]$Version, [string]$HomeRoot = $fixtureHome)
    $pkgDir = Join-Path $HomeRoot 'profiles\demo\node_modules\dsh-auto-upgrade'
    New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
    Set-Content -Path (Join-Path $pkgDir 'package.json') -Value (@{ name = 'dsh-auto-upgrade'; version = $Version } | ConvertTo-Json -Compress) -Encoding utf8
}

function Set-DeployedCopy {
    param([string]$Version, [string]$HomeRoot = $fixtureHome)
    $deploy = Join-Path $HomeRoot 'auto-upgrade'
    New-Item -ItemType Directory -Force -Path (Join-Path $deploy 'scripts\lib') | Out-Null
    Set-Content -Path (Join-Path $deploy 'scripts\Invoke-AutoUpgradeScan.ps1') -Value '# deployed' -Encoding utf8
    Set-Content -Path (Join-Path $deploy '.scripts-version') -Value "$Version C:\old\source" -Encoding utf8
    return (Join-Path $deploy 'scripts')
}

function Invoke-Runtime {
    param([string[]]$Arguments)
    $output = & pwsh -NoProfile -File @Arguments 2>&1 | Out-String
    $json = $output.Trim() -split "`n" | Select-Object -Last 1
    return [pscustomobject]@{ code = $LASTEXITCODE; text = $output; json = ($json | ConvertFrom-Json) }
}

try {
    New-Item -ItemType Directory -Force -Path $fixtureHome | Out-Null
    $profileDir = Join-Path $fixtureHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
    Set-Content -Path (Join-Path $profileDir 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8

    # --- absent copy ---------------------------------------------------------------
    $state = Get-AutoUpgradeDeploymentState -ScriptRoot $scriptsRoot -DshHome $fixtureHome
    Assert-Equal 'not-deployed' $state.driftReason 'a missing deployed copy is reported, not assumed healthy'
    Assert-True $state.drifted 'a missing copy is drift'
    Assert-True (-not $state.callerIsDeployedCopy) 'a repository caller is not the deployed copy'

    $check = Invoke-Runtime @($installScript, '-DshHome', $fixtureHome, '-Check')
    Assert-Equal 3 $check.code '-Check exits 3 when the copy is absent'
    Assert-True ($check.json.ok -eq $false) '-Check reports not-ok'
    Assert-Match ([string]$check.json.remedy) '-Force' '-Check names the repair command'

    # --- materialized copy ---------------------------------------------------------
    $deploy = Invoke-Runtime @($installScript, '-DshHome', $fixtureHome)
    Assert-Equal 0 $deploy.code 'deploy exits 0'
    Assert-True ([bool]$deploy.json.ok) 'deploy reports ok'
    Assert-True ([int]$deploy.json.fileCount -gt 10) 'deploy copies the scripts and modules'
    # The runbook tells operators to run the materializer from the deployed copy, so the copy
    # has to contain it at the documented path — and only there, never nested a second level.
    $deployedDir = Join-Path $fixtureHome 'auto-upgrade\scripts'
    Assert-Equal $deployedDir $deploy.json.deployedRoot 'the reported root is the documented scripts directory'
    Assert-True (Test-Path -LiteralPath (Join-Path $deployedDir 'Install-AutoUpgradeRuntime.ps1') -PathType Leaf) 'the deployed copy carries its own materializer'
    Assert-True (Test-Path -LiteralPath (Join-Path $deployedDir 'lib\AutoUpgrade.Core.psm1') -PathType Leaf) 'module files land under lib'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $deployedDir 'scripts'))) 'files are not nested under an extra scripts directory'
    Assert-Equal ([int]$deploy.json.fileCount) (@(Get-ChildItem -LiteralPath $deployedDir -Recurse -File -Include '*.ps1', '*.psm1').Count) 'every reported file is on disk'
    $marker = (Get-Content -LiteralPath (Join-Path $fixtureHome 'auto-upgrade\.scripts-version') -Raw).Trim()
    Assert-Match $marker ('^' + [regex]::Escape($projectVersion) + ' ') 'the marker records the source version'

    $state = Get-AutoUpgradeDeploymentState -ScriptRoot $scriptsRoot -DshHome $fixtureHome
    Assert-True (-not $state.drifted) 'a freshly deployed copy is in sync'
    $check = Invoke-Runtime @($installScript, '-DshHome', $fixtureHome, '-Check')
    Assert-Equal 0 $check.code '-Check exits 0 when in sync'

    # --- a second profile on an older plugin must not mask the fresh copy ----------
    # The real home has a web profile on the new version and a desktop profile still on an
    # older one; the deployed copy is shared, so "the first profile found" is not the answer.
    New-InstalledPlugin -Version $projectVersion
    $otherProfile = Join-Path $fixtureHome 'profiles\desktop\node_modules\dsh-auto-upgrade'
    New-Item -ItemType Directory -Force -Path $otherProfile | Out-Null
    Set-Content -LiteralPath (Join-Path $otherProfile 'package.json') -Encoding utf8 -Value '{"name":"dsh-auto-upgrade","version":"0.1.2-rc.10"}'
    $state = Get-AutoUpgradeDeploymentState -ScriptRoot $scriptsRoot -DshHome $fixtureHome
    Assert-True (-not $state.drifted) 'a copy matching any installed profile is deployable'
    Assert-Equal 2 @($state.installedVersions).Count 'every installed profile version is reported'
    $check = Invoke-Runtime @($installScript, '-DshHome', $fixtureHome, '-Check')
    Assert-Equal 0 $check.code '-Check does not fail because another profile lags'
    [System.IO.Directory]::Delete((Split-Path -Parent (Split-Path -Parent $otherProfile)), $true)

    # --- drifted copy -------------------------------------------------------------
    New-InstalledPlugin -Version $projectVersion
    $deployedScripts = Set-DeployedCopy -Version '0.1.5-rc.1'
    $state = Get-AutoUpgradeDeploymentState -ScriptRoot $scriptsRoot -DshHome $fixtureHome
    Assert-Equal 'version-drift' $state.driftReason 'an older deployed copy is drift'
    Assert-Equal '0.1.5-rc.1' $state.markerVersion 'the marker version is reported'
    Assert-Equal $projectVersion $state.installedVersion 'the installed plugin version is reported'

    $check = Invoke-Runtime @($installScript, '-DshHome', $fixtureHome, '-Check')
    Assert-Equal 3 $check.code '-Check exits 3 on drift'
    Assert-Equal 'version-drift' $check.json.driftReason '-Check names the drift kind'

    # a stale copy must not silently judge candidates
    $refused = $null
    try { $null = Assert-AutoUpgradeDeploymentCurrent -ScriptRoot $deployedScripts -DshHome $fixtureHome } catch { $refused = $_.Exception.Message }
    Assert-True ($null -ne $refused) 'the stale deployed copy refuses to run'
    Assert-Match ([string]$refused) 'DEPLOYED_SCRIPTS_STALE' 'the refusal has a stable code'
    Assert-Match ([string]$refused) 'Install-AutoUpgradeRuntime' 'the refusal names the repair'
    Assert-Match ([string]$refused) '0\.1\.5-rc\.1' 'the refusal names the stale version'

    $noThrow = $null
    try { $noThrow = Assert-AutoUpgradeDeploymentCurrent -ScriptRoot $scriptsRoot -DshHome $fixtureHome } catch { $noThrow = $null }
    Assert-True ($null -ne $noThrow) 'a repository caller is not blocked by a stale deployed copy'
    Assert-Equal 'version-drift' $noThrow.driftReason 'the repository caller still sees the drift'

    # overwriting a stale copy needs an explicit decision
    $refusedDeploy = Invoke-Runtime @($installScript, '-DshHome', $fixtureHome)
    Assert-Equal 2 $refusedDeploy.code 'deploy refuses to overwrite drift without -Force'
    Assert-Match ([string]$refusedDeploy.json.remedy) '-Force' 'the refusal names -Force'
    $forced = Invoke-Runtime @($installScript, '-DshHome', $fixtureHome, '-Force')
    Assert-Equal 0 $forced.code 'deploy -Force succeeds'
    Assert-True ([bool]$forced.json.replacesPrevious) 'the report says a previous copy was replaced'
    $state = Get-AutoUpgradeDeploymentState -ScriptRoot $scriptsRoot -DshHome $fixtureHome
    Assert-True (-not $state.drifted) 'the refreshed copy is in sync again'

    # --- a stale deployed copy refreshes itself from the installed package ---------
    # Drift reports tell the operator to rerun the *deployed* installer with -Force. That
    # used to fail with "cannot overwrite itself", leaving the remedy unusable.
    $selfHome = Join-Path $tmp 'self-home'
    $selfProfile = Join-Path $selfHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $selfProfile | Out-Null
    Set-Content -Path (Join-Path $selfProfile 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -Path (Join-Path $selfProfile 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $pkgScripts = Join-Path $selfHome 'profiles\demo\node_modules\dsh-auto-upgrade\scripts'
    New-Item -ItemType Directory -Force -Path (Join-Path $pkgScripts 'lib') | Out-Null
    Copy-Item -Path (Join-Path $scriptsRoot '*.ps1') -Destination $pkgScripts -Force
    Copy-Item -Path (Join-Path $scriptsRoot 'lib\*.psm1') -Destination (Join-Path $pkgScripts 'lib') -Force
    Set-Content -Path (Join-Path $selfHome 'profiles\demo\node_modules\dsh-auto-upgrade\package.json') -Value (@{ name = 'dsh-auto-upgrade'; version = $projectVersion } | ConvertTo-Json -Compress) -Encoding utf8
    # mark the package copy so the refreshed bytes are traceable to it
    Add-Content -Path (Join-Path $pkgScripts 'Invoke-AutoUpgradeScan.ps1') -Value '# refreshed from the installed package' -Encoding utf8
    $seed = Invoke-Runtime @($installScript, '-DshHome', $selfHome, '-Force', '-SourceRoot', $scriptsRoot)
    Assert-Equal 0 $seed.code 'seed the deployed copy from the repository'
    $deployedInstaller = Join-Path $selfHome 'auto-upgrade\scripts\Install-AutoUpgradeRuntime.ps1'
    Assert-True (Test-Path -LiteralPath $deployedInstaller -PathType Leaf) 'the deployed copy has its own installer'
    $selfRefresh = Invoke-Runtime @($deployedInstaller, '-DshHome', $selfHome, '-Force')
    Assert-Equal 0 $selfRefresh.code 'the deployed copy can refresh itself from the installed package'
    Assert-Match ([string]$selfRefresh.json.deployedRoot) 'auto-upgrade\\scripts$' 'the refresh reports the scripts directory'
    $refreshed = Get-Content -LiteralPath (Join-Path $selfHome 'auto-upgrade\scripts\Invoke-AutoUpgradeScan.ps1') -Raw
    Assert-Match $refreshed 'refreshed from the installed package' 'the deployed bytes came from the installed package'
    $selfState = Get-AutoUpgradeDeploymentState -ScriptRoot $pkgScripts -DshHome $selfHome
    Assert-True (-not $selfState.drifted) 'the self-refreshed copy is in sync with the package'

    # --- the scan surfaces the drift instead of hiding it -------------------------
    $scanHome = Join-Path $tmp 'scan-home'
    $scanProfile = Join-Path $scanHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $scanProfile | Out-Null
    Set-Content -Path (Join-Path $scanProfile 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -Path (Join-Path $scanProfile 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    New-InstalledPlugin -Version $projectVersion -HomeRoot $scanHome
    $deployedScripts = Set-DeployedCopy -Version '0.1.5-rc.1' -HomeRoot $scanHome
    $scanOut = Join-Path $tmp 'scan.json'
    $scanRun = Invoke-Runtime @($scanScript, '-DshHome', $scanHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '5000', '-OutputPath', $scanOut)
    Assert-Equal 0 $scanRun.code 'scan still completes with a stale deployment'
    $reportLeaf = [System.IO.Path]::GetFileName([string]$scanRun.json.report)
    $reportPath = Join-Path $scanHome (Join-Path 'auto-upgrade\reports' ([System.IO.Path]::ChangeExtension($reportLeaf, '.json')))
    $scanReport = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
    $pending = @($scanReport.pending | Where-Object { $_.reasonKind -eq 'deployment-scripts-stale' })
    Assert-Equal 1 $pending.Count 'the scan reports exactly one deployment drift item'
    Assert-Match (@($pending[0].options)[0]) 'Install-AutoUpgradeRuntime' 'the first option repairs the copy'
    Assert-Equal '0.1.5-rc.1' $scanReport.deployment.markerVersion 'the scan records the stale version'
    Assert-Equal $projectVersion $scanReport.deployment.installedVersion 'the scan records the installed version'

    # a copy without a version marker is drift too: someone hand-copied scripts
    [System.IO.File]::Delete((Join-Path $scanHome 'auto-upgrade\.scripts-version'))
    $scanRun2 = Invoke-Runtime @($scanScript, '-DshHome', $scanHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '5000', '-OutputPath', (Join-Path $tmp 'scan2.json'))
    $reportLeaf2 = [System.IO.Path]::GetFileName([string]$scanRun2.json.report)
    $reportPath2 = Join-Path $scanHome (Join-Path 'auto-upgrade\reports' ([System.IO.Path]::ChangeExtension($reportLeaf2, '.json')))
    $scanReport2 = Get-Content -LiteralPath $reportPath2 -Raw | ConvertFrom-Json
    $pending2 = @($scanReport2.pending | Where-Object { $_.reasonKind -eq 'deployment-scripts-stale' })
    Assert-Equal 1 $pending2.Count 'an unversioned copy is reported as drift'
    Assert-Equal 'unversioned-copy' $scanReport2.deployment.driftReason 'the drift kind is unversioned-copy'

    # no deployed copy at all is normal for a fresh install: nothing to repair
    $scanHome2 = Join-Path $tmp 'scan-home2'
    $scanProfile2 = Join-Path $scanHome2 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $scanProfile2 | Out-Null
    Set-Content -Path (Join-Path $scanProfile2 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -Path (Join-Path $scanProfile2 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    New-InstalledPlugin -Version $projectVersion -HomeRoot $scanHome2
    $scanRun3 = Invoke-Runtime @($scanScript, '-DshHome', $scanHome2, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub, '-DumpTimeoutMs', '5000', '-OutputPath', (Join-Path $tmp 'scan3.json'))
    $reportLeaf3 = [System.IO.Path]::GetFileName([string]$scanRun3.json.report)
    $reportPath3 = Join-Path $scanHome2 (Join-Path 'auto-upgrade\reports' ([System.IO.Path]::ChangeExtension($reportLeaf3, '.json')))
    $scanReport3 = Get-Content -LiteralPath $reportPath3 -Raw | ConvertFrom-Json
    $pending3 = @($scanReport3.pending | Where-Object { $_.reasonKind -eq 'deployment-scripts-stale' })
    Assert-Equal 0 $pending3.Count 'a home with no deployed copy is not asked to repair one'
} finally {
    if (Test-Path -LiteralPath $tmp) {
        Get-ChildItem -LiteralPath $tmp -Recurse -File -Force | ForEach-Object { [System.IO.File]::Delete($_.FullName) }
        Get-ChildItem -LiteralPath $tmp -Recurse -Directory -Force | Sort-Object FullName -Descending | ForEach-Object { [System.IO.Directory]::Delete($_.FullName, $false) }
        [System.IO.Directory]::Delete($tmp, $false)
    }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "✗ $failure" }
    Write-Host "FAIL deployment runtime: $($script:Failures.Count) of $($script:Assertions) assertions failed"
    exit 1
}
Write-Host "PASS deployment runtime: $($script:Assertions) assertions"
exit 0



