# ASCII-only. Verifies the Desktop prepare manifest: rehearsal-plan consumption, full
# pre-upgrade disable set (including the orchestrator), enable batches, backups with hashes,
# reminder output and fail-closed inputs. It never calls the Electron plugin manager.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath))
$script = Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopPrepare.ps1'
$failures = 0
function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ("$Expected" -ne "$Actual") { $script:failures++; Write-Host "FAIL: $Message (expected '$Expected' actual '$Actual')" -ForegroundColor Red }
}
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { $script:failures++; Write-Host "FAIL: $Message" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('au-deskprepare-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$homeDir = Join-Path $work 'home'
$profileDir = Join-Path $homeDir 'profiles\desktop'
$rehearsalDir = Join-Path $homeDir 'auto-upgrade\desktop-rehearsal'
$rehearsalWork = Join-Path $rehearsalDir '20260101-000000-deskprep'
$outRoot = Join-Path $work 'prepared'
$null = New-Item -ItemType Directory -Path $profileDir -Force
$null = New-Item -ItemType Directory -Path $rehearsalWork -Force

@'
{
  "name": "desktop",
  "private": true,
  "dependencies": { "alpha-plugin": "1.0.0", "beta-plugin": "2.0.0" },
  "dsh": { "profile": { "bundles": ["@deepseek-ai/dsh-base", "alpha-plugin", "beta-plugin", "incompat-plugin", "dsh-auto-upgrade"] } }
}
'@ | Set-Content -LiteralPath (Join-Path $profileDir 'package.json') -Encoding UTF8
"# desktop patch`n- insert: []`n" | Set-Content -LiteralPath (Join-Path $profileDir 'cordis.patch.yml') -Encoding UTF8
$packageHash = (Get-FileHash -LiteralPath (Join-Path $profileDir 'package.json') -Algorithm SHA256).Hash
$patchHash = (Get-FileHash -LiteralPath (Join-Path $profileDir 'cordis.patch.yml') -Algorithm SHA256).Hash

@'
- id: alpha-entry
  name: 'alpha-plugin'
- id: beta-entry
  name: 'beta-plugin'
- id: auto-upgrade-skill
  name: 'dsh-auto-upgrade'
'@ | Set-Content -LiteralPath (Join-Path $rehearsalWork 'dump.stdout.log') -Encoding UTF8

$roster = @('@deepseek-ai/dsh-base', 'alpha-plugin', 'beta-plugin', 'incompat-plugin', 'dsh-auto-upgrade') | Sort-Object -CaseSensitive
$rosterHash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject ([string[]]$roster) -Compress)))).ToLowerInvariant()
$plan = [ordered]@{
    schemaVersion = 1
    kind = 'desktop-roster-rehearsal'
    terminal = 'committed'
    targetCoreVersion = '0.2.2-rc.3'
    sourceProfile = 'desktop'
    workDirectory = $rehearsalWork
    sourceIdentity = [ordered]@{
        manifestSha256    = $packageHash.ToLowerInvariant()
        patchSha256       = $patchHash.ToLowerInvariant()
        nodeModulesSha256 = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes('<absent>'))).ToLowerInvariant()
        rosterSha256      = $rosterHash
    }
    bundles = @(
        [ordered]@{ name = 'alpha-plugin'; version = '1.0.0'; decision = 'enable'; reason = 'verified' }
        [ordered]@{ name = 'beta-plugin'; version = '2.0.0'; decision = 'enable'; reason = 'verified' }
        [ordered]@{ name = 'incompat-plugin'; version = '3.0.0'; decision = 'disable'; reason = 'incompatible with target core: fixture' }
        [ordered]@{ name = 'dsh-auto-upgrade'; version = '0.1.5-rc.1'; decision = 'enable'; reason = 'verified' }
    )
}
$planPath = Join-Path $rehearsalDir 'desktop-roster-plan.latest.json'
$plan | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $planPath -Encoding UTF8

$output = & pwsh -NoProfile -File $script -DshHome $homeDir -Profile desktop -BatchSize 2 -OutputRoot $outRoot 2>&1
$json = ($output | Out-String | ConvertFrom-Json)
Assert-True ([bool]$json.ok) 'prepare reports ok'
$pendingPath = [string]$json.pending
Assert-True (Test-Path -LiteralPath $pendingPath -PathType Leaf) 'pending manifest exists'
$pending = Get-Content -LiteralPath $pendingPath -Raw | ConvertFrom-Json
Assert-Equal 'desktop-upgrade-pending' $pending.kind 'manifest kind'
Assert-Equal '0.2.2-rc.3' $pending.targetCoreVersion 'manifest carries the target core'
$disableNames = @($pending.disable | ForEach-Object { $_.name })
Assert-True ($disableNames -contains 'alpha-plugin') 'enabled bundles are disabled before the upgrade'
Assert-True ($disableNames -contains 'incompat-plugin') 'incompatible bundle is disabled'
Assert-True ($disableNames -contains 'dsh-auto-upgrade') 'N10: the orchestrator is included in the full pre-upgrade disable set'
Assert-True (-not [bool]$pending.orchestratorStaysEnabled) 'N10: the DTO cannot claim that the orchestrator stays enabled'
Assert-True (-not ($disableNames -contains '@deepseek-ai/dsh-base')) 'platform keep-list is never disabled'
Assert-Equal 2 @($pending.enableBatches).Count 'batches sized by BatchSize'
$flatten = @($pending.enableBatches | ForEach-Object { $_.bundles })
Assert-Equal 3 $flatten.Count 'all rehearsed enable bundles appear in batches'
Assert-True ($flatten -contains 'dsh-auto-upgrade') 'N10: the orchestrator has an external-resume restore batch without relying on a special lifetime exemption'
Assert-Equal 'auto-upgrade-skill' $pending.entryIds.'dsh-auto-upgrade' 'entry ids are mapped from the rehearsal dump'
Assert-Equal '1.0.0' $pending.pluginVersions.'alpha-plugin' 'manifest pins the rehearsed plugin versions'
Assert-Equal '0.1.5-rc.1' $pending.pluginVersions.'dsh-auto-upgrade' 'manifest pins the orchestrator version'
Assert-True (((@($pending.resumeProtocol) -join "`n") -match '版本锁定') -eq $true) 'resume protocol forbids on-the-spot version upgrades'
Assert-True (Test-Path -LiteralPath ([string]$json.reminder) -PathType Leaf) 'reminder file exists'
Assert-True ((Get-Content -LiteralPath ([string]$json.reminder) -Raw) -match '请点击应用更新|点击更新') 'reminder asks the user to click the app update'
$backup = [string]$json.backup
Assert-True (Test-Path -LiteralPath (Join-Path $backup 'backup.json') -PathType Leaf) 'backup manifest exists'
$backupManifest = Get-Content -LiteralPath (Join-Path $backup 'backup.json') -Raw | ConvertFrom-Json
Assert-Equal $packageHash $backupManifest.packageJsonSha256 'backup manifest records the package.json hash'
Assert-Equal $patchHash $backupManifest.cordisPatchSha256 'backup manifest records the patch hash'
Assert-Equal $patchHash (Get-FileHash -LiteralPath (Join-Path $backup 'cordis.patch.yml') -Algorithm SHA256).Hash 'cordis.patch.yml backup is byte-identical'
Assert-Equal $packageHash (Get-FileHash -LiteralPath (Join-Path $profileDir 'package.json') -Algorithm SHA256).Hash 'source profile is untouched'
Assert-Equal $patchHash (Get-FileHash -LiteralPath (Join-Path $profileDir 'cordis.patch.yml') -Algorithm SHA256).Hash 'source patch is untouched'

$threw = $false
try { & pwsh -NoProfile -File $script -DshHome $homeDir -Profile web -OutputRoot $outRoot 2>&1 | Out-Null } catch { $threw = $true }
if (-not $threw) { $threw = ($LASTEXITCODE -ne 0) }
Assert-True $threw 'non-desktop profile is rejected'

$brokenPlan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
$brokenPlan.terminal = 'rolled-back'
$brokenPlanPath = Join-Path $rehearsalDir 'broken.json'
$brokenPlan | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $brokenPlanPath -Encoding UTF8
$threw = $false
try { & pwsh -NoProfile -File $script -DshHome $homeDir -PlanPath $brokenPlanPath -OutputRoot $outRoot 2>&1 | Out-Null } catch { $threw = $true }
if (-not $threw) { $threw = ($LASTEXITCODE -ne 0) }
Assert-True $threw 'non-committed rehearsal plan is rejected'

if ($failures -gt 0) { Write-Host "FAIL desktop-prepare: $failures assertion(s)" -ForegroundColor Red; exit 1 }
Write-Host 'PASS desktop-prepare'
