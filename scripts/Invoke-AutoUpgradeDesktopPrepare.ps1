<#
.SYNOPSIS  Turn a roster rehearsal plan into a Desktop-side prepare/resume manifest.
.DESCRIPTION
    The Desktop profile and core are owned by the Electron app, so the plugin cannot switch
    them through the external CLI. Preparation therefore means: keep the evidence from the
    isolated roster rehearsal, decide which loader entries may be enabled after the core
    restart, and leave durable, reviewable instructions for the in-host model session that
    will issue the pluginManager calls (install disabled / staged enable).

    This executor performs no service call and does not modify the Desktop profile. It writes:
      * `desktop-upgrade-pending.json` - the machine-readable manifest the resume session reads;
      * `DESKTOP-UPGRADE-READY.md`      - the human reminder plus the exact resume protocol;
      * a timestamped backup copy of the profile's package.json and cordis.patch.yml.

    Target plugin versions come from the rehearsal plan's enable set. The rehearsal only
    proves compatibility of the *installed* roster, so preparation never invents new versions:
    plugin upgrades are a separate, later decision.
.PARAMETER DshHome
    Home that owns the Desktop profile. Defaults to $env:DSH_HOME or ~/.dsh.
.PARAMETER Profile
    Desktop profile name. Only 'desktop' is accepted: the manifest targets the Electron app.
.PARAMETER PlanPath
    Roster rehearsal plan JSON. Defaults to the newest `desktop-roster-plan.latest.json` under
    <DshHome>/auto-upgrade/desktop-rehearsal.
.PARAMETER BatchSize
    How many bundles the resume session enables per batch. Default 4.
.PARAMETER OutputRoot
    Where the manifest/reminder/backups are written. Default <DshHome>/auto-upgrade/desktop-prepare.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$Profile = 'desktop',
    [string]$PlanPath,
    [ValidateRange(1, 5)][int]$BatchSize = 4,
    [string]$OutputRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptRoot = $PSScriptRoot
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.Isolation.psm1') -Force
Import-Module (Join-Path $scriptRoot 'lib\AutoUpgrade.ServiceDependency.psm1') -Force

function Get-PrepareOptional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] } return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-PrepareTextHash {
    param([AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.Convert]::ToHexString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-PrepareTreeHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    $base = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $records = [System.Collections.Generic.List[string]]::new()
    $items = @(Get-Item -LiteralPath $Path -Force) + @(Get-ChildItem -LiteralPath $Path -Force -Recurse)
    foreach ($item in @($items | Sort-Object { $_.FullName.ToLowerInvariant() })) {
        $full = [System.IO.Path]::GetFullPath($item.FullName)
        $relative = if ($full.Length -eq $base.Length) { '.' } else { $full.Substring($base.Length).TrimStart('\', '/') -replace '\\', '/' }
        $kind = if ($item.PSIsContainer) { 'directory' } else { 'file' }
        $isReparse = ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        $linkType = if ($isReparse) { [string]$item.LinkType } else { '' }
        $target = if ($isReparse) { @($item.Target) -join ';' } else { '' }
        $fileHash = if (-not $item.PSIsContainer -and -not $isReparse) { (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        $records.Add(($kind, $relative, $linkType, $target, $fileHash) -join '|')
    }
    return Get-PrepareTextHash -Text ($records -join "`n")
}
function Get-PrepareTreeIdentity {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    $base = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $records = [System.Collections.Generic.List[string]]::new()
    $items = @(Get-Item -LiteralPath $Path -Force) + @(Get-ChildItem -LiteralPath $Path -Force -Recurse)
    foreach ($item in @($items | Sort-Object { $_.FullName.ToLowerInvariant() })) {
        $full = [System.IO.Path]::GetFullPath($item.FullName)
        $relative = if ($full.Length -eq $base.Length) { '.' } else { $full.Substring($base.Length).TrimStart('\', '/') -replace '\\', '/' }
        $kind = if ($item.PSIsContainer) { 'directory' } else { 'file' }
        $isReparse = ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        $linkType = if ($isReparse) { [string]$item.LinkType } else { '' }
        $target = if ($isReparse) { @($item.Target) -join ';' } else { '' }
        $fileHash = if (-not $item.PSIsContainer -and -not $isReparse) { (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        $records.Add(($kind, $relative, $linkType, $target, $fileHash) -join '|')
    }
    return ($records -join "`n")
}
function Get-PrepareSourceIdentity {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $manifestPath = Join-Path $ProfilePath 'package.json'
    $patchPath = Join-Path $ProfilePath 'cordis.patch.yml'
    $manifest = Get-JsonFile -Path $manifestPath
    $names = @($manifest.dsh.profile.bundles | ForEach-Object {
            if ($_ -is [string]) { [string]$_ } else { [string]$_.path }
        } | Sort-Object -CaseSensitive)
    return [ordered]@{
        manifestSha256    = Get-FileHashHex -Path $manifestPath
        patchSha256       = if (Test-Path -LiteralPath $patchPath -PathType Leaf) { Get-FileHashHex -Path $patchPath } else { '' }
        nodeModulesSha256 = Get-PrepareTextHash -Text (Get-PrepareTreeIdentity -Path (Join-Path $ProfilePath 'node_modules'))
        rosterSha256      = Get-PrepareTextHash -Text (ConvertTo-Json -InputObject ([string[]]$names) -Compress)
    }
}

if ([string]::IsNullOrWhiteSpace($DshHome)) {
    $DshHome = if (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
}
$DshHome = [System.IO.Path]::GetFullPath($DshHome)
if ([string]::IsNullOrWhiteSpace($OutputRoot)) { $OutputRoot = Join-Path $DshHome 'auto-upgrade\desktop-prepare' }
$OutputRoot = [System.IO.Path]::GetFullPath($OutputRoot)
if ($Profile -cne 'desktop') { throw "desktop-prepare: only the Electron-managed 'desktop' profile is supported (got '$Profile')" }

$profilePath = Join-Path $DshHome (Join-Path 'profiles' $Profile)
$manifestPath = Join-Path $profilePath 'package.json'
$patchPath = Join-Path $profilePath 'cordis.patch.yml'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw "desktop-prepare: profile '$Profile' has no package.json under $profilePath" }

if ([string]::IsNullOrWhiteSpace($PlanPath)) {
    $latest = Join-Path $DshHome 'auto-upgrade\desktop-rehearsal\desktop-roster-plan.latest.json'
    if (-not (Test-Path -LiteralPath $latest -PathType Leaf)) { throw "desktop-prepare: no rehearsal plan at $latest; run Invoke-AutoUpgradeDesktopRehearse.ps1 first" }
    $PlanPath = $latest
}
$PlanPath = [System.IO.Path]::GetFullPath($PlanPath)
if (-not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) { throw "desktop-prepare: rehearsal plan '$PlanPath' was not found" }
$plan = Get-JsonFile -Path $PlanPath

$planTerminal = [string](Get-PrepareOptional -Object $plan -Name 'terminal')
if ($planTerminal -notin @('committed', 'committed-degraded')) { throw "desktop-prepare: rehearsal plan terminal state '$planTerminal' is not a prepared roster" }
$targetCore = [string](Get-PrepareOptional -Object $plan -Name 'targetCoreVersion')

# The plan proves the exact bytes that were rehearsed. Any live change after the rehearsal
# invalidates that proof, including a patch, roster or transitive node_modules drift.
$planSourceIdentity = Get-PrepareOptional -Object $plan -Name 'sourceIdentity'
if ($null -eq $planSourceIdentity) { throw 'desktop-prepare: rehearsal plan has no sourceIdentity; re-run the rehearsal' }
$liveSourceIdentity = Get-PrepareSourceIdentity -ProfilePath $profilePath
foreach ($name in @('manifestSha256', 'patchSha256', 'nodeModulesSha256', 'rosterSha256')) {
    $planned = [string](Get-PrepareOptional -Object $planSourceIdentity -Name $name)
    if ([string]::IsNullOrWhiteSpace($planned)) { throw "desktop-prepare: rehearsal plan sourceIdentity.$name is missing" }
    if ($planned -cne [string]$liveSourceIdentity[$name]) {
        throw "desktop-prepare: live Desktop profile changed after the rehearsal ($name); re-run the rehearsal before writing a pending manifest"
    }
}

# Map bundle names to loader entry ids using the rehearsal's own composed dump. The plan's
# work dir is the isolated copy, and its dump is the exact config the rehearsal proved.
$workDir = [string](Get-PrepareOptional -Object $plan -Name 'workDirectory')
$entryMap = [ordered]@{}
$dumpPath = if ($workDir) { Join-Path $workDir 'dump.stdout.log' } else { $null }
if ($dumpPath -and (Test-Path -LiteralPath $dumpPath -PathType Leaf)) {
    $entries = @(ConvertFrom-AutoUpgradeConfigText -Text (Get-Content -LiteralPath $dumpPath -Raw))
    foreach ($entry in $entries) { if (-not $entryMap.Contains([string]$entry.name)) { $entryMap[[string]$entry.name] = [string]$entry.id } }
}

$enable = [System.Collections.Generic.List[string]]::new()
$incompatible = [System.Collections.Generic.List[object]]::new()
$entryIds = [ordered]@{}
foreach ($bundle in @($plan.bundles)) {
    $name = [string]$bundle.name
    $decision = [string]$bundle.decision
    if ($decision -eq 'enable') { $enable.Add($name) }
    elseif ($decision -eq 'disable') { $incompatible.Add([pscustomobject][ordered]@{ name = $name; reason = [string]$bundle.reason }) }
    if ($entryMap.Contains($name)) { $entryIds[$name] = [string]$entryMap[$name] }
}
if ($enable.Count -eq 0) { throw 'desktop-prepare: rehearsal plan enables no bundle; refusing to prepare an empty roster' }

# Preparation keeps the startup surface minimal: every isolatable bundle is disabled before
# the app upgrade, so a plugin that breaks the new core cannot prevent Desktop from booting.
# The orchestrator is not exempt (FR-5.1/AC-6): a special lifetime for this plugin is exactly
# the patch-on-patch exemption that made "all plugins disabled" untrue, and the resume session
# runs from the platform's own plugin_manager tool, so it does not need us enabled.
# The resume session re-enables the rehearsed set in batches, self last.
# Bundle boundaries are not the whole story. A third-party bundle may provide a service that a
# built-in agent preset injects (billion-context provides biliBasicCompactionPolicy for
# preset-standard/ptc/minimal/cordis). Disabling that provider parks every preset in
# `pending (waiting for service: ...)` and the resume session then cannot create the new session
# it needs. Such providers stay disabled only when the rehearsal already proved them unfixable;
# otherwise they stay enabled and are reported as keptEnabled.
$isolatable = @((Get-AutoUpgradeIsolatableBundles -Bundles @($plan.bundles | ForEach-Object { [string]$_.name })).bundles)
$serviceDemands = @(Get-AutoUpgradeServiceDemands -ProfilePath $profilePath -Bundles @($plan.bundles | ForEach-Object { [string]$_.name }))
$serviceNames = @($serviceDemands | ForEach-Object { [string]$_.services } | Sort-Object -Unique)
$serviceProviders = @(Resolve-AutoUpgradeServiceProviders -ProfilePath $profilePath -Bundles $isolatable -Services $serviceNames)
$staged = Resolve-AutoUpgradeStagedDisableSet -Candidates $isolatable -Demands $serviceDemands -Providers $serviceProviders -EnabledProven @($enable)
$keptEnabled = @($staged.keptEnabled)
$disable = [System.Collections.Generic.List[object]]::new()
foreach ($stagedEntry in @($staged.disable)) {
    $name = [string]$stagedEntry.name
    $known = $incompatible | Where-Object { $_.name -eq $name } | Select-Object -First 1
    $reason = if ($null -ne $known) { [string]$known.reason } else { 'staged: disabled before the core upgrade; the resume batches re-enable it only after verification' }
    $disable.Add([pscustomobject][ordered]@{ name = [string]$name; reason = $reason; incompatible = ($null -ne $known) })
}

# Loader entries that no bundle owns (profile patch inserts) are unreachable through the disable
# list above; report them so "first boot starts with zero third-party entries" stays measured.
$bundleNames = @($plan.bundles | ForEach-Object { [string]$_.name })
$uncovered = [System.Collections.Generic.List[object]]::new()
foreach ($entry in $entries) {
    $name = [string]$entry.name
    if ([string]::IsNullOrWhiteSpace($name)) { continue }
    if ($name -like '@deepseek-ai/*') { continue }
    if ($bundleNames -contains $name) { continue }
    $uncovered.Add([pscustomobject][ordered]@{ name = $name; entryId = [string]$entry.id })
}

# Batches: the resume session enables one batch at a time, then probes via list_plugins.
$batches = [System.Collections.Generic.List[object]]::new()
$cursor = 0
$batchNumber = 1
$ordered = @($enable | Where-Object { $_ -ne 'dsh-auto-upgrade' })
if ($enable -contains 'dsh-auto-upgrade') { $ordered += 'dsh-auto-upgrade' }
while ($cursor -lt $ordered.Count) {
    $slice = @($ordered[$cursor..([Math]::Min($cursor + $BatchSize - 1, $ordered.Count - 1))])
    $batches.Add([pscustomobject][ordered]@{ index = $batchNumber; bundles = @($slice) })
    $cursor += $BatchSize
    $batchNumber++
}

$pluginVersions = [ordered]@{}
foreach ($bundle in @($plan.bundles)) {
    if ([string]$bundle.decision -eq 'enable') { $pluginVersions[[string]$bundle.name] = [string]$bundle.version }
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupDir = Join-Path $OutputRoot "backup-$stamp"
$null = New-Item -ItemType Directory -Path $backupDir -Force
Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $backupDir 'package.json') -Force
if (Test-Path -LiteralPath $patchPath -PathType Leaf) { Copy-Item -LiteralPath $patchPath -Destination (Join-Path $backupDir 'cordis.patch.yml') -Force }
$backupManifest = [ordered]@{
    path = $backupDir
    packageJson = (Join-Path $backupDir 'package.json')
    packageJsonSha256 = Get-FileHashHex -Path $manifestPath
    cordisPatch = if (Test-Path -LiteralPath $patchPath -PathType Leaf) { (Join-Path $backupDir 'cordis.patch.yml') } else { $null }
    cordisPatchSha256 = if (Test-Path -LiteralPath $patchPath -PathType Leaf) { Get-FileHashHex -Path $patchPath } else { $null }
}
$backupManifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $backupDir 'backup.json') -Encoding UTF8
$backupManifest['preparedBackupHash'] = Get-PrepareTreeHash -Path $backupDir

$pending = [pscustomobject][ordered]@{
    schemaVersion      = 1
    preparationSchemaVersion = 2
    kind               = 'desktop-upgrade-pending'
    preparedAt         = (Get-Date).ToUniversalTime().ToString('o')
    profile            = $Profile
    targetCoreVersion  = $targetCore
    rehearsalPlan      = $PlanPath
    rehearsalPlanSha256 = Get-FileHashHex -Path $PlanPath
    rehearsalSourceIdentity = $planSourceIdentity
    sourceIdentity     = $planSourceIdentity
    expectedIdentity   = $planSourceIdentity
    terminal           = $planTerminal
    orchestrationBundle = 'dsh-auto-upgrade'
    # AC-6: no lifetime exemption for the orchestrator. The field stays in the DTO (always
    # false) so resume tooling can assert the absence of an exemption instead of inferring it.
    orchestratorStaysEnabled = $false
    preparationApplied = $false
    pluginVersions     = $pluginVersions
    resumeProtocolStep0 = '若 preparationApplied=false（用户选择不预先停用）：不要执行无差别停用，只把 incompatible[] 停用，其余插件按批次验证已启用状态；若 preparationApplied=true，则执行下一步的预停用清单后再逐批启用。'
    resumeProtocol     = @(
        '0. 版本锁定：只启用/保留 pluginVersions 记录的版本；发现已装版本与之不一致时，不要现场 install_bundle 升级，停下并报告 ATTENTION（现场换版本等于跳过预演，clearai 0.5.5→0.6.0 的 zod 冲突就是这样发生的）。',
        '1. 仅当 preparationApplied=true：按 disable 列表把 entryId 停用（plugin_manager set_plugin enabled=false）；preparationApplied=false 时不得执行这条无差别停用。',
        '2. 逐批启用：每批用 plugin_manager set_plugin enabled=true；随后 list_plugins，确认该批 entry 的 fiberPhase=active 且 enabled=true。',
        '3. 任一批失败：记录失败插件，停止后续批次，把已启用集合回退为上一批成功集合，报告 ATTENTION。',
        '4. 全部成功：写完成报告，列出启用集合、停用集合与不兼容原因。'
    )
    disable            = @($disable.ToArray())
    # Kept enabled on purpose: they provide a service a built-in preset injects, so disabling
    # them would leave every preset pending and block the resume session from being created.
    keptEnabled        = @($keptEnabled | ForEach-Object { [pscustomobject][ordered]@{ name = [string]$_.name; reason = [string]$_.reason; services = @($_.services); rows = @($_.rows) } })
    # Entries no bundle owns (profile patch inserts). They are outside the disable list.
    uncoveredEntries   = @($uncovered.ToArray())
    incompatible       = @($incompatible.ToArray())
    enableBatches      = @($batches.ToArray())
    entryIds           = $entryIds
    backup             = [pscustomobject]$backupManifest
    evidence           = [ordered]@{
        rehearsalDump = if ($dumpPath) { $dumpPath } else { $null }
        rehearsalWork = if ($workDir) { $workDir } else { $null }
    }
}
$pendingPath = Join-Path $OutputRoot 'desktop-upgrade-pending.json'
$pending | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $pendingPath -Encoding UTF8

$reminderPath = Join-Path $DshHome 'DESKTOP-UPGRADE-READY.md'
$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add('# Desktop 升级已准备就绪，请点击应用更新')
$lines.Add('')
$lines.Add("生成时间：$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))")
$lines.Add("目标核心版本：``$targetCore``（当前运行版本仍是旧核心，点击更新后由应用替换）")
$lines.Add("Desktop profile：``$profilePath``")
$lines.Add('')
$lines.Add('## 已完成')
$lines.Add('')
$lines.Add("- 以隔离预演验证了 Desktop 当前插件清单在 ``$targetCore`` 下的可启用性（来源：``$PlanPath``）。")
$lines.Add("- 备份：``$backupDir``（package.json / cordis.patch.yml 及 sha256）。")
$lines.Add("- 已生成停用清单（**尚未执行**，Desktop 当前仍完整可用）：执行准备时会把 $($disable.Count) 个可隔离插件停用（含 ``dsh-auto-upgrade`` 自身；续测由平台自带的 plugin_manager 完成，不依赖本插件保持启用）；其中 $(@($incompatible).Count) 个是预演证明与新核心不兼容、升级后也应保持停用的插件。")
$lines.Add("- 升级重启后，续测会按 $($batches.Count) 批重新启用 $($enable.Count) 个插件，每批用 ``list_plugins`` 验证 ``fiberPhase=active``；不兼容项不会进入启用清单。")
$lines.Add("- 预演同时做了两件以前没做的事：把 profile patch、``preset-*`` 覆盖层、每个 bundle 的 agent preset 里的 loader ``name:`` 逐个按目标核心的 exports 解析（解析失败会直接阻断，不进入准备）；并在预演宿主上真的创建了一个模型会话，防止出现「插件全部 active、但预设组合失败导致新会话起不来」的情况。")
$lines.Add("- 启用清单（分批）：$(($batches | ForEach-Object { '批' + $_.index + '：' + (($_.bundles) -join '、') }) -join '；')")
$lines.Add("- 保持停用（不兼容）：$((@($incompatible | ForEach-Object { $_.name })) -join '、')")
if ($keptEnabled.Count -gt 0) {
    $lines.Add("- 保留启用（被内置预设依赖的服务提供方）：$((@($keptEnabled | ForEach-Object { $_.name + '（提供 ' + (@($_.services) -join '、') + '，被 ' + (@($_.rows) -join '、') + ' 注入）' })) -join '、')")
    $lines.Add('  这些插件停用后内置预设会停在 pending（waiting for service），续测将无法创建新会话，因此不进停用清单。')
}
if ($uncovered.Count -gt 0) {
    $lines.Add("- 清单之外的第三方条目（profile patch 插入，停用清单覆盖不到）：$((@($uncovered | ForEach-Object { $_.entryId + ' → ' + $_.name })) -join '、')")
}
$lines.Add('')
$lines.Add('## 请你操作')
$lines.Add('')
$lines.Add('1. 对模型说一句「执行 Desktop 升级准备」：模型会用 plugin_manager 按清单停用插件并复核结果（这一步可随时从备份回退）。
2. 准备完成后，通过应用自身的更新入口把 DSH Desktop 升级到目标版本，并按提示完成重启。')
$lines.Add('3. 重启后在新的 Desktop 会话里说一句「继续完成 Desktop 升级」，模型会读取：')
$lines.Add("   ``$pendingPath``")
$lines.Add('4. 模型将按清单分批启用插件、逐批验证；若某批失败会停在那批并给出 ATTENTION 报告，不会盲目继续。')
$lines.Add('- 版本锁定：续测只使用清单里 ``pluginVersions`` 记录的版本；不要在现场用 install_bundle 换版本（现场升级等于跳过预演，历史上 clearai 0.5.5→0.6.0 的 zod 冲突就是这样出现的）。发现版本与清单不一致时停在原地报告。')
$lines.Add('')
$lines.Add('## 兜底')
$lines.Add('')
$lines.Add('- 若 Desktop 升级或续测失败，可切到已升级的 DSH Web（`dsh web` 端口 3080）作为临时生产环境。')
$lines.Add('- 回退 Desktop 插件启用状态：按备份目录里的 package.json / cordis.patch.yml 恢复，或让模型把本清单的启用集合全部停用。')
$lines.Add('- 全程不修改 Desktop 核心文件；核心升级只由应用更新完成。')
$lines -join [Environment]::NewLine | Set-Content -LiteralPath $reminderPath -Encoding UTF8

[pscustomobject][ordered]@{
    ok            = $true
    pending       = $pendingPath
    reminder      = $reminderPath
    backup        = $backupDir
    targetCore    = $targetCore
    enableCount   = $enable.Count
    disableCount  = $disable.Count
    keptEnabled   = @($keptEnabled | ForEach-Object { [string]$_.name })
    uncoveredEntries = @($uncovered.ToArray())
    batchCount    = $batches.Count
    enableBatches = @($batches.ToArray())
    disable       = @($disable.ToArray())
    entryIds      = $entryIds
} | ConvertTo-Json -Depth 10
