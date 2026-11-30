#requires -Version 7.0
<#
.SYNOPSIS
    Read-only scan of installed DSH profiles.

.DESCRIPTION
    Answers, without changing anything: what is installed, where each dependency comes
    from, whether the declared engine/peer ranges still cover the running host, and
    which items need a human decision. It never installs, never edits a profile and
    never calls a model.

    Side effects are confined to `$DSH_HOME/auto-upgrade/` plus the root entry file
    `$DSH_HOME/AUTO-UPGRADE-START-HERE.md`.

.PARAMETER Online
    Opt-in network lookups (npm dist-tags). Off by default so a scan stays fast and
    works on an air-gapped machine.

.PARAMETER NoSnapshot
    Skip the profile snapshot (useful for a quick look; the report marks it).

.PARAMETER DshCommand
    Override the `dsh` executable (tests pass a stub).

.PARAMETER DumpTimeoutMs
    Maximum time for each bundle-layer dump gate. A timeout is evidence in the report,
    not an unbounded wait.

.PARAMETER OnlineBudgetMs
    Overall wall-clock budget for the single bounded registry lookup pass. A package
    that cannot be queried inside the remaining budget is reported as unavailable,
    never as a fake success.

.PARAMETER RegistryQuerier
    Automation seam for the dist-tag transport, with the same signature the bounded
    Registry adapter injects (`Registry`, `Uri`, `TimeoutMs`). Omitted, the scan uses a
    millisecond-bounded HTTP GET; supplied, no network is touched, which is how tests
    and offline replays exercise the rest of the online path.

.EXAMPLE
    pwsh -File Invoke-AutoUpgradeScan.ps1 -Profiles web
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string[]]$Profiles = @('web', 'desktop'),
    [switch]$Online,
    [switch]$NoSnapshot,
    [string]$DshCommand,
    [ValidateRange(100, 600000)][int]$DumpTimeoutMs = 30000,
    [ValidateRange(100, 600000)][int]$OnlineBudgetMs = 60000,
    [scriptblock]$RegistryQuerier,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Registry.psm1')


function Write-ScanResult {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $result = Write-AutoUpgradeCliJson -Value $Value -DshHome $resolvedHome -OutputPath $OutputPath -Code $Code
    Write-Output $result.Json
    exit $result.Code
}


function Invoke-AutoUpgradeDistTagQuery {
    param(
        [Parameter(Mandatory = $true)][string]$Registry,
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][int]$TimeoutMs
    )

    if ($TimeoutMs -lt 1) { throw "registry '$Registry' has no remaining query budget" }

    # Invoke-RestMethod only accepts whole seconds, so a 1 ms remaining budget became a
    # 1000 ms request that could succeed long after the global deadline. A cancellable
    # HttpClient keeps the request bounded by the caller's millisecond budget, and a
    # cancelled request is reported as a failed attempt, never as a tag answer.
    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromMilliseconds($TimeoutMs))
    try {
        $response = $client.GetAsync($Uri, [System.Net.Http.HttpCompletionOption]::ResponseContentRead, $cts.Token).GetAwaiter().GetResult()
        $body = $response.Content.ReadAsStringAsync($cts.Token).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) {
            throw "registry '$Registry' returned HTTP $([int]$response.StatusCode)"
        }
        return ($body | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        $cancelled = $false
        $probe = $_.Exception
        for ($depth = 0; $null -ne $probe -and $depth -lt 8; $depth++) {
            if ($probe -is [System.OperationCanceledException]) { $cancelled = $true; break }
            $probe = $probe.InnerException
        }
        if ($cancelled) { throw "registry '$Registry' query exceeded its ${TimeoutMs} ms budget" }
        throw
    } finally {
        $cts.Dispose()
        $client.Dispose()
    }
}

function Get-ProfileDeployedBundleSet {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)

    $manifestPath = Join-Path $ProfilePath 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        return [pscustomobject]@{ known = $false; names = @() }
    }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ known = $false; names = @() }
    }
    if ($null -eq $manifest.dsh -or $null -eq $manifest.dsh.profile -or
        $null -eq $manifest.dsh.profile.PSObject.Properties['bundles']) {
        return [pscustomobject]@{ known = $false; names = @() }
    }
    $names = @($manifest.dsh.profile.bundles |
        ForEach-Object { [string]$_ } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    return [pscustomobject]@{ known = $true; names = $names }
}

function Get-HighestTagVersion {
    param([AllowNull()]$Tags)

    if ($null -eq $Tags) { return $null }
    $best = $null
    foreach ($value in $Tags.PSObject.Properties.Value) {
        $candidate = [string]$value
        if ($null -eq (ConvertTo-SemVer -Version $candidate)) { continue }
        if ($null -eq $best -or (Compare-SemVer -Left $candidate -Right $best) -gt 0) { $best = $candidate }
    }
    return $best
}

$started = Get-Date
$now = $started.ToString('o')
$homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
if (-not $homeResolution.ok) {
    $failed = Write-AutoUpgradeCliJson -Value ([ordered]@{
            ok = $false; phase = 'SCANNING'; status = 'invalid-home'; error = $homeResolution.error
        }) -OutputPath $OutputPath -Code 1
    Write-Output $failed.Json
    exit $failed.Code
}
$resolvedHome = $homeResolution.path

# `pwsh -File ... -Profiles web,desktop` arrives as one comma-joined string, so normalize here.
$profileList = @($Profiles |
    ForEach-Object { "$_" -split ',' } |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ -ne '' } |
    Select-Object -Unique)
if ($profileList.Count -eq 0) { $profileList = @('web', 'desktop') }
try {
    foreach ($profileName in $profileList) { $null = Assert-AutoUpgradeProfileName -Profile $profileName }
} catch {
    Write-ScanResult ([ordered]@{ ok = $false; phase = 'SCANNING'; error = $_.Exception.Message }) 1
}

# An explicit DshCommand is authoritative. If it does not resolve to an owning
# installation, stop before publishing a report or falling back to the ambient host.
$hostDescriptor = $null
try {
    $hostDescriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $resolvedHome -DshCommand $DshCommand
} catch {
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) {
        Write-ScanResult ([ordered]@{
                ok = $false; phase = 'SCANNING'; status = 'host-descriptor-invalid'
                reasonCode = 'HOST_BINDING_INVALID'; error = $_.Exception.Message
            }) 2
    }
}
$dshInstallation = if ($null -ne $hostDescriptor) {
    [pscustomobject]@{
        version         = $hostDescriptor.version
        source          = $hostDescriptor.source
        path            = $hostDescriptor.packageJson
        packageRoot     = $hostDescriptor.packageRoot
        nodeModulesRoot = $hostDescriptor.nodeModulesRoot
    }
} else {
    Get-DshInstallation -DshHome $resolvedHome
}

$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$reportsDir = Join-Path $dataDir 'reports'
$baselineDir = Join-Path $dataDir 'baseline'
$snapshotRoot = Join-Path $dataDir 'snapshots'
$journalPath = Join-Path $dataDir 'journal.jsonl'
$lockPath = Join-Path $dataDir 'locks\upgrade.lock'
$artifactTemplates = @(
    (Join-Path $reportsDir '{id}-scan.json')
    (Join-Path $reportsDir '{id}-scan.md')
)
foreach ($artifactProfile in $profileList) {
    $artifactTemplates += (Join-Path $baselineDir "$artifactProfile-{id}.json")
}
$stamp = New-AutoUpgradeArtifactId -Now $now -PathTemplates $artifactTemplates
$lock = $null
$result = $null
$reportJson = $null
$reportMd = $null
$reportPublished = $false

try {
    New-Item -ItemType Directory -Force -Path $reportsDir, $baselineDir, $snapshotRoot | Out-Null
    $lock = Enter-AutoUpgradeLock -Path $lockPath
    if ($null -eq $lock) {
        $busy = [ordered]@{
            ok          = $false
            phase       = 'SCANNING'
            status      = 'locked'
            generatedAt = $now
            skipped     = 'locked'
            message     = 'another transaction holds the lock'
        }
        Write-ScanResult $busy 3
    }
    Add-JournalEntry -Path $journalPath -Phase 'SCANNING' -Target ($profileList -join ',') -Op 'scan.start' -Ok $true

    $dsh = [pscustomobject]@{
        version = $dshInstallation.version
        source = $dshInstallation.source
        path = $dshInstallation.path
    }
    $gitAvailable = $null -ne (Get-Command git -ErrorAction SilentlyContinue)
    $profilesResult = [ordered]@{}
    $pending = [System.Collections.Generic.List[object]]::new()
    $scanned = 0
    $gatesOk = $true

    # Read each profile's dependency list once, then perform exactly one bounded
    # registry pass for every online package. This is what makes OnlineBudgetMs a
    # global budget instead of a per-package timeout multiplied by package count.
    $depsByProfile = @{}
    $onlinePackages = [System.Collections.Generic.List[string]]::new()
    if ($Online) { [void]$onlinePackages.Add('@deepseek-ai/dsh') }
    foreach ($profileName in $profileList) {
        $manifestPath = Join-Path $resolvedHome (Join-Path (Join-Path 'profiles' $profileName) 'package.json')
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        $profileDeps = @(Get-ProfileDependencies -DshHome $resolvedHome -Profile $profileName -Installation $dshInstallation)
        $depsByProfile[$profileName] = $profileDeps
        if (-not $Online) { continue }
        foreach ($dep in $profileDeps) {
            if ($dep.kind -ne 'npm' -or -not $dep.installed) { continue }
            $depName = [string]$dep.name
            if (-not $onlinePackages.Contains($depName)) { [void]$onlinePackages.Add($depName) }
        }
    }

    $onlineRegistry = @{}
    if ($Online -and $onlinePackages.Count -gt 0) {
        $querier = if ($null -ne $RegistryQuerier) {
            $RegistryQuerier
        } else {
            { param($RegistryName, $TargetUri, $TimeoutMs) Invoke-AutoUpgradeDistTagQuery -Registry $RegistryName -Uri $TargetUri -TimeoutMs $TimeoutMs }
        }
        $registryResults = @(Invoke-AutoUpgradeRegistryScan -Packages @($onlinePackages) -BudgetMs $OnlineBudgetMs `
                -NowUtc { [DateTimeOffset]::UtcNow } -RegistryQuerier $querier)
        foreach ($registryResult in $registryResults) {
            $onlineRegistry[[string]$registryResult.package] = $registryResult
        }
    }

    foreach ($profileName in $profileList) {
        $profileDir = Join-Path $resolvedHome (Join-Path 'profiles' $profileName)
        $manifestPath = Join-Path $profileDir 'package.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        $scanned++

        $gateResult = Invoke-DumpGate -DshCommand $DshCommand -Profile $profileName -DshHome $resolvedHome -TimeoutMs $DumpTimeoutMs
        $gate = ConvertTo-GateEvidence -Gate $gateResult
        if (-not $gate.ok) { $gatesOk = $false }
        $deps = @($depsByProfile[$profileName])
        $enriched = [System.Collections.Generic.List[object]]::new()
        $hostUnknownSeen = $false

        $skippedNames = @($gate.skippedBundles | ForEach-Object { [string]$_.name })
        $deployedBundles = Get-ProfileDeployedBundleSet -ProfilePath $profileDir
        $hostObservable = -not [bool]$gate.timedOut -and [string]::IsNullOrWhiteSpace([string]$gate.error)
        foreach ($dep in $deps) {
            $compat = Test-PluginCompatibility -Dependency $dep -DshVersion $dsh.version
            $latest = $null
            # Unknown, not false: an unqueried registry or a non-registry source proves
            # nothing about updates, so neither "update available" nor "up to date" applies.
            $updateAvailable = $null
            $pickedTag = $null
            $registryUnavailable = $false

            if ($Online -and $dep.kind -eq 'npm' -and $dep.installed) {
                $tagsResult = if ($onlineRegistry.ContainsKey([string]$dep.name)) { $onlineRegistry[[string]$dep.name] } else { $null }
                $tags = if ($null -ne $tagsResult) { $tagsResult.tags } else { $null }
                if ($null -eq $tags -or [bool]$tagsResult.registryUnavailable) {
                    $registryUnavailable = $true
                } elseif ($tags.PSObject.Properties.Name -contains 'latest') {
                    $latest = [string]$tags.latest
                    $pickedTag = 'latest'
                    if ($null -ne (ConvertTo-SemVer -Version $latest) -and $null -ne (ConvertTo-SemVer -Version $dep.installed)) {
                        $updateAvailable = (Compare-SemVer -Left $dep.installed -Right $latest) -lt 0
                    }
                }
            }

            $hostSkipped = $hostObservable -and ($skippedNames -contains [string]$dep.name)
            $hostDeployed = -not $deployedBundles.known -or ($deployedBundles.names -contains [string]$dep.name)
            $hostStatus = if (-not $hostObservable) {
                'unknown'
            } elseif (-not $hostDeployed) {
                'not-deployed'
            } elseif ($hostSkipped) {
                'skipped'
            } else {
                'not-skipped'
            }
            $gateKind = switch ($compat.gate) {
                'ok' { 'compatible' }
                'version-mismatch' { 'mismatch' }
                'broken' { 'mismatch' }
                default { 'unknown' }
            }
            $evidenceStatus = if (-not $hostObservable) {
                'unavailable'
            } elseif ($hostStatus -eq 'not-deployed') {
                'not-observed'
            } elseif ($hostStatus -eq 'skipped') {
                if ($gateKind -eq 'compatible') { 'conflict' } elseif ($gateKind -eq 'mismatch') { 'consistent' } else { 'not-comparable' }
            } else {
                if ($gateKind -eq 'compatible') { 'consistent' } elseif ($gateKind -eq 'mismatch') { 'conflict' } else { 'not-comparable' }
            }
            $evidenceReason = if ($evidenceStatus -eq 'conflict') { 'evidence-conflict' } else { $null }
            $unknownKind = if ($compat.PSObject.Properties.Name -contains 'unknownKind') { $compat.unknownKind } else { $null }
            $decision = switch ($compat.gate) {
                'ok' { if ($updateAvailable -eq $true) { 'upgrade-available' } else { 'hold' } }
                'version-mismatch' { 'pending' }
                'broken' { 'pending' }
                # A missing declaration is not "no update": nobody has yet said whether this
                # range admits the running core, so it stays in the human-review queue.
                'unknown' { 'pending' }
                default { 'hold' }
            }
            if ($hostStatus -eq 'not-deployed') {
                $decision = 'hold'
                $evidenceReason = $null
            } elseif ($evidenceStatus -eq 'conflict' -or $evidenceStatus -eq 'unavailable') {
                $decision = 'pending'
            } elseif ($hostStatus -eq 'skipped' -and $compat.gate -eq 'unknown') {
                $decision = 'pending'
            }

            $entry = [ordered]@{
                name            = $dep.name
                spec            = $dep.spec
                kind            = $dep.kind
                installed       = $dep.installed
                engines         = $dep.engines
                latest          = $latest
                updateAvailable = $updateAvailable
                # npm specs are resolved by the npm 'latest' dist-tag; git/file/tarball specs
                # carry their own source identity, so claiming an npm policy would be a lie.
                selectionPolicy = if ($dep.kind -eq 'npm') { 'npm-latest' } else { 'source-baseline' }
                pickedTag       = $pickedTag
                gate            = $compat.gate
                unknownKind     = $unknownKind
                reasons         = @($compat.reasons)
                hostStatus      = $hostStatus
                evidenceStatus  = $evidenceStatus
                evidenceReason  = $evidenceReason
                decision        = $decision
            }
            $enriched.Add($entry)

            $all = @($compat.reasons)
            $why = if ($all.Count -le 3) { $all -join '; ' } else { ($all[0..2] -join '; ') + " (+$($all.Count - 3) more)" }
            if ($hostStatus -eq 'not-deployed') {
                # Installed but not listed in profile.bundles: the host never loads it, so
                # no runtime-vs-declaration conflict can exist and no upgrade decision is due.
            } elseif ($evidenceStatus -eq 'conflict') {
                $hostSkippedThisBundle = $hostStatus -eq 'skipped'
                $conflictDetail = if ($hostSkippedThisBundle) {
                    'host dump skipped this exact bundle, so offline compatibility cannot be confirmed'
                } else {
                    'host loaded this exact bundle despite the offline range, so runtime evidence conflicts with the declaration'
                }
                $conflictWhy = if ($why) { "$why; $conflictDetail" } else { $conflictDetail }
                $conflictOptions = if ($hostSkippedThisBundle) {
                    @('按宿主实际跳过证据人工核对，不以离线声明直接升级', '保持现状')
                } else {
                    @('以宿主实际加载为准，进候选实测确认跨版本行为（需证据）', '保持现状')
                }
                $pending.Add([ordered]@{
                        item       = $dep.name
                        why        = $conflictWhy
                        reasonKind = 'evidence-conflict'
                        options    = $conflictOptions
                    })
            } elseif ($compat.gate -eq 'version-mismatch' -or $compat.gate -eq 'broken') {
                $pending.Add([ordered]@{
                        item       = $dep.name
                        why        = $why
                        reasonKind = $compat.gate
                        options    = @('等上游适配后重试', '开版本豁免并进候选实测（需证据）', '保持现状')
                    })
            } elseif ($compat.gate -eq 'unknown') {
                if ($unknownKind -eq 'host-unknown') {
                    $hostUnknownSeen = $true
                } else {
                    $options = if ($hostStatus -eq 'skipped') {
                        @('按宿主跳过证据人工确认声明面', '保持现状，不做自动升级判定')
                    } elseif ($unknownKind -eq 'no-declaration') {
                        @('按源码/锁文件补齐兼容声明后再判定', '进候选实测（需证据）', '保持现状')
                    } elseif ($unknownKind -eq 'invalid-range') {
                        @('修正/确认兼容声明后再判定', '进候选实测（需证据）', '保持现状')
                    } else {
                        @('运行时确认 peer 是否由宿主或客户端内置', '进候选实测（需证据）', '保持现状')
                    }
                    $pending.Add([ordered]@{
                            item       = $dep.name
                            why        = $why
                            reasonKind = if ($hostStatus -eq 'skipped') { 'host-skipped' } else { $unknownKind }
                            options    = $options
                        })
                }
            } elseif ($registryUnavailable) {
                $pending.Add([ordered]@{
                        item       = $dep.name
                        why        = 'no dist-tag registry responded; update state is unavailable'
                        reasonKind = 'registry-unavailable'
                        options    = @('稍后重试在线扫描', '保持现状，不做版本判定')
                    })
            } elseif ($updateAvailable) {
                $pending.Add([ordered]@{
                        item       = $dep.name
                        why        = "installed $($dep.installed), latest $latest"
                        reasonKind = 'update-available'
                        options    = @('进候选做 A/B', '暂钉当前版本')
                    })
            }
        }

        if ($hostUnknownSeen) {
            $pending.Add([ordered]@{
                    item       = "$profileName/host"
                    why        = 'host version could not be resolved, so every compatibility claim is unknown'
                    reasonKind = 'host-unknown'
                    options    = @('修复/显式指定 DSH 安装后重扫', '保持现状，不做升级判定')
                })
        }

        $snapshot = $null
        if (-not $NoSnapshot) {
            $snapshot = New-ProfileSnapshot -DshHome $resolvedHome -Profile $profileName -SnapshotRoot $snapshotRoot -Now $now -DshVersion $dsh.version
        }

        $profileResult = [ordered]@{
            gate         = $gate
            snapshot     = if ($snapshot) { [ordered]@{ id = $snapshot.id; path = $snapshot.path; files = $snapshot.fileCount } } else { $null }
            dependencies = @($enriched)
        }
        $profilesResult[$profileName] = $profileResult

        $baseline = [ordered]@{
            schemaVersion = 1
            generatedAt   = $now
            profile       = $profileName
            dshVersion    = $dsh.version
            gate          = $profileResult.gate
            snapshot      = $profileResult.snapshot
            dependencies  = @($enriched)
        }
        $safeBaseline = ConvertTo-AutoUpgradeSafeValue -Value $baseline -DshHome $resolvedHome
        $baselinePath = Assert-AutoUpgradePathWithin -Path (Join-Path $baselineDir "$profileName-$stamp.json") -Root $baselineDir
        Write-TextAtomic -Path $baselinePath -Text ((ConvertTo-CanonicalJson -Value $safeBaseline) + "`n")
    }

    # Core update check (only when online; never on by default).
    if ($Online) {
        $coreRegistry = $onlineRegistry['@deepseek-ai/dsh']
        $coreTags = if ($null -ne $coreRegistry) { $coreRegistry.tags } else { $null }
        $coreLatest = if ($null -ne $coreTags) { Get-HighestTagVersion -Tags $coreTags } else { $null }
        if ($null -eq $coreTags) {
            $pending.Add([ordered]@{
                    item              = 'DSH core'
                    why               = 'no dist-tag registry responded; core update state is unavailable'
                    reasonKind        = 'registry-unavailable'
                    selectionPolicy   = 'latest-tag'
                    includePrerelease = $true
                    pickedTag         = $null
                    options           = @('稍后重试在线扫描', '保持当前版本，不做升级判定')
                })
        } else {
            $coreHighest = Get-HighestTagVersion -Tags $coreTags
            $availableTags = [ordered]@{}
            $highestTagName = $null
            foreach ($property in $coreTags.PSObject.Properties) {
                $availableTags[[string]$property.Name] = [string]$property.Value
                if ([string]$property.Value -eq [string]$coreHighest) { $highestTagName = [string]$property.Name }
            }
            # A default install takes the `latest` dist-tag, so that is the version an operator
            # actually lands on. Other tags (next/alpha/rc/...) are recorded for auditability but
            # never recommended silently: promoting a production host onto an alpha because it
            # happens to sort highest is a decision, not a default.
            $corePolicy = 'latest-tag'
            $corePickedTag = 'latest'
            $coreTarget = if ($coreTags.PSObject.Properties.Name -contains 'latest') { [string]$coreTags.latest } else { $null }
            if (-not $coreTarget) {
                $corePolicy = 'highest-tag'
                $corePickedTag = $highestTagName
                $coreTarget = $coreHighest
            }
            if ($coreTarget -and $dsh.version -and (Compare-SemVer -Left $dsh.version -Right $coreTarget) -lt 0) {
                $why = "running $($dsh.version), $corePickedTag dist-tag $coreTarget"
                if ($highestTagName -and $coreHighest -and $highestTagName -ne $corePickedTag) {
                    $why += "; highest tag '$highestTagName' is $coreHighest and is only recorded, not recommended"
                }
                $pending.Add([ordered]@{
                        item              = 'DSH core'
                        why               = $why
                        reasonKind        = 'core-update-available'
                        selectionPolicy   = $corePolicy
                        includePrerelease = $true
                        pickedTag         = $corePickedTag
                        pickedVersion     = $coreTarget
                        availableTags     = $availableTags
                        # The common blocker is one third-party plugin refusing the new runtime
                        # contract, so the option that actually finishes the upgrade comes first.
                        options           = @(
                            '禁用不兼容插件并继续升级 core（Verify -IsolateBundles）'
                            '走单端候选路线'
                            '等稳定窗口再升'
                        )
                    })
            }
        }
    }

    $deployment = Get-AutoUpgradeDeploymentState -ScriptRoot $PSScriptRoot -DshHome $resolvedHome
    if ($deployment.driftReason -in @('version-drift', 'unversioned-copy')) {
        $pending.Add([ordered]@{
                item            = 'auto-upgrade/scripts'
                why             = "deployed scripts '$($deployment.markerVersion)' do not match the installed plugin '$($deployment.installedVersion)'"
                reasonKind      = 'deployment-scripts-stale'
                selectionPolicy = 'deployed-copy'
                options         = @(
                    '刷新部署脚本（Install-AutoUpgradeRuntime.ps1 -Force）'
                    '检查插件是否安装到该 profile'
                    '保持现状（报告命令会指向旧脚本）'
                )
            })
    }
    # A profile can hold the plugin in `dependencies` while its `dsh.profile.bundles` entry is
    # gone. The host then never loads the bundle: every reported command still exists on disk,
    # but the skills are absent and the transaction cannot be executed from the host. This is
    # a different failure from a stale script copy, and it needs its own repair step.
    $registration = Get-AutoUpgradeRegistrationState -DshHome $resolvedHome
    $scannedProfiles = @($profileList | ForEach-Object { [string]$_ })
    foreach ($unregistered in @($registration.unregistered)) {
        if ($scannedProfiles.Count -gt 0 -and $scannedProfiles -notcontains [string]$unregistered) { continue }
        $pending.Add([ordered]@{
                item            = "auto-upgrade/registration:$unregistered"
                why             = "dsh-auto-upgrade is installed in profile '$unregistered' but is not listed in dsh.profile.bundles, so the host never loads it: its skills and tools are unavailable"
                reasonKind      = 'registration-not-registered'
                selectionPolicy = 'plugin-registration'
                options         = @(
                    "重新注册到 bundle 列表（Repair-AutoUpgradeRegistration.ps1 -Profile $unregistered）"
                    "重装插件（dsh plugin --profile $unregistered add <tarball>）"
                    '保持现状（该 profile 故意不加载本插件）'
                )
            })
    }
    $inventory = Get-AutoUpgradeTransactionInventory -DataDir $dataDir
    $corruptPaths = @($inventory.corruptPaths)
    foreach ($corruptPath in $corruptPaths) {
        $pending.Add([ordered]@{
                item       = "transaction/$(Split-Path -Leaf $corruptPath)"
                why        = 'transaction record is unreadable; active ownership cannot be proven'
                reasonKind = 'corrupt-transaction-record'
                options    = @('保留现有入口并人工检查 tx 文件', '从备份恢复有效事务记录', '不删除现场，先读 journal')
            })
    }
    # `failed` is a verdict, not a running owner: the worker that produced it is gone, so
    # counting it as active would keep a completed failure looking like a live transaction.
    # It still needs a convergent next step, so it gets its own pending item below.
    $failedRecords = @($inventory.records | Where-Object { [string]$_.phase -eq 'failed' } |
            Sort-Object -Property @{ Expression = { Get-AutoUpgradeUtcSortTicks -Value $_.createdAt } } -Descending)
    foreach ($failedRecord in @($failedRecords | Select-Object -First 3)) {
        $pending.Add([ordered]@{
                item            = "transaction/$([string]$failedRecord.txnId)"
                why             = "transaction ended failed and was never converged: $([string]$failedRecord.error)"
                reasonKind      = 'failed-transaction-unconverged'
                selectionPolicy = 'failed-terminal'
                options         = @(
                    '重跑 verify（候选仍在 shadow/ 下，可复用）'
                    '用 Restore 收敛该事务到 rolled-back/aborted（先 -DryRun）'
                    '保留现场并读 journal 之后再决定'
                )
            })
    }
    $active = @($inventory.records | Where-Object { [string]$_.phase -notin @('committed', 'rolled-back', 'aborted', 'failed') })
    $closedUnverified = @($inventory.records | Where-Object { Test-AutoUpgradeClosedUnverified -Record $_ })
    $latestClosed = $closedUnverified | Sort-Object -Property @{ Expression = { Get-AutoUpgradeUtcSortTicks -Value $_.createdAt } } -Descending | Select-Object -First 1
    $multipleActive = $active.Count -gt 1
    if ($multipleActive) {
        $pending.Add([ordered]@{
                item       = 'transaction/ambiguous-active'
                why        = "multiple non-terminal transactions exist: $((@($active | ForEach-Object { [string]$_.txnId })) -join ', ')"
                reasonKind = 'multiple-active-transactions'
                options    = @('保留现有入口并人工核对 tx/journal', '用 Restore -DryRun 逐个确认现场，不删除目录')
            })
    }

    if ($null -ne $latestClosed) {
        $pending.Add([ordered]@{
                item       = "transaction/$([string]$latestClosed.txnId)"
                why        = 'CloseFailed finished without independent verification (closed-unverified); the scan refuses to treat the live tree as healthy'
                reasonKind = 'close-failed-unverified'
                options    = @('人工核对 tx/journal 与实际生产状态', '用 Restore -TxnId 做一次只读预演，不自动删除现场')
            })
    }
    $attentionKind = if ($corruptPaths.Count -gt 0) {
        'corrupt-transaction-record'
    } elseif ($multipleActive) {
        'multiple-active-transactions'
    } elseif ($null -ne $latestClosed) {
        'close-failed-unverified'
    } else {
        $null
    }
    $attentionTitle = if ($attentionKind -eq 'corrupt-transaction-record') {
        'ATTENTION（事务记录损坏）'
    } elseif ($attentionKind -eq 'multiple-active-transactions') {
        'ATTENTION（多个非终态事务）'
    } elseif ($attentionKind -eq 'close-failed-unverified') {
        'ATTENTION（CloseFailed 未验证）'
    } else {
        $null
    }
    $attentionParts = @()
    if ($corruptPaths.Count -gt 0) {
        $attentionParts += '存在无法解析的事务记录；扫描没有猜测活跃事务。'
    }
    if ($multipleActive) {
        $attentionParts += "同时存在多个非终态事务（$(($active | ForEach-Object { [string]$_.txnId }) -join '、')）；扫描没有猜测唯一 owner。"
    }
    if ($null -ne $latestClosed) {
        $attentionParts += "事务 $([string]$latestClosed.txnId) 的 CloseFailed 结果未被独立验证（closed-unverified）；扫描不会把现场当作健康，也不会自动清除该提醒。"
    }
    $attentionSummary = $attentionParts -join ' '
    $collectionDurationMs = [int]((Get-Date) - $started).TotalMilliseconds
    $durationMs = $collectionDurationMs
    $result = [ordered]@{
        ok                 = ($scanned -gt 0)
        status             = if ($scanned -gt 0) { 'completed' } else { 'no-profiles' }
        gatesOk            = $gatesOk
        phase              = if ($null -ne $attentionKind) { 'ATTENTION' } else { 'SCANNED' }
        attention          = $attentionKind
        corruptTransactions = @($corruptPaths | ForEach-Object { Split-Path -Leaf $_ })
        generatedAt        = $now
        mode               = 'scan'
        dsh                = [ordered]@{ version = $dsh.version; source = $dsh.source }
        tooling            = [ordered]@{ git = $gitAvailable; online = [bool]$Online; onlineBudgetMs = if ($Online) { $OnlineBudgetMs } else { $null } }
        profiles           = $profilesResult
        pending            = @($pending)
        evidenceRoot       = '$DSH_HOME/auto-upgrade'
        deployment         = [ordered]@{
            deployedRoot     = $deployment.deployedScriptsRoot
            markerVersion    = $deployment.markerVersion
            installedVersion = $deployment.installedVersion
            driftReason      = $deployment.driftReason
        }
        retentionDeleted   = 0
        retentionSkipped   = $null
        retentionMalformedSkipped = 0
        collectionDurationMs = $collectionDurationMs
        durationMs         = $durationMs
    }

    $reportJson = Join-Path $reportsDir "$stamp-scan.json"
    $reportMd = Join-Path $reportsDir "$stamp-scan.md"
    $reportRef = '$DSH_HOME/auto-upgrade/reports/' + (Split-Path -Leaf $reportMd)
    $safeResult = ConvertTo-AutoUpgradeSafeValue -Value $result -DshHome $resolvedHome
    Write-TextAtomic -Path $reportJson -Text ((ConvertTo-CanonicalJson -Value $safeResult) + "`n")
    Write-ScanReport -Result ([pscustomobject]$safeResult) -Path $reportMd -DshHome $resolvedHome
    $reportPublished = $true

    try {
        $retention = Invoke-AutoUpgradeRetention -DshHome $resolvedHome -JournalPath $journalPath
    } catch {
        $retention = [pscustomobject]@{ ok = $false; skipped = $null; deleted = 0; errors = @($_.Exception.Message) }
    }
    if (@($retention.errors).Count -gt 0) {
        $pending.Add([ordered]@{
                item       = 'artifact-retention'
                why        = (@($retention.errors) -join '; ')
                reasonKind = 'retention-failed'
                options    = @('检查 auto-upgrade 下被占用的旧工件', '保持现状，稍后重扫')
            })
    }
    $result['pending'] = @($pending)
    $result['retentionDeleted'] = [int]$retention.deleted
    $result['retentionSkipped'] = $retention.skipped
    $result['retentionMalformedSkipped'] = [int]$retention.malformedSkipped
    if (@($retention.errors).Count -gt 0) {
        $result['retentionErrors'] = @($retention.errors)
    } else {
        $result.Remove('retentionErrors')
    }
    $knownState = Get-AutoUpgradeState -DshHome $resolvedHome
    $knownActive = if ($knownState.Contains('activeTransaction')) { [string]$knownState['activeTransaction'] } else { $null }
    $activeRecord = $null
    if (-not [string]::IsNullOrWhiteSpace($knownActive)) {
        $activeRecord = $active | Where-Object { $_.txnId -eq $knownActive } | Select-Object -First 1
    }
    if ($null -eq $activeRecord -and $active.Count -gt 0) {
        $activeRecord = $active | Sort-Object -Property @{ Expression = { Get-AutoUpgradeUtcSortTicks -Value $_.createdAt } } -Descending | Select-Object -First 1
    }

    if ($null -ne $attentionKind) {
        $null = Set-AutoUpgradeStateValues -DshHome $resolvedHome -Values ([ordered]@{
                phase        = 'ATTENTION'
                attention    = $attentionKind
                lastScan     = $now
                lastReport   = $reportRef
                lastScanOk   = $result.ok
                lastGatesOk  = $gatesOk
                profile      = $profileList
            })
        $currentEntry = Join-Path $resolvedHome 'AUTO-UPGRADE-START-HERE.md'
        if ($attentionKind -eq 'close-failed-unverified') {
            $closedId = [string]$latestClosed.txnId
            $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $closedId -Phase $attentionTitle `
                -Summary $attentionSummary `
                -ProductionState '不确定。CloseFailed 未独立验证；不要删除 tx、shadow 或 quarantine，也不要假定 live 已恢复。' `
                -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $closedId)) `
                -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-scan.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$closedId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                -Now $now
        } elseif (-not (Test-Path -LiteralPath $currentEntry -PathType Leaf)) {
            $entryText = Format-AutoUpgradeEntryText -Phase $attentionTitle `
                -Summary $attentionSummary `
                -ProductionState '需要人工检查 auto-upgrade/tx；不要删除 tx、shadow 或 quarantine。' `
                -RecoveryCommand '手动检查 $env:DSH_HOME/auto-upgrade/tx 与 journal 末 50 行' `
                -Evidence '- 报告：$DSH_HOME/auto-upgrade/reports/ · 日志：$DSH_HOME/auto-upgrade/journal.jsonl' `
                -Now $now
            Write-TextAtomic -Path $currentEntry -Text (ConvertTo-AutoUpgradeSafeText -Text $entryText -DshHome $resolvedHome)
        }
    } elseif ($null -ne $activeRecord) {
        $activeId = [string]$activeRecord.txnId
        $null = Set-AutoUpgradeStateValues -DshHome $resolvedHome -Values ([ordered]@{
                phase             = [string]$activeRecord.phase
                attention         = $null
                activeTransaction = $activeId
                lastScan          = $now
                lastReport        = $reportRef
                lastScanOk        = $result.ok
                lastGatesOk       = $gatesOk
                profile           = $profileList
            })
        $currentEntry = Join-Path $resolvedHome 'AUTO-UPGRADE-START-HERE.md'
        $entryText = if (Test-Path -LiteralPath $currentEntry -PathType Leaf) { Get-Content -LiteralPath $currentEntry -Raw } else { '' }
        if ($entryText -notmatch [regex]::Escape($activeId)) {
            $productionTouched = [string]$activeRecord.phase -in @('promoting', 'promoted', 'rolling-back', 'failed')
            $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $activeId -Phase "ACTIVE（$($activeRecord.phase) $activeId）" `
                -Summary "扫描已完成，但事务 $activeId 仍未终结；扫描没有清除或改变该事务。" `
                -ProductionState $(if ($productionTouched) { '可能已动。事务处于切换/恢复路径，先运行恢复预演并按 tx/journal 判断现场。' } else { '未动。候选仍隔离在 shadow/ 下；扫描没有安装或切换。' }) `
                -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $activeId)) `
                -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-scan.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$activeId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                -Now $now
        }
    } else {
        $null = Set-AutoUpgradeStateValues -DshHome $resolvedHome -Values ([ordered]@{
                phase             = 'IDLE'
                attention         = $null
                activeTransaction = $null
                lastScan          = $now
                lastReport        = $reportRef
                lastScanOk        = $result.ok
                lastGatesOk       = $gatesOk
                profile           = $profileList
            })
        $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -Phase 'IDLE（只读扫描完成）' `
            -Summary "已扫描 $scanned 个 profile，共 $(@($pending).Count) 条待决事项。没有执行任何安装或切换。" `
            -ProductionState '未动。本阶段只读：只读 package.json / node_modules 元数据、跑 --dump-default-config、复制快照。' `
            -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeScan.ps1' -Arguments @('-Profiles', ($profileList -join ','))) `
            -Evidence ('- 报告：$DSH_HOME/auto-upgrade/reports/' + $stamp + '-scan.md' + "`n" + '- 快照：$DSH_HOME/auto-upgrade/snapshots/' + "`n" + '- 事务日志：$DSH_HOME/auto-upgrade/journal.jsonl') `
            -Now $now
    }

    # The first report is a crash-safe snapshot. Now that retention, state and the entry have
    # settled, publish one final duration that covers all of that work and reuse it in the
    # journal and CLI summary. The final report write itself is the only residual cost.
    $durationMs = [int]((Get-Date) - $started).TotalMilliseconds
    $result['durationMs'] = $durationMs
    $safeResult = ConvertTo-AutoUpgradeSafeValue -Value $result -DshHome $resolvedHome
    Write-TextAtomic -Path $reportJson -Text ((ConvertTo-CanonicalJson -Value $safeResult) + "`n")
    Write-ScanReport -Result ([pscustomobject]$safeResult) -Path $reportMd -DshHome $resolvedHome

    Add-JournalEntry -Path $journalPath -Phase 'SCANNED' -Target ($profileList -join ',') -Op 'scan.end' -Ok ([bool]$result.ok) -Detail ([ordered]@{ profiles = $scanned; pending = @($pending).Count; gatesOk = $gatesOk; durationMs = $durationMs; activeTransaction = if ($null -eq $attentionKind -and $activeRecord) { $activeRecord.txnId } else { $null }; corruptRecords = $corruptPaths.Count; multipleActiveRecords = $multipleActive; retentionDeleted = $retention.deleted })

    $summary = [ordered]@{
        ok                   = $result.ok
        status               = $result.status
        gatesOk              = $gatesOk
        phase                = [string]$result.phase
        attention            = $attentionKind
        corruptTransactions  = @($corruptPaths | ForEach-Object { Split-Path -Leaf $_ })
        generatedAt          = $now
        dsh                  = $dsh.version
        profiles             = @($profilesResult.Keys)
        pending              = @($pending).Count
        report               = $reportMd
        retentionDeleted     = [int]$retention.deleted
        retentionSkipped     = $retention.skipped
        retentionMalformedSkipped = [int]$retention.malformedSkipped
        durationMs           = $durationMs
    }
    Write-ScanResult $summary $(if ($result.ok) { 0 } else { 3 })
} catch {
    $message = $_.Exception.Message
    $failurePhase = if ($null -ne $result) { [string]$result.phase } else { 'SCANNING' }
    try { Add-JournalEntry -Path $journalPath -Phase $failurePhase -Target ($profileList -join ',') -Op 'scan.error' -Ok $false -Detail @{ error = $message } } catch { }
    $failure = [ordered]@{
        ok    = $false
        phase = $failurePhase
        error = ConvertTo-AutoUpgradeSafeText -Text $message -DshHome $resolvedHome
    }
    if ($null -ne $result) {
        $failure.status = [string]$result.status
        $failure.gatesOk = [bool]$result.gatesOk
        $failure.retentionDeleted = [int]$result.retentionDeleted
        $failure.retentionSkipped = $result.retentionSkipped
        $failure.retentionMalformedSkipped = [int]$result.retentionMalformedSkipped
    }
    if ($reportPublished) {
        $failure.report = $reportMd
        $failure.reportJson = $reportJson
    }
    Write-ScanResult $failure 1
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
