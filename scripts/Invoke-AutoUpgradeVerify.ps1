#requires -Version 7.0
<#
.SYNOPSIS
    Build a candidate profile and verify it without touching production.

.DESCRIPTION
    Copies the live profile's manifest files into an isolated candidate home, installs
    the requested spec there, validates the candidate shape, then runs the bundle-layer
    dump gate and the isolated boot gate. The transaction reaches `verified` only after
    both gates pass *and* the report/entry evidence is finalised.

    `-NoBoot` is rehearsal-only: it produces phase `rehearsed`, which Switch refuses to
    promote. A real candidate must include boot evidence.

.PARAMETER TargetType
    `Plugin` (default) stages one profile dependency. `Core` stages the DSH runtime itself:
    npm installs an exact `@deepseek-ai/dsh` closure into `shadow/<txn>/core`, the live
    profile is cloned into that candidate home, and every deployed bundle must survive the
    dump gate without a skip.

.PARAMETER Plugin
    Package name to stage, e.g. `dsh-lit-search`. `Core` accepts only `@deepseek-ai/dsh`.

.PARAMETER Spec
    Version or source spec to install, e.g. `0.1.4`, `file:C:/x/y.tgz`, `github:a/b#sha`.
    `Core` requires an exact semver, e.g. `0.2.2-rc.2`.

.PARAMETER SkipInstall
    Rehearsal mode: use `-CandidatePath` as-is instead of running the install.
    For core it must be an existing `@deepseek-ai/dsh` package root. The candidate must
    still have a parseable manifest and all declared dependencies.

.PARAMETER IsolateBundles
    Core only, real boot only: probe the candidate with every profile bundle disabled,
    then enable bounded batches to identify bundles that crash the new core. Failed
    bundles are written as `disabled: true` entries in the candidate profile patch so the
    final boot enables every verified bundle. This is candidate verification, not the
    Switch staged-activation sequence.

.PARAMETER NoAutoIsolate
    Core only: disable the automatic isolation fallback. By default a boot failure whose
    dead entries the host named runs bundle isolation once and then re-boots, because the
    common real-world case is one third-party plugin refusing the new runtime contract.
    Unattributed failures are never auto-isolated; `-NoAutoIsolate` forces that manual
    reading for every failure.

.PARAMETER InstallTimeoutMs
    Hard ceiling for the candidate install. On timeout the whole process tree is killed,
    the transaction becomes failed, and the lock is released.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$Profile = 'web',
    [ValidateSet('Plugin', 'Core')][string]$TargetType = 'Plugin',
    [string]$Plugin,
    [string]$Spec,
    [switch]$SkipInstall,
    [string]$CandidatePath,
    [switch]$NoBoot,
    [switch]$IsolateBundles,
    [switch]$NoAutoIsolate,
    [switch]$AddBundle,
    [switch]$AllowDependencyDrift,
    [string]$DshCommand,
    [string]$PnpmCommand,
    [string]$ToolProbePath,
    [ValidateRange(100, 1800000)][int]$InstallTimeoutMs = 900000,
    [ValidateRange(100, 600000)][int]$BootTimeoutMs = 120000,
    [ValidateRange(1, 120)][int]$BootProbeTimeoutSeconds = 10,
    [ValidateRange(0, 120)][int]$BootSettleSeconds = 15,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Isolation.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Evidence.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.DependencyDrift.psm1')

$started = Get-Date
$now = $started.ToString('o')
$homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
if (-not $homeResolution.ok) {
    $failed = Write-AutoUpgradeCliJson -Value ([ordered]@{
            ok = $false; phase = 'VERIFY'; status = 'invalid-home'; error = $homeResolution.error
        }) -OutputPath $OutputPath -Code 1
    Write-Output $failed.Json
    exit $failed.Code
}
$resolvedHome = $homeResolution.path
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$liveProfile = Join-Path $resolvedHome (Join-Path 'profiles' $Profile)
$journalPath = Join-Path $dataDir 'journal.jsonl'
$reportsDir = Join-Path $dataDir 'reports'
$txn = $null
$txnId = $null
$snapshot = $null
$lock = $null
$verificationFinalized = $false
$expectedFailureCode = 1
$report = $null
$isolation = $null
$inactiveBundles = @()
$jsonPath = $null
$isCore = $TargetType -eq 'Core'
if ($IsolateBundles -and -not $isCore) { throw '-IsolateBundles is only valid with -TargetType Core' }
if ($IsolateBundles -and $NoBoot) { throw '-IsolateBundles requires real boot evidence; remove -NoBoot' }
$candidateHome = $null
$candidateProfile = $null
$coreDir = $null
$corePackageRoot = $null
$gateCommand = $DshCommand
$coreNode = $null
$promotionHostDescriptor = $null

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $result = Write-AutoUpgradeCliJson -Value $Value -DshHome $resolvedHome -OutputPath $OutputPath -Code $Code
    Write-Output $result.Json
    exit $result.Code
}

function Save-RecordObject {
    param([Parameter(Mandatory = $true)]$Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Write-VerifyMarkdown {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Snapshot,
        [Parameter(Mandatory = $true)]$DumpGate,
        [Parameter(Mandatory = $true)][string]$BootLine,
        [Parameter(Mandatory = $true)][string]$Conclusion,
        [Parameter(Mandatory = $true)][string]$NextLine
    )
    $md = @"
# 候选验证 · $Profile · $Plugin@$Spec

- 事务：``$txnId``
- 结论：$Conclusion
- 验证级别：$achievedLevel
- 快照：``$($Snapshot.id)``

## 闸门
- dump-default：exit=$($DumpGate.exitCode)，timedOut=$($DumpGate.timedOut)，warnings=$($DumpGate.warnings)$(if ($DumpGate.error) { "，error=$($DumpGate.error)" })
$BootLine

## 下一步
$NextLine
"@
    Write-TextAtomic -Path $Path -Text (ConvertTo-AutoUpgradeSafeText -Text $md -DshHome $resolvedHome)
}

function Resolve-PnpmInvocation {
    param([string]$Override)

    $command = $Override
    if ([string]::IsNullOrWhiteSpace($command)) {
        $portable = Join-Path $resolvedHome 'dsh-runtimes\dsh-primary-runtime\dependencies\pnpm\bin\pnpm.mjs'
        if (Test-Path -LiteralPath $portable -PathType Leaf) {
            $command = $portable
        } else {
            $found = Get-Command pnpm -ErrorAction SilentlyContinue
            if ($null -eq $found -or -not $found.Source) {
                throw 'candidate build needs pnpm (neither the runtime pnpm.mjs nor pnpm on PATH was found)'
            }
            $command = $found.Source
        }
    }
    if (-not (Test-Path -LiteralPath $command -PathType Leaf)) { throw "pnpm command not found: $command" }
    $command = (Resolve-Path -LiteralPath $command).Path

    if ($command -match '\.ps1$') {
        $shim = $null
        foreach ($ext in @('.cmd', '.exe', '.bat')) {
            $candidate = [System.IO.Path]::ChangeExtension($command, $ext)
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $shim = $candidate; break }
        }
        if (-not $shim) { throw "pnpm resolved to a PowerShell script with no executable shim: $command" }
        $command = $shim
    }

    if ($command -match '\.mjs$') {
        $node = $null
        $nodeCandidates = @(
            (Join-Path $resolvedHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node\node.exe')
            (Join-Path $resolvedHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node\node')
        )
        foreach ($candidate in $nodeCandidates) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $node = $candidate; break }
        }
        if (-not $node) {
            $foundNode = Get-Command node -ErrorAction SilentlyContinue
            if ($foundNode -and $foundNode.Source) { $node = $foundNode.Source }
        }
        if (-not $node) { throw 'candidate build needs node to run the pnpm .mjs entrypoint' }
        return [pscustomobject]@{ FilePath = $node; Arguments = @($command, 'install', '--ignore-scripts', '--prefer-offline') }
    }

    return [pscustomobject]@{ FilePath = $command; Arguments = @('install', '--ignore-scripts', '--prefer-offline') }
}

function Resolve-NpmInvocation {
    param([AllowNull()][string]$NodePath)
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($NodePath)) {
        $nodeDir = Split-Path -Parent $NodePath
        $candidates += (Join-Path $nodeDir 'npm.cmd')
        $candidates += (Join-Path $nodeDir 'npm')
    }
    $found = Get-Command npm.cmd -ErrorAction SilentlyContinue
    if ($found -and $found.Source) { $candidates += $found.Source }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return (Resolve-Path -LiteralPath $candidate).Path }
    }
    throw 'core candidate build needs npm (npm.cmd was not found next to node or on PATH)'
}

function Assert-CoreSpec {
    param([string]$CoreSpec)
    if ($CoreSpec -notmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') {
        throw "core verification accepts an exact semver only, got '$CoreSpec'"
    }
}

function Assert-CorePackageRoot {
    param(
        [Parameter(Mandatory = $true)][string]$PackageRoot,
        [Parameter(Mandatory = $true)][string]$ExpectedVersion
    )
    $manifestPath = Join-Path $PackageRoot 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'core candidate package.json is missing' }
    if (-not (Test-Path -LiteralPath (Join-Path $PackageRoot 'lib\bin.js') -PathType Leaf)) { throw 'core candidate lib/bin.js is missing' }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
    if ([string]$manifest['name'] -cne '@deepseek-ai/dsh') { throw "core candidate package is '$($manifest['name'])', expected @deepseek-ai/dsh" }
    if ([string]$manifest['version'] -cne $ExpectedVersion) {
        throw "core candidate version '$($manifest['version'])' does not match '$ExpectedVersion'"
    }
    $rootFull = [System.IO.Path]::GetFullPath($PackageRoot).TrimEnd('\') + '\'
    $reparse = @(Get-ChildItem -LiteralPath $PackageRoot -Recurse -Force -ErrorAction Stop |
            Where-Object { ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 })
    foreach ($item in $reparse) {
        $targets = @($item.Target)
        if ($targets.Count -eq 0) { throw "core candidate has an unresolved reparse point: $($item.FullName)" }
        foreach ($target in $targets) {
            $resolved = if ([System.IO.Path]::IsPathRooted([string]$target)) {
                [System.IO.Path]::GetFullPath([string]$target)
            } else {
                [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $item.FullName) ([string]$target)))
            }
            if (-not $resolved.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "core candidate reparse point escapes the package root: $($item.FullName) -> $resolved"
            }
        }
    }
    return $manifest
}

function Assert-CoreClosure {
    param(
        [Parameter(Mandatory = $true)][string]$PackageRoot,
        [Parameter(Mandatory = $true)]$Manifest
    )
    $dependencies = if ($Manifest.Contains('dependencies') -and $null -ne $Manifest['dependencies']) { $Manifest['dependencies'] } else { @{} }
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($dependency in @($dependencies.Keys)) {
        $dependencyManifest = Join-Path $PackageRoot (Join-Path 'node_modules' (Join-Path ([string]$dependency) 'package.json'))
        if (-not (Test-Path -LiteralPath $dependencyManifest -PathType Leaf)) { $missing.Add([string]$dependency) }
    }
    if ($missing.Count -gt 0) {
        throw "core candidate is missing nested direct dependencies: $($missing -join ', ')"
    }
    $cordis = Join-Path $PackageRoot 'node_modules\@deepseek-ai\cordis\package.json'
    if (-not (Test-Path -LiteralPath $cordis -PathType Leaf)) {
        throw 'core candidate has no nested @deepseek-ai/cordis dependency'
    }
}

function Assert-CoreNodeRequirement {
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)][string]$NodeVersion
    )
    $engines = if ($Manifest.Contains('engines')) { $Manifest['engines'] } else { $null }
    if ($null -eq $engines) { return }
    $range = $null
    if ($engines -is [System.Collections.IDictionary]) {
        if ($engines.Contains('node')) { $range = [string]$engines['node'] }
    } elseif ($null -ne $engines.node) {
        $range = [string]$engines.node
    }
    if ([string]::IsNullOrWhiteSpace($range)) { return }
    try {
        $satisfied = Test-SemVerRange -Version $NodeVersion -Range $range
    } catch {
        throw "core candidate declares unparsable engines.node '$range': $($_.Exception.Message)"
    }
    if (-not $satisfied) {
        throw "core candidate requires node '$range', resolved node reports '$NodeVersion'"
    }
}

function New-CoreCandidateShim {
    param(
        [Parameter(Mandatory = $true)][string]$CoreDir,
        [Parameter(Mandatory = $true)][string]$NodePath,
        [Parameter(Mandatory = $true)][string]$PackageRoot
    )
    $shimDir = Join-Path $CoreDir 'bin'
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
    $shim = Join-Path $shimDir 'dsh.cmd'
    $line = "@echo off`r`n`"$NodePath`" `"$(Join-Path $PackageRoot 'lib\bin.js')`" %*`r`n"
    Write-TextAtomic -Path $shim -Text $line
    return $shim
}

function Set-AutoUpgradeCandidateBundleActivation {
    param(
        [Parameter(Mandatory = $true)][string]$CandidateProfile,
        [Parameter(Mandatory = $true)][string]$Plugin,
        [Parameter(Mandatory = $true)][string]$ProfileName,
        [switch]$AddBundle
    )

    $manifestPath = Join-Path $CandidateProfile 'package.json'
    $manifest = Get-JsonFile -Path $manifestPath
    $bundles = @()
    if ($manifest.Contains('dsh')) {
        $dsh = $manifest['dsh']
        if ($null -ne $dsh -and $dsh -is [System.Collections.IDictionary] -and $dsh.Contains('profile')) {
            $profileSection = $dsh['profile']
            if ($null -ne $profileSection -and $profileSection -is [System.Collections.IDictionary] -and $profileSection.Contains('bundles')) {
                $bundles = @(@($profileSection['bundles']) |
                        Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
                        ForEach-Object { [string]$_ })
            }
        }
    }

    if ($bundles.Count -eq 0) {
        # Fixture profiles and config-only profiles legitimately declare no bundle list; the
        # boot gate still proves they start, so this is a no-op rather than a failure.
        return [ordered]@{
            targetPresent   = $false
            bundlesDeclared = 0
            added           = @()
            note            = "profile '$ProfileName' declares no dsh.profile.bundles; activation is decided by the profile itself"
        }
    }

    if (@($bundles | Where-Object { $_ -ieq $Plugin }).Count -gt 0) {
        return [ordered]@{ targetPresent = $true; bundlesDeclared = $bundles.Count; added = @(); note = $null }
    }

    if (-not $AddBundle) {
        throw "plugin '$Plugin' is not listed in profile '$ProfileName' dsh.profile.bundles; installing it would never activate it (re-run with -AddBundle to add it)"
    }

    if (-not ($manifest['dsh'] -is [System.Collections.IDictionary])) {
        throw "candidate manifest has no dsh section; cannot add '$Plugin' to dsh.profile.bundles"
    }
    $profileSection = $manifest['dsh']['profile']
    if (-not ($profileSection -is [System.Collections.IDictionary])) {
        throw "candidate manifest has no dsh.profile section; cannot add '$Plugin' to dsh.profile.bundles"
    }
    $profileSection['bundles'] = @($bundles + $Plugin)
    Write-TextAtomic -Path $manifestPath -Text ((ConvertTo-Json -InputObject $manifest -Depth 20) + "`n")
    return [ordered]@{
        targetPresent   = $false
        bundlesDeclared = $bundles.Count
        added           = @($Plugin)
        note            = 'added to dsh.profile.bundles by -AddBundle'
    }
}

function Assert-CandidateShape {
    param(
        [Parameter(Mandatory = $true)][string]$CandidateHome,
        [Parameter(Mandatory = $true)][string]$ProfileName,
        [Parameter(Mandatory = $true)][string]$ExpectedPlugin,
        [Parameter(Mandatory = $true)][string]$ExpectedSpec
    )

    $profileDir = Join-Path $CandidateHome (Join-Path 'profiles' $ProfileName)
    if (-not (Test-Path -LiteralPath $profileDir -PathType Container)) {
        throw 'candidate profile directory is missing'
    }
    $manifestPath = Join-Path $profileDir 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw 'candidate profile has no package.json'
    }
    $manifestObj = $null
    try { $manifestObj = Get-JsonFile -Path $manifestPath } catch { throw "candidate package.json is not parseable: $($_.Exception.Message)" }
    $deps = @(Get-ProfileDependencies -DshHome $CandidateHome -Profile $ProfileName)
    $missing = @($deps | Where-Object { -not $_.present })
    if ($missing.Count -gt 0) {
        $names = ($missing | ForEach-Object { $_.name }) -join ', '
        throw "candidate is missing declared dependencies: $names"
    }

    if (-not $manifestObj.Contains('dependencies') -or -not $manifestObj['dependencies'] -or
        -not $manifestObj['dependencies'].Contains($ExpectedPlugin)) {
        throw "candidate manifest does not declare $ExpectedPlugin"
    }
    $declaredSpec = [string]$manifestObj['dependencies'][$ExpectedPlugin]
    if ($declaredSpec -cne $ExpectedSpec) {
        throw "candidate manifest asks for '$declaredSpec', not the requested '$ExpectedSpec'"
    }

    $installedManifest = Join-Path (Join-Path (Join-Path $profileDir 'node_modules') $ExpectedPlugin) 'package.json'
    if (-not (Test-Path -LiteralPath $installedManifest -PathType Leaf)) {
        throw "candidate install finished but $ExpectedPlugin is missing from node_modules"
    }
    $installedPkg = Get-JsonFile -Path $installedManifest
    $installedName = if ($installedPkg -and $installedPkg.Contains('name')) { [string]$installedPkg['name'] } else { '' }
    if ($installedName -cne $ExpectedPlugin) {
        throw "candidate package name mismatch: expected '$ExpectedPlugin', found '$installedName'"
    }
    $installedVersion = if ($installedPkg.Contains('version')) { [string]$installedPkg['version'] } else { '' }
    if ($null -eq (ConvertTo-SemVer -Version $installedVersion)) {
        throw "candidate package has an invalid installed version: '$installedVersion'"
    }

    $kind = Get-PluginSpecKind -Spec $ExpectedSpec
    $resolution = if ($kind -eq 'npm') {
        if ($ExpectedSpec -in @('latest', 'next', 'beta', 'alpha', 'canary')) {
            throw "candidate spec '$ExpectedSpec' is a moving dist-tag; request an exact version or range"
        }
        if (-not (Test-SemVerRange -Version $installedVersion -Range $ExpectedSpec)) {
            throw "installed $ExpectedPlugin@$installedVersion does not satisfy requested '$ExpectedSpec'"
        }
        'semver-satisfied'
    } elseif ($kind -in @('file', 'link', 'git', 'workspace')) {
        'declared-source-spec'
    } else {
        throw "candidate spec '$ExpectedSpec' has unsupported source kind '$kind'"
    }

    return [pscustomobject]@{
        dependencies = $deps
        target       = [ordered]@{
            plugin           = $ExpectedPlugin
            requestedSpec    = $ExpectedSpec
            sourceKind       = $kind
            installedVersion = $installedVersion
            resolution       = $resolution
        }
    }
}

try { $null = Assert-AutoUpgradeProfileName -Profile $Profile } catch {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = $_.Exception.Message }) 1
}
if (-not (Test-Path -LiteralPath (Join-Path $liveProfile 'package.json') -PathType Leaf)) {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = "profile '$Profile' not found at live home" }) 1
}
if ([string]::IsNullOrWhiteSpace($Plugin) -or [string]::IsNullOrWhiteSpace($Spec)) {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = 'Plugin and Spec are required for every candidate verification' }) 1
}
try { $null = Assert-AutoUpgradePackageName -Package $Plugin } catch {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = $_.Exception.Message }) 1
}
if ($isCore) {
    if ($Plugin -cne '@deepseek-ai/dsh') {
        Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = 'core verification only accepts Plugin @deepseek-ai/dsh' }) 1
    }
    try { Assert-CoreSpec -CoreSpec $Spec } catch {
        Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = $_.Exception.Message }) 1
    }
}

# Resolve an explicit host before acquiring the lock or creating a transaction. A command
# without its own installation must fail closed, never borrow the ambient DSH identity.
$hostDescriptor = $null
try {
    $hostDescriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $resolvedHome -DshCommand $DshCommand
} catch {
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) {
        Write-Result ([ordered]@{
                ok = $false; phase = 'VERIFY'; status = 'host-descriptor-invalid'
                reasonCode = 'HOST_BINDING_INVALID'; error = $_.Exception.Message
            }) 2
    }
}
if ($isCore) {
    $coreNode = if ($null -ne $hostDescriptor) { [string]$hostDescriptor.node } else { $null }
    if ([string]::IsNullOrWhiteSpace($coreNode)) {
        $foundNode = Get-Command node -ErrorAction SilentlyContinue
        if ($foundNode -and $foundNode.Source) { $coreNode = $foundNode.Source }
    }
    if ([string]::IsNullOrWhiteSpace($coreNode)) {
        Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; status = 'core-prerequisite'; error = 'core verification needs a node executable' }) 2
    }
    $nodeVersion = (& $coreNode '--version' 2>&1 | Out-String).Trim()
    if ($nodeVersion -notmatch '^v(\d+)\.(\d+)\.(\d+)') {
        Write-Result ([ordered]@{
                ok = $false; phase = 'VERIFY'; status = 'core-prerequisite'
                error = "core verification cannot parse the resolved node version '$nodeVersion'"
            }) 2
    }
    # A staged candidate already declares its own engines.node. Fail on an incompatible
    # node before the tool-evidence precondition so the operator sees the real blocker.
    if (-not [string]::IsNullOrWhiteSpace($CandidatePath)) {
        $candidateManifestPath = Join-Path $CandidatePath 'package.json'
        if (Test-Path -LiteralPath $candidateManifestPath -PathType Leaf) {
            try {
                Assert-CoreNodeRequirement -Manifest (Get-JsonFile -Path $candidateManifestPath) -NodeVersion $nodeVersion
            } catch {
                Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; status = 'core-prerequisite'; error = $_.Exception.Message }) 2
            }
        }
    }
}

try {
    New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null
    $lock = Enter-AutoUpgradeLock -Path (Join-Path $dataDir 'locks\upgrade.lock')
    if ($null -eq $lock) {
        Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; status = 'locked'; hint = 'another transaction holds locks/upgrade.lock' }) 3
    }
    # A staged candidate is the only path that needs a pre-change matrix; define it before the
    # lifecycle guard so a matrix re-verify can supersede its own rehearsed predecessor.
    # CORE_EVIDENCE_IS_BOOT: a core candidate is judged by dump + boot (plus the isolation
    # overlay when a bundle refuses the new core). A host tool A/B matrix only exists for plugin
    # targets, so -SkipInstall must not demand one here: that dead-ended every core re-verify.
    $requiresToolProbe = $SkipInstall -and -not [string]::IsNullOrWhiteSpace($CandidatePath) -and -not $isCore
    $knownState = Get-AutoUpgradeState -DshHome $resolvedHome
    $knownOwner = if ($knownState.Contains('activeTransaction')) { [string]$knownState['activeTransaction'] } else { $null }
    $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $dataDir -StateOwner $knownOwner
    # Re-verifying the frozen candidate with the tool A/B matrix replaces the transaction that
    # rehearsed it. Abort that record first (it never touched live), otherwise the lifecycle
    # guard forces the operator to copy the candidate and run Restore by hand.
    $supersede = $null
    if ($isCore) {
        # A core rehearsal that never reached live must not block the next attempt: the version
        # is the candidate's identity, and the previous record only ever booted a shadow home.
        $supersede = Resolve-AutoUpgradeSupersededRehearsal -DataDir $dataDir -Profile $Profile -Plugin $Plugin -Spec $Spec `
            -CandidatePath $CandidatePath -StateOwner $knownOwner -TargetKind 'core'
        if ($supersede.superseded) {
            # The closed record is terminal but state.json may still name it as the owner; leaving
            # that pointer behind makes every later reader believe a dead transaction is active.
            $null = Clear-AutoUpgradeActiveTransaction -DshHome $resolvedHome -TxnId ([string]$supersede.txnId)
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target ([string]$supersede.txnId) -Op 'superseded' -Ok $true `
                -Detail @{ by = 'core-reverify' }
            $lifecycle = $supersede.lifecycle
        }
    } elseif ($requiresToolProbe -and [string]::IsNullOrWhiteSpace($CandidatePath) -eq $false) {
        $supersede = Resolve-AutoUpgradeSupersededRehearsal -DataDir $dataDir -Profile $Profile -Plugin $Plugin -Spec $Spec `
            -CandidatePath $CandidatePath -StateOwner $knownOwner
        if ($supersede.superseded) {
            $null = Clear-AutoUpgradeActiveTransaction -DshHome $resolvedHome -TxnId ([string]$supersede.txnId)
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target ([string]$supersede.txnId) -Op 'superseded' -Ok $true `
                -Detail @{ by = 'tool-ab-reverify' }
            $lifecycle = $supersede.lifecycle
        }
    }
    if (@($lifecycle.problems).Count -gt 0) {
        Write-Result ([ordered]@{
                ok = $false; phase = 'VERIFY'; status = 'transaction-active'
                activeTransaction = $lifecycle.activeOwner
                activeTransactions = @($lifecycle.activeTxnIds)
                error = ($lifecycle.problems -join '; ')
            }) 3
    }
    # Pre-change tool A/B evidence is a hard precondition for a *staged* candidate: the live
    # and candidate profile bytes are both known here, so the matrix must name them exactly.
    # A fresh install cannot know the candidate bytes before the install runs, so that path
    # accepts the matrix (when supplied) but defers content binding to Promote/Commit, where
    # the finished candidate fingerprint is recorded.
    # The staged candidate's own bytes are the pre-change artifact the A/B matrix names.
    # Capture them before any gate boots the candidate (boots may write runtime files such
    # as settings.yaml into the profile); the frozen record fingerprint is taken after the
    # gates, so the two identities are recorded separately and Commit binds the staged one.
    $stagedCandidateContentHash = $null
    if ($requiresToolProbe -and (Test-Path -LiteralPath $CandidatePath -PathType Container)) {
        $stagedCandidateContentHash = [string](Get-ProfileContentFingerprint -ProfilePath $CandidatePath).hash
    }
    if ($requiresToolProbe -and [string]::IsNullOrWhiteSpace($ToolProbePath)) {
        Write-Result ([ordered]@{
                ok = $false; phase = 'VERIFY'; status = 'tool-probe-required'
                reasonCode = 'TOOL_PROBE_REQUIRED'
                error = 'pre-change tool A/B evidence is required (Invoke-AutoUpgradeVerify.ps1 -ToolProbePath)'
            }) 2
    }
    if (-not [string]::IsNullOrWhiteSpace($ToolProbePath) -and -not (Test-Path -LiteralPath $ToolProbePath -PathType Leaf)) {
        Write-Result ([ordered]@{
                ok = $false; phase = 'VERIFY'; status = 'tool-probe-required'
                reasonCode = 'TOOL_PROBE_REQUIRED'
                error = "pre-change tool A/B evidence '$ToolProbePath' was not found"
            }) 2
    }
    Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $Profile -Op 'verify.start' -Ok $true

    $stamp = New-AutoUpgradeArtifactId -Now $now -PathTemplates @(
        (Join-Path $reportsDir '{id}-verify.json')
        (Join-Path $reportsDir '{id}-verify.md')
    )

    # Snapshot before anything else, so a bad candidate always has a rollback point.
    $hostVersion = if ($null -ne $hostDescriptor) { $hostDescriptor.version } else { (Get-DshVersion -DshHome $resolvedHome).version }
    $snapshot = New-ProfileSnapshot -DshHome $resolvedHome -Profile $Profile -SnapshotRoot (Join-Path $dataDir 'snapshots') -Now $now -DshVersion $hostVersion

    if ($isCore) {
        $txnId = 'core-' + $started.ToString('yyyyMMddHHmmss') + '-' + (Get-ShortHash -Text "core|$Plugin|$Spec|$now" -Length 6)
        $coreDir = Join-Path $dataDir "shadow\$txnId\core"
        $corePackageRoot = Join-Path $coreDir 'packageRoot'
        $candidateHome = Join-Path $coreDir 'home'
        $candidateProfile = Join-Path $candidateHome (Join-Path 'profiles' $Profile)
        $txn = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Profile -LivePath ([string]$hostDescriptor.packageRoot) `
            -CandidatePath $corePackageRoot -Now $now -TxnId $txnId -TargetKind 'core' -TargetPackageRoot ([string]$hostDescriptor.packageRoot)
    } else {
        $txnId = "$Profile-" + $started.ToString('yyyyMMddHHmmss') + '-' + (Get-ShortHash -Text "$Profile|$Plugin|$Spec|$now" -Length 6)
        $candidateHome = Join-Path $dataDir "shadow\$txnId\home"
        $candidateProfile = Join-Path $candidateHome (Join-Path 'profiles' $Profile)
        $txn = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Profile -LivePath $liveProfile -CandidatePath $candidateProfile -Now $now -TxnId $txnId
    }
    # Verification boots the candidate's own code. Disable externally visible
    # schedulers/notifiers through an ordered native overlay that lives beside the
    # candidate, never in the live profile, so promotion cannot carry it over.
    $silentOverlay = New-AutoUpgradeSilentOverlay `
        -Path (Join-Path $dataDir "shadow\$txnId\silent-overlay.yml") `
        -EntryIds @('schedule')

    $null = Set-AutoUpgradeActiveTransaction -DshHome $resolvedHome -TxnId $txnId

    # Every pre-commit host boots with private XDG/TEMP roots. A daemon plugin (billion-context)
    # otherwise attaches to the production instance and can rotate it, because DSH_HOME is the
    # only variable that was isolated before 0.1.5-rc.3.
    $sandboxRoot = Join-Path $dataDir (Join-Path 'sandbox' $txnId)

    $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "CANDIDATE（$txnId）" `
        -Summary '正在隔离区域中构建并验证候选；生产未改动。' `
        -ProductionState '未动。候选安装只发生在 shadow/ 下。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
        -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now $now

    $impactSelection = $null
    $impactGates = [System.Collections.Generic.List[object]]::new()
    if ($isCore) {
        if ($SkipInstall) {
            if ([string]::IsNullOrWhiteSpace($CandidatePath) -or -not (Test-Path -LiteralPath $CandidatePath -PathType Container)) {
                throw '-SkipInstall requires an existing core -CandidatePath directory'
            }
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $corePackageRoot) | Out-Null
            Copy-Item -LiteralPath $CandidatePath -Destination $corePackageRoot -Recurse -Force
        } else {
            $installRoot = Join-Path $coreDir 'install'
            New-Item -ItemType Directory -Force -Path $installRoot | Out-Null
            $installManifest = [ordered]@{
                private      = $true
                dependencies = [ordered]@{ '@deepseek-ai/dsh' = $Spec }
            }
            Write-TextAtomic -Path (Join-Path $installRoot 'package.json') -Text ((ConvertTo-Json -InputObject $installManifest -Depth 10) + "`n")
            $npm = Resolve-NpmInvocation -NodePath $coreNode
            # Install into an isolated global prefix so npm treats dsh as the
            # package root and hoists its whole runtime closure inside
            # node_modules\@deepseek-ai\dsh. Installing it as a project
            # dependency hoists deps beside the package instead, and a fully
            # nested install leaves undeclared-but-hoisted imports (dsh-web
            # imports zod) unresolvable.
            $installArgs = @('install', '--global', '--prefix', $installRoot, '--ignore-scripts', '--no-audit', '--no-fund', '--prefer-online', ('@deepseek-ai/dsh@' + $Spec))
            try {
                $installRun = Invoke-ProcessWithTimeout -FilePath $npm `
                    -Arguments $installArgs `
                    -TimeoutMs $InstallTimeoutMs -WorkingDirectory $installRoot
            } catch {
                Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.core-install-failed' -Ok $false -Detail @{ error = $_.Exception.Message }
                throw "core candidate install could not start: $($_.Exception.Message)"
            }
            $installOutput = ([string]$installRun.stdout + "`n" + [string]$installRun.stderr).Trim()
            if ($installRun.timedOut) { throw "core candidate install timed out after $InstallTimeoutMs ms" }
            if ($installRun.captureError) { throw "core candidate install capture failed: $($installRun.captureError)" }
            if ($installRun.cleanupTimedOut) { throw 'core candidate install output cleanup timed out' }
            if ($installRun.exitCode -ne 0) {
                $tail = ($installOutput -split "`n" | Select-Object -Last 5) -join ' '
                throw "core candidate install failed (exit $($installRun.exitCode)): $tail"
            }
            $installed = Join-Path $installRoot 'node_modules\@deepseek-ai\dsh'
            if (-not (Test-Path -LiteralPath $installed -PathType Container)) { throw 'core candidate install did not produce @deepseek-ai/dsh' }
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $corePackageRoot) | Out-Null
            Move-Item -LiteralPath $installed -Destination $corePackageRoot
            Remove-Item -LiteralPath $installRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        try {
            $coreManifest = Assert-CorePackageRoot -PackageRoot $corePackageRoot -ExpectedVersion $Spec
            Assert-CoreClosure -PackageRoot $corePackageRoot -Manifest $coreManifest
            Assert-CoreNodeRequirement -Manifest $coreManifest -NodeVersion $nodeVersion
            $expectedFailureCode = 2
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $candidateProfile) | Out-Null
            Copy-Item -LiteralPath $liveProfile -Destination $candidateProfile -Recurse -Force
            $gateCommand = New-CoreCandidateShim -CoreDir $coreDir -NodePath $coreNode -PackageRoot $corePackageRoot

            # A global npm core is shared by every CLI profile in this DSH_HOME. Prove each
            # affected profile boots the candidate, not just the one used for the switch.
            # Desktop has its own Electron runtime. The config skip list is the explicit,
            # user-owned escape hatch for rarely used profiles; it is evidence, not a
            # silent default.
            $config = Get-AutoUpgradeConfig -DshHome $resolvedHome
            $impactSelection = Get-AutoUpgradeCoreImpactProfiles -DshHome $resolvedHome -TargetProfile $Profile `
                -SkipProfiles @($config.coreImpact.skipProfiles)
            foreach ($impact in @($impactSelection.profiles)) {
                $impactProfile = Join-Path $candidateHome (Join-Path 'profiles' $impact.name)
                $null = Copy-AutoUpgradeProfileState -SourceProfile $impact.path -DestinationProfile $impactProfile -SkipAllNodeModules
                $mounted = Mount-AutoUpgradeProfileDependencies -SourceProfile $impact.path -DestinationProfile $impactProfile
                $impactDump = Invoke-DumpGate -DshCommand $gateCommand -Profile $impact.name -DshHome $candidateHome -RequireNoSkippedBundles

                # `--dump-default-config` does not parse the profile's own patch overlay.
                # A config-only profile (no dsh-web-app) still has to prove its merged
                # config loads: a comment-only cordis.patch.yml parses as null and fails
                # here even though the bundle-layer dump succeeds.
                $impactConfig = [ordered]@{ gate = 'dump-config'; ok = $false; status = 'failed'; durationMs = 0; error = $null }
                try {
                    $null = Get-AutoUpgradeConfigText -DshCommand $gateCommand -Profile $impact.name -DshHome $candidateHome -TimeoutMs 60000
                    $impactConfig.ok = $true
                    $impactConfig.status = 'passed'
                } catch {
                    $impactConfig.error = ConvertTo-AutoUpgradeSafeText -Text $_.Exception.Message
                }

                $impactRuntime = Get-AutoUpgradeCoreImpactRuntime -Bundles @($impact.bundles)
                $impactBoot = $null
                if (-not $NoBoot -and $impactDump.ok -and $impactConfig.ok) {
                    if ($impactRuntime -eq 'web-boot') {
                        # No silent overlay here: `schedule` is not present in every base
                        # profile, and a missing patch id would degrade a valid boot. These
                        # impact copies are short-lived and are not the user-facing profile.
                        $impactBoot = Invoke-BootGate -DshCommand $gateCommand -Profile $impact.name -DshHome $candidateHome `
                            -TimeoutMs $BootTimeoutMs -ProbeTimeoutSeconds $BootProbeTimeoutSeconds -SettleSeconds $BootSettleSeconds `
                        -SandboxRoot $sandboxRoot -RequireDaemonIsolation
                    } else {
                        # Headless profiles have no HTTP server. The merged config gate is
                        # the strongest evidence available without inventing a web URL.
                        # Headless profiles have no HTTP server. The merged config gate is
                        # the strongest evidence available without inventing a web URL.
                        $impactBoot = New-AutoUpgradeGateReport -Gate 'runtime' -Status 'config-only' -Ok $true `
                            -Reason 'profile has no @deepseek-ai/dsh-web-app; configuration-only evidence'
                    }
                }
                $impactGates.Add([ordered]@{
                        profile      = $impact.name
                        path         = $impact.path
                        bundles      = @($impact.bundles)
                        runtime      = $impactRuntime
                        nodeModules  = if ($mounted) { 'live-junction' } else { 'absent' }
                        dump         = ConvertTo-GateEvidence -Gate $impactDump
                        config       = $impactConfig
                        boot         = if ($impactBoot) { ConvertTo-GateEvidence -Gate $impactBoot } else {
                            $skipReason = if ($NoBoot) { 'NoBoot rehearsal' } elseif (-not $impactDump.ok) { 'dump gate failed' } else { 'config gate failed' }
                            ConvertTo-GateEvidence -Gate (New-AutoUpgradeGateReport -Gate 'start' -Status 'skipped' -Ok $false -Reason $skipReason)
                        }
                    })
            }
            $txn.target = [ordered]@{ kind = 'core'; name = '@deepseek-ai/dsh'; spec = $Spec; version = [string]$coreManifest['version'] }
            $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journalPath
            $expectedFailureCode = 1
            $dumpGate = Invoke-DumpGate -DshCommand $gateCommand -Profile $Profile -DshHome $candidateHome -RequireNoSkippedBundles
            # Isolation is a single capability with two triggers: an explicit `-IsolateBundles`
            # and the auto fallback that runs after an attributable boot failure. Keeping one
            # scriptblock means the fallback cannot drift from the flag it copies.
            $runCoreIsolation = {
                $dumpGateNow = $dumpGate
                $isolationResult = $null
                $inactiveBundles = @()
                $configText = Get-AutoUpgradeConfigText -DshCommand $gateCommand -Profile $Profile -DshHome $candidateHome
                $entries = @(ConvertFrom-AutoUpgradeConfigText -Text $configText)
                $candidateManifest = Get-Content -LiteralPath (Join-Path $candidateProfile 'package.json') -Raw | ConvertFrom-Json -AsHashtable
                $bundleNames = @($candidateManifest['dsh']['profile']['bundles'])
                $isolatable = Get-AutoUpgradeIsolatableBundles -Bundles $bundleNames
                $isolationBundles = @($isolatable.bundles)
                $groups = Get-AutoUpgradeBundleEntryGroups -Entries $entries -Bundles $isolationBundles
                $isolationSelection = Split-AutoUpgradeIsolationBundles -Bundles $isolationBundles -MissingBundles @($groups.missing)
                $isolationBundles = @($isolationSelection.active)
                $inactiveBundles = @($isolationSelection.inactive)
                $allBundleIds = @($groups.mapped | ForEach-Object { @($_.ids) })
                $hasSchedule = @($entries | Where-Object { $_.id -eq 'schedule' }).Count -gt 0
                $isolationOverlay = Join-Path (Split-Path -Parent $corePackageRoot) 'isolation-overlay.yml'
                $probe = {
                    param([string[]]$enabledBundles)
                    $enabledIds = Get-AutoUpgradeIsolationEntryIds -Groups $groups -EnabledBundles $enabledBundles
                    $disabledIds = Get-AutoUpgradeDisabledEntryIds -AllEntryIds $allBundleIds -EnabledEntryIds $enabledIds
                    $overlayIds = @($disabledIds)
                    if ($hasSchedule) { $overlayIds = @('schedule') + $overlayIds }
                    $probePatchArgs = @()
                    if ($overlayIds.Count -gt 0) {
                        $null = New-AutoUpgradeSilentOverlay -Path $isolationOverlay -EntryIds $overlayIds
                        $probePatchArgs = @($isolationOverlay)
                    }
                    $probeBoot = Invoke-BootGate -DshCommand $gateCommand -Profile $Profile -DshHome $candidateHome `
                        -PatchPaths $probePatchArgs `
                        -TimeoutMs $BootTimeoutMs -ProbeTimeoutSeconds $BootProbeTimeoutSeconds -SettleSeconds $BootSettleSeconds `
                        -SandboxRoot $sandboxRoot -RequireDaemonIsolation
                    return [bool]$probeBoot.ok
                }
                $isolationResult = Invoke-AutoUpgradeBundleIsolation -Bundles $isolationBundles -Groups $groups -BatchSize 5 -Probe $probe
                $isolationResult | Add-Member -NotePropertyName keptBundles -NotePropertyValue @($isolatable.kept)
                $isolationResult | Add-Member -NotePropertyName patchApplied -NotePropertyValue $false
                $isolationResult | Add-Member -NotePropertyName failedEntryIds -NotePropertyValue @()
                if (@($isolationResult.failed).Count -gt 0) {
                    $failedEntryIds = Get-AutoUpgradeIsolationEntryIds -Groups $groups -EnabledBundles @($isolationResult.failed)
                    $isolationResult.failedEntryIds = @($failedEntryIds)
                    $patchPath = Join-Path $candidateProfile 'cordis.patch.yml'
                    $patchText = if (Test-Path -LiteralPath $patchPath) { Get-Content -LiteralPath $patchPath -Raw } else { '' }
                    if ([string]::IsNullOrEmpty($patchText)) { $patchText = '' }
                    if ($patchText.Length -gt 0 -and -not $patchText.EndsWith("`n")) { $patchText += "`n" }
                    $patchText += "# auto-upgrade isolation: bundles that crash the candidate core`n"
                    foreach ($entryId in @($failedEntryIds)) {
                        $patchText += "- id: $entryId`n  disabled: true`n"
                    }
                    Write-TextAtomic -Path $patchPath -Text $patchText
                    $isolationResult.patchApplied = $true
                    $dumpGateNow = Invoke-DumpGate -DshCommand $gateCommand -Profile $Profile -DshHome $candidateHome -RequireNoSkippedBundles
                }
                return [ordered]@{
                    isolation       = $isolationResult
                    dumpGate        = $dumpGateNow
                    inactiveBundles = @($inactiveBundles)
                }
            }
            $isolation = $null
            $isolationMode = $null
            if ($IsolateBundles -and $dumpGate.ok) {
                $isolationRun = & $runCoreIsolation
                $isolation = $isolationRun['isolation']
                $dumpGate = $isolationRun['dumpGate']
                $inactiveBundles = @($isolationRun['inactiveBundles'])
                $isolationMode = 'explicit'
            }
            $bootGate = $null
            if (-not $NoBoot -and $dumpGate.ok) {
                $bootGate = Invoke-BootGate -DshCommand $gateCommand -Profile $Profile -DshHome $candidateHome `
                    -PatchPaths @($silentOverlay) `
                    -TimeoutMs $BootTimeoutMs -ProbeTimeoutSeconds $BootProbeTimeoutSeconds -SettleSeconds $BootSettleSeconds `
                        -SandboxRoot $sandboxRoot -RequireDaemonIsolation
            }
            # A refusal the host can name is a decision, not a dead end: isolate the refusing
            # bundles and finish the upgrade. Unattributed failures (timeout, missing marker)
            # are left alone — disabling plugins would hide a candidate defect.
            if ($null -eq $isolation -and -not $NoAutoIsolate -and $dumpGate.ok -and $null -ne $bootGate -and -not $bootGate.ok) {
                $bootDecision = Get-AutoUpgradeIsolationDecision -BootGate (ConvertTo-GateEvidence -Gate $bootGate)
                if ($bootDecision.warranted) {
                    $isolationRun = & $runCoreIsolation
                    $isolation = $isolationRun['isolation']
                    $dumpGate = $isolationRun['dumpGate']
                    $inactiveBundles = @($isolationRun['inactiveBundles'])
                    $isolationMode = 'auto'
                    if ($dumpGate.ok) {
                        $bootGate = Invoke-BootGate -DshCommand $gateCommand -Profile $Profile -DshHome $candidateHome `
                            -PatchPaths @($silentOverlay) `
                            -TimeoutMs $BootTimeoutMs -ProbeTimeoutSeconds $BootProbeTimeoutSeconds -SettleSeconds $BootSettleSeconds `
                            -SandboxRoot $sandboxRoot -RequireDaemonIsolation
                    }
                }
            }
        } catch {
            $expectedFailureCode = 2
            throw
        }
    } else {
        if ($SkipInstall) {
            if ([string]::IsNullOrWhiteSpace($CandidatePath) -or -not (Test-Path -LiteralPath $CandidatePath -PathType Container)) {
                throw '-SkipInstall requires an existing -CandidatePath directory'
            }
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $candidateProfile) | Out-Null
            Copy-Item -LiteralPath $CandidatePath -Destination $candidateProfile -Recurse -Force
        } else {
            # Candidate starts from the complete live profile state, minus the
            # dependency tree that pnpm is about to rebuild. Hidden state, ledgers
            # and nested dependency trees must survive; reparse points are refused.
            $null = Copy-AutoUpgradeProfileState -SourceProfile $liveProfile -DestinationProfile $candidateProfile

            # Install with pnpm directly instead of `dsh plugin add`: the plugin command
            # enforces the host compatibility gate and refuses the whole install when an
            # unrelated dependency is incompatible. The candidate is judged by gates afterwards.
            $manifest = Join-Path $candidateProfile 'package.json'
            $manifestObj = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json -AsHashtable
            if (-not $manifestObj.Contains('dependencies') -or $null -eq $manifestObj['dependencies']) {
                $manifestObj['dependencies'] = @{}
            }
            $manifestObj['dependencies'][$Plugin] = $Spec
            Write-TextAtomic -Path $manifest -Text ((ConvertTo-Json -InputObject $manifestObj -Depth 20) + "`n")

            $expectedFailureCode = 2
            $pnpm = Resolve-PnpmInvocation -Override $PnpmCommand
            try {
                $installRun = Invoke-ProcessWithTimeout -FilePath $pnpm.FilePath -Arguments $pnpm.Arguments `
                    -TimeoutMs $InstallTimeoutMs -WorkingDirectory $candidateProfile
            } catch {
                Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-failed' -Ok $false -Detail @{ error = $_.Exception.Message }
                throw "candidate install could not start: $($_.Exception.Message)"
            }
            $installOutput = ([string]$installRun.stdout + "`n" + [string]$installRun.stderr).Trim()
            if ($installRun.timedOut) {
                Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-timeout' -Ok $false -Detail @{ timeoutMs = $InstallTimeoutMs }
                throw "candidate install timed out after $InstallTimeoutMs ms"
            }
            if ($installRun.captureError) {
                Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-capture-failed' -Ok $false -Detail @{ error = [string]$installRun.captureError }
                throw "candidate install capture failed: $($installRun.captureError)"
            }
            if ($installRun.cleanupTimedOut) {
                Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-cleanup-failed' -Ok $false
                throw 'candidate install output cleanup timed out'
            }
            if ($installRun.exitCode -ne 0) {
                Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-failed' -Ok $false -Detail @{ code = $installRun.exitCode }
                $tail = ($installOutput -split "`n" | Select-Object -Last 3) -join ' '
                throw "candidate install failed (exit $($installRun.exitCode)): $tail"
            }
        }
        # pnpm writes an absolute virtualStoreDir into node_modules/.modules.yaml.
        # Retarget it to the live profile before promotion; otherwise the next plugin add
        # fails with ERR_PNPM_UNEXPECTED_VIRTUAL_STORE. No metadata is a no-op.
        $null = Set-AutoUpgradePnpmVirtualStore -ProfilePath $candidateProfile `
            -VirtualStoreDir (Join-Path $liveProfile 'node_modules\.pnpm')

        # A plugin that is not in dsh.profile.bundles boots nothing: the install is real but the
        # candidate never runs it. Fail closed unless the caller explicitly asks for activation.
        $bundleActivation = $null
        $dependencyDrift = $null
        if (-not $isCore) {
            $bundleActivation = Set-AutoUpgradeCandidateBundleActivation -CandidateProfile $candidateProfile -Plugin $Plugin `
                -ProfileName $Profile -AddBundle:([bool]$AddBundle)
            $baseVersions = Get-AutoUpgradeRootPackageVersions -ProfilePath $liveProfile
            $candidateVersions = Get-AutoUpgradeRootPackageVersions -ProfilePath $candidateProfile
            $dependencyDrift = Compare-AutoUpgradeRootDependencies -Base $baseVersions -Candidate $candidateVersions
        }

        $expectedFailureCode = 2
        $shape = Assert-CandidateShape -CandidateHome $candidateHome -ProfileName $Profile `
            -ExpectedPlugin $Plugin -ExpectedSpec $Spec
        $txn.target = $shape.target
        $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journalPath
        $expectedFailureCode = 1

        $dumpGate = Invoke-DumpGate -DshCommand $DshCommand -Profile $Profile -DshHome $candidateHome -TargetBundle $Plugin
        $bootGate = $null
        if (-not $NoBoot -and $dumpGate.ok) {
            $bootGate = Invoke-BootGate -DshCommand $DshCommand -Profile $Profile -DshHome $candidateHome `
                -PatchPaths @($silentOverlay) `
                -TimeoutMs $BootTimeoutMs -ProbeTimeoutSeconds $BootProbeTimeoutSeconds -SettleSeconds $BootSettleSeconds `
                        -SandboxRoot $sandboxRoot -RequireDaemonIsolation
        }
    }

    $impactPassed = $true
    $impactDegraded = $false
    foreach ($impactGate in @($impactGates)) {
        $impactDump = $impactGate['dump']
        $impactConfig = $impactGate['config']
        $impactBoot = $impactGate['boot']
        if (-not [bool]$impactDump['ok']) { $impactPassed = $false }
        if (-not [bool]$impactConfig['ok']) { $impactPassed = $false }
        if (-not $NoBoot -and -not [bool]$impactBoot['ok']) { $impactPassed = $false }
        if ([bool]$impactDump['degraded'] -or [bool]$impactConfig['degraded'] -or [bool]$impactBoot['degraded']) { $impactDegraded = $true }
    }
    $gatePassed = $dumpGate.ok -and ($NoBoot -or ($null -ne $bootGate -and $bootGate.ok)) -and $impactPassed
    $gateDegraded = [bool]$dumpGate.degraded -or ($null -ne $bootGate -and [bool]$bootGate.degraded) -or $impactDegraded

    # pnpm hoisting can silently move a profile root dependency to an older major while every
    # other plugin keeps a nested copy. Boot still succeeds, so this must block before promote.
    $driftBlocked = $false
    $driftError = $null
    if ($null -ne $dependencyDrift -and [bool]$dependencyDrift.blocking -and -not $AllowDependencyDrift) {
        $driftBlocked = $true
        $gatePassed = $false
        $driftNames = @($dependencyDrift.blockingChanges | Select-Object -First 5 | ForEach-Object { "$($_.name) $($_.from) -> $($_.to)" })
        $driftError = 'root dependency drift: ' + ($driftNames -join '; ')
        $txn.error = $driftError
    }

    $achievedLevel = if (-not $gatePassed) { 'failed' } elseif ($NoBoot) { 'rehearsed' } elseif ($gateDegraded) { 'degraded' } else { 'verified' }
    $readyToPromote = $achievedLevel -eq 'verified'

    # Gates execute the candidate's own plugin code. Validate the target *after* those
    # processes have stopped and drained: a manifest rewritten during boot must not inherit
    # the pre-gate target metadata and be frozen as a valid candidate.
    if ($gatePassed) {
        $expectedFailureCode = 2
        if ($isCore) {
            $postCore = Assert-CorePackageRoot -PackageRoot $corePackageRoot -ExpectedVersion $Spec
            Assert-CoreClosure -PackageRoot $corePackageRoot -Manifest $postCore
            $txn.target = [ordered]@{ kind = 'core'; name = '@deepseek-ai/dsh'; spec = $Spec; version = [string]$postCore['version'] }
        } else {
            $postGateShape = Assert-CandidateShape -CandidateHome $candidateHome -ProfileName $Profile `
                -ExpectedPlugin $Plugin -ExpectedSpec $Spec
            $txn.target = $postGateShape.target
        }
        $expectedFailureCode = 1
    }

    # Gates may let the candidate host write settings/lock manifests during boot.
    # Freeze identity only after every gate has settled, then finalize against this value.
    $txn = Set-AutoUpgradeCandidateFingerprint -Record $txn

    # Bind the pre-change tool A/B matrix to this transaction before the report is frozen:
    # scene A must describe the live profile as it is now. scene B can only be compared when
    # the caller staged the candidate bytes (-SkipInstall); a fresh install's bytes did not
    # exist when the matrix was produced, and Promote/Commit compare scene B against the
    # candidateContentFingerprint recorded below.
    $toolProbeEvidence = $null
    $toolProbeHash = $null
    if ($gatePassed -and -not [string]::IsNullOrWhiteSpace($ToolProbePath)) {
        $expectedFailureCode = 2
        $toolProbeHash = Get-FileHashHex -Path $ToolProbePath
        $toolProbeReport = Get-JsonFile -Path $ToolProbePath
        if ($null -eq $toolProbeReport) { throw "pre-change tool A/B evidence '$ToolProbePath' is empty" }
        $toolProbeEvidence = ConvertTo-ToolProbeEvidence -Report $toolProbeReport
        $liveContent = Get-ProfileInstallGraphFingerprint -ProfilePath $liveProfile
        if ([string]$toolProbeEvidence.sceneA.candidateHash -cne [string]$liveContent.hash) {
            throw "pre-change tool A/B scene A candidateHash does not match the live install graph (sceneA=$($toolProbeEvidence.sceneA.candidateHash) live=$($liveContent.hash)); the live profile changed since the plan was built"
        }
        if ($requiresToolProbe) {
            if ([string]::IsNullOrWhiteSpace($stagedCandidateContentHash) -or
                [string]$toolProbeEvidence.sceneB.candidateHash -cne $stagedCandidateContentHash) {
                throw "pre-change tool A/B scene B candidateHash does not match the staged candidate (sceneB=$($toolProbeEvidence.sceneB.candidateHash) staged=$stagedCandidateContentHash)"
            }
        } elseif ([string]$toolProbeEvidence.sceneB.candidateHash -cne [string]$txn.candidateContentFingerprint) {
            throw 'pre-change tool A/B scene B candidateHash does not match the staged candidate'
        }
        $expectedFailureCode = 1
    }

    if (-not $gatePassed) {
        $txn.phase = 'failed'
        $failedImpact = @($impactGates | Where-Object {
                -not [bool]$_['dump']['ok'] -or -not [bool]$_['config']['ok'] -or (-not $NoBoot -and -not [bool]$_['boot']['ok'])
            }) | Select-Object -First 1
        $txn.error = if ($driftBlocked) {
            $driftError
        } elseif ($failedImpact) {
            if (-not [bool]$failedImpact['dump']['ok']) {
                "impact profile '$($failedImpact['profile'])' dump gate: $($failedImpact['dump']['error'])"
            } elseif (-not [bool]$failedImpact['config']['ok']) {
                "impact profile '$($failedImpact['profile'])' config gate: $($failedImpact['config']['error'])"
            } else {
                "impact profile '$($failedImpact['profile'])' boot gate: $($failedImpact['boot']['error'])"
            }
        } elseif (-not $dumpGate.ok) {
            "dump gate: $($dumpGate.error)"
        } else {
            "boot gate: $($bootGate.error)"
        }
        $txn.evidenceComplete = $false
        $txn.readyToPromote = $false
        $txn.verificationLevel = 'failed'
        Save-RecordObject -Record $txn
        Add-JournalEntry -Path $journalPath -Phase 'failed' -Target $txnId -Op 'verify.failed' -Ok $false -Detail @{ error = $txn.error }
    } elseif ($null -eq $toolProbeEvidence -and -not $isCore) {
        # Fresh-install path without a frozen pre-change matrix: gates passed, but a candidate
        # whose host tool surface was never compared must not claim promoted readiness. A core
        # candidate has no such surface: its evidence is the boot gate above (see
        # CORE_EVIDENCE_IS_BOOT).
        $achievedLevel = 'rehearsed'
        $readyToPromote = $false
    }

    if ($isCore) {
        $liveRoot = [string]$hostDescriptor.packageRoot
        $promotionHostDescriptor = [ordered]@{
            executable      = [string]$hostDescriptor.executable
            version         = $Spec
            source          = [string]$hostDescriptor.source
            packageJson     = Join-Path $liveRoot 'package.json'
            packageRoot     = $liveRoot
            # The promoted packageRoot stays in the same prefix, so the resolved
            # node/pnpm/nodeModulesRoot must be inherited from the base host,
            # not copied from the candidate build directory.
            nodeModulesRoot = [string]$hostDescriptor.nodeModulesRoot
            node            = [string]$hostDescriptor.node
            pnpm            = [string]$hostDescriptor.pnpm
        }
    }
    $nextActions = @(if (-not $gatePassed) {
            Get-AutoUpgradeVerifyNextActions -BootGate $(if ($null -ne $bootGate) { ConvertTo-GateEvidence -Gate $bootGate } else { $null }) `
                -IsCore:$isCore -Profile $Profile -Spec $Spec `
                -Isolated:([bool]($isCore -and $null -ne $isolation)) `
                -DisabledEntryIds @(if ($null -ne $isolation) { @($isolation.failedEntryIds) } else { @() })
        } elseif (-not $isCore -and [string]::IsNullOrWhiteSpace($ToolProbePath)) {
            # Gate passed, but a plugin transaction cannot reach `verified` without the tool
            # A/B matrix. Name the whole chain here: an option the operator has to
            # reconstruct from a report is an option that does not exist.
            $profileInUse = @(Get-AutoUpgradeProfileTargetProcessProblems -Record $txn).Count -gt 0
            Get-AutoUpgradeToolProbeNextActions -TxnId $txnId -Profile $Profile -Plugin $Plugin -Spec $Spec `
                -CandidatePath $candidateProfile -ProfileInUse $profileInUse
        })
    if ([string]$txn.phase -eq 'verified') {
        # A verified transaction is one command away from live. Naming it here keeps an agent
        # from writing its own promote helper that kills whatever owns the port.
        $nextActions = @($nextActions) + @(Get-AutoUpgradePromoteNextActions -TxnId $txnId -Profile $Profile -Port 3080)
    }
    $safeHostIdentity = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $hostDescriptor) -DshHome $resolvedHome
    $report = [ordered]@{
        schemaVersion     = 3
        generatedAt       = $now
        mode              = 'verify'
        txnId             = $txnId
        profile           = $Profile
        targetKind        = if ($isCore) { 'core' } else { 'profile' }
        targetPackageRoot = if ($isCore) { [string]$hostDescriptor.packageRoot } else { $null }
        plugin            = $Plugin
        spec              = $Spec
        target            = $txn.target
        hostIdentity      = $safeHostIdentity
        hostIdentityDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeHostIdentity
        ok                = $gatePassed
        gatePassed        = $gatePassed
        finalized         = $false
        verificationLevel = if ($gatePassed) { 'pending' } else { 'failed' }
        readyToPromote    = $false
        evidenceComplete  = $false
        snapshot          = [ordered]@{ id = $snapshot.id; path = $snapshot.path }
        candidate         = [ordered]@{
            path              = if ($isCore) { $corePackageRoot } else { $candidateProfile }
            contentFingerprint = [string]$txn.candidateContentFingerprint
            fileCount         = [int]$txn.candidateContentFileCount
            totalBytes        = [long]$txn.candidateContentBytes
        }
        gates             = [ordered]@{
            dump = ConvertTo-GateEvidence -Gate $dumpGate
            boot = if ($bootGate) { ConvertTo-GateEvidence -Gate $bootGate } else {
                $reportSkipReason = if ($NoBoot) { 'NoBoot rehearsal' } else { 'dump gate failed' }
                ConvertTo-GateEvidence -Gate (New-AutoUpgradeGateReport -Gate 'start' -Status 'skipped' -Ok $false -Reason $reportSkipReason)
            }
        }
        coreIsolation     = if ($isCore -and $null -ne $isolation) {
            [ordered]@{
                mode         = $isolationMode
                resolved     = (@($isolation.failed).Count -gt 0)
                enabled      = @($isolation.enabled)
                failed       = @($isolation.failed)
                inactiveBundles = @($inactiveBundles)
                keptBundles  = @($isolation.keptBundles)
                failedEntryIds = @($isolation.failedEntryIds)
                patchApplied = [bool]$isolation.patchApplied
                probes       = @($isolation.probes)
            }
        }
        coreImpact        = if ($isCore) {
            [ordered]@{
                selection = [ordered]@{
                    profiles = @($impactSelection.profiles | ForEach-Object { $_.name })
                    excluded = @($impactSelection.excluded)
                }
                gates     = @($impactGates)
            }
        } else { $null }
        toolProbe         = $toolProbeEvidence
        toolProbeHash     = $toolProbeHash
        candidateSourceContentHash = $stagedCandidateContentHash
        sandboxRoot       = $sandboxRoot
        bundleActivation  = $bundleActivation
        dependencyDrift   = $dependencyDrift
        nextActions       = @($nextActions)
        evidence          = '$DSH_HOME/auto-upgrade'
    }
    if (-not $gatePassed) { $report['error'] = $txn.error }
    $jsonPath = Join-Path $reportsDir "$stamp-verify.json"
    $mdPath = Join-Path $reportsDir "$stamp-verify.md"
    $safeReport = ConvertTo-AutoUpgradeSafeValue -Value $report -DshHome $resolvedHome
    Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $safeReport) + "`n")

    $bootLine = if ($NoBoot) { '- boot：skipped（rehearsal，不产生可提升候选）' } elseif ($bootGate) { "- boot：$(if ($bootGate.ok) { 'ok' } else { 'failed' })，HTTP $($bootGate.status)，marker=$($bootGate.marker)，$($bootGate.durationMs) ms" } else { '- boot：not run（dump gate failed）' }
    $topAction = @($nextActions) | Select-Object -First 1
    $topActionHint = if ($null -ne $topAction -and -not [string]::IsNullOrWhiteSpace([string]$topAction.command)) {
        ' 命令：' + [string]$topAction.command
    } else { '' }
    $nextLine = if ($gatePassed) {
        '- 证据最终化中；完成后本文件会被更新。'
    } elseif ($driftBlocked) {
        "根依赖出现主版本回退，阻止提升；确认后再用 -AllowDependencyDrift 放行：$driftError"
    } elseif ($null -ne $topAction) {
        [string]$topAction.consequence + $topActionHint
    } else {
        '修复后重跑 verify；生产面未改动。'
    }
    $conclusion = if ($gatePassed) { '闸门已通过，等待证据最终化' } else { '未通过，生产未动' }
    Write-VerifyMarkdown -Path $mdPath -Snapshot $snapshot -DumpGate $dumpGate -BootLine $bootLine `
        -Conclusion $conclusion -NextLine $nextLine

    $pendingPhase = if ($gatePassed) { 'FINALIZING' } else { 'FAILED' }
    $entryResult = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "$pendingPhase（$txnId）" `
        -Summary $(if ($gatePassed) { '候选已通过 dump+boot 闸门，正在最终化证据；生产 profile 未改动。' } else { "候选未通过闸门，生产 profile 未改动：$($txn.error)" }) `
        -ProductionState '未动。候选文件位于 shadow/ 下，可安全重试或回滚。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
        -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-verify.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json") `
        -Now $now
    if (-not $entryResult.written) { throw "verify entry ownership moved to '$($entryResult.skippedFor)'" }

    if ($gatePassed) {
        $pendingHash = Get-FileHashHex -Path $jsonPath
        $txn = Complete-AutoUpgradeVerification -Record $txn -JournalPath $journalPath -ReadyToPromote $readyToPromote `
            -ReportPath $jsonPath -ReportHash $pendingHash -VerificationLevel $achievedLevel -HostDescriptor $hostDescriptor `
            -PromotionHostDescriptor $promotionHostDescriptor

        $report['finalized'] = $true
        $report['verificationLevel'] = $achievedLevel
        $report['readyToPromote'] = [bool]$readyToPromote
        $report['evidenceComplete'] = $true
        $safeFinalReport = ConvertTo-AutoUpgradeSafeValue -Value $report -DshHome $resolvedHome
        Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $safeFinalReport) + "`n")
        $finalHash = Get-FileHashHex -Path $jsonPath
        $txn = Update-AutoUpgradeVerificationEvidence -Record $txn -JournalPath $journalPath `
            -ReportPath $jsonPath -ReportHash $finalHash -DeferToolMatrix:$isCore
        $verificationFinalized = $true

        $nextLine = if ($readyToPromote) {
            Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $txnId, '-DryRun')
        } elseif ($NoBoot) {
            '本次是 rehearsal（-NoBoot），候选只完成了依赖安装，没有启动宿主；去掉 -NoBoot 重新 verify。随后运行 scripts/Invoke-AutoUpgradeHostToolProbe.ps1 -PlanPath <plan> -OutPath <report> -TimeoutSeconds 240，再用 -ToolProbePath <report> 重新 verify。'
        } elseif ($null -eq $toolProbeEvidence) {
            '缺少变更前工具 A/B 证据，无法进入可提升状态；先运行 scripts/Invoke-AutoUpgradeHostToolProbe.ps1 -PlanPath <plan> -OutPath <report> -TimeoutSeconds 240，再用 -ToolProbePath <report> 重新 verify。'
        } elseif ($achievedLevel -eq 'degraded') {
            '闸门以 degraded 通过；检查报告里的 skippedBundles / startupLogs 后重新 verify。'
        } else {
            '检查报告里的闸门错误后重新 verify；生产面未改动。'
        }
        $conclusion = if ($readyToPromote) { '通过，可预演切换' } else { '仅排练，不可提升' }
        Write-VerifyMarkdown -Path $mdPath -Snapshot $snapshot -DumpGate $dumpGate -BootLine $bootLine `
            -Conclusion $conclusion -NextLine $nextLine

        $phaseLabel = if ($readyToPromote) { 'VERIFIED' } else { 'REHEARSED' }
        # Say what actually happened: -NoBoot never started a host, a plugin candidate without a
        # pre-change matrix did boot but cannot be promoted, and a core candidate is judged by the
        # boot gate alone (CORE_EVIDENCE_IS_BOOT) so it never lands here for lack of a matrix.
        $rehearsalSummary = if ($readyToPromote) {
            '候选已通过 dump+boot 闸门，等待人工预演/切换；生产 profile 仍未改动。'
        } elseif ($NoBoot) {
            '候选只完成 rehearsal（-NoBoot，未启动宿主），不可提升；生产未改动。'
        } elseif (-not $isCore -and $null -eq $toolProbeEvidence) {
            '候选已通过 dump+boot 闸门，但缺少变更前工具 A/B 证据，暂不可提升；生产未改动。'
        } else {
            '候选停在 rehearsal，未达到可提升状态；生产未改动，按 nextActions 重试。'
        }
        $finalEntry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "$phaseLabel（$txnId）" `
            -Summary $rehearsalSummary `
            -ProductionState '未动。候选文件位于 shadow/ 下，可安全重试或回滚。' `
            -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
            -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-verify.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json") `
            -Now (Get-Date).ToString('o')
        if (-not $finalEntry.written) { throw "final verify entry ownership moved to '$($finalEntry.skippedFor)'" }
    }

    $summaryHash = if (-not [string]::IsNullOrWhiteSpace([string]$txn.reportHash)) {
        [string]$txn.reportHash
    } else {
        Get-FileHashHex -Path $jsonPath
    }
    $summary = [ordered]@{
        ok                = $gatePassed
        phase             = $txn.phase
        txnId             = $txnId
        profile           = $Profile
        report            = $mdPath
        reportJson        = $jsonPath
        reportHash        = $summaryHash
        snapshot          = $snapshot.id
        verificationLevel = $txn.verificationLevel
        evidenceComplete  = [bool]$txn.evidenceComplete
        readyToPromote    = [bool]$txn.readyToPromote
        gate              = [ordered]@{ dump = $dumpGate.ok; boot = if ($bootGate) { $bootGate.ok } else { $null } }
    }
    if (-not $gatePassed) { $summary['error'] = [string]$txn.error }
    Write-Result $summary $(if ($gatePassed) { 0 } else { 2 })
} catch {
    $message = $_.Exception.Message
    if ($_.ScriptStackTrace) {
        $frame = ($_.ScriptStackTrace -split "`n" | Where-Object { $_ -match 'line \d+' } | Select-Object -First 1)
        if ($frame) { $message = "$message | $($frame.Trim())" }
    }
    $actualPhase = 'VERIFY'
    $entryError = $null
    if ($txnId) {
        try {
            $persisted = Get-JsonFile -Path (Join-Path $dataDir "tx\$txnId.json")
            if ($persisted) {
                $txn = $persisted
                if (-not $verificationFinalized) {
                    $verificationFinalized = Test-AutoUpgradeDurableFinalization -Record $txn
                }
                if (-not $verificationFinalized -and $txn.phase -notin @('committed', 'rolled-back', 'aborted', 'promoted')) {
                    $txn.phase = 'failed'
                    $txn.error = $message
                    $txn.evidenceComplete = $false
                    $txn.readyToPromote = $false
                    $txn.verificationLevel = 'failed'
                    Save-RecordObject -Record $txn
                }
                $actualPhase = [string]$txn.phase
            }
        } catch { }
        if (-not $verificationFinalized -and $null -ne $report -and -not [string]::IsNullOrWhiteSpace($jsonPath) -and
            (Test-Path -LiteralPath $jsonPath -PathType Leaf)) {
            try {
                $report['ok'] = $false
                $report['finalized'] = $false
                $report['evidenceComplete'] = $false
                $report['readyToPromote'] = $false
                $report['verificationLevel'] = 'failed'
                $report['error'] = (ConvertTo-AutoUpgradeSafeText -Text $message -DshHome $resolvedHome)
                $safeFailureReport = ConvertTo-AutoUpgradeSafeValue -Value $report -DshHome $resolvedHome
                Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $safeFailureReport) + "`n")
            } catch { }
        }
        if (-not $verificationFinalized) {
            try {
                $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "FAILED（$txnId · $actualPhase）" `
                    -Summary "候选验证异常终止：$message" `
                    -ProductionState '未动或候选已隔离；先运行恢复命令清理/保留候选，再重试。' `
                    -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
                    -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                    -Now (Get-Date).ToString('o')
            } catch { $entryError = $_.Exception.Message }
        } else {
            $durableLevel = if ($actualPhase -eq 'rehearsed') { 'rehearsed' } else { 'verified' }
            $durableNext = if ($durableLevel -eq 'verified') {
                Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $txnId, '-DryRun')
            } else {
                Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)
            }
            if ($null -ne $snapshot -and $null -ne $dumpGate -and -not [string]::IsNullOrWhiteSpace($mdPath)) {
                try {
                    $repairBoot = if ($NoBoot) { '- boot：skipped（rehearsal，不产生可提升候选）' } elseif ($bootGate) { "- boot：$(if ($bootGate.ok) { 'ok' } else { 'failed' })，HTTP $($bootGate.status)，marker=$($bootGate.marker)，$($bootGate.durationMs) ms" } else { '- boot：not run（dump gate failed）' }
                    Write-VerifyMarkdown -Path $mdPath -Snapshot $snapshot -DumpGate $dumpGate -BootLine $repairBoot `
                        -Conclusion "证据已最终化（$durableLevel），但收尾操作失败" -NextLine $durableNext
                } catch { $entryError = "evidence was finalized and entry repair is pending: $($_.Exception.Message)" }
            }
            try {
                $phaseLabel = if ($durableLevel -eq 'verified') { 'VERIFIED' } else { 'REHEARSED' }
                $repairEntry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "$phaseLabel（$txnId · 收尾失败）" `
                    -Summary "证据已最终化，但收尾操作失败：$message" `
                    -ProductionState '未动。候选位于 shadow/ 下；事务证据已最终化，可先 DryRun 复核再决定后续。' `
                    -RecoveryCommand $durableNext `
                    -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-verify.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json") `
                    -Now (Get-Date).ToString('o')
                if (-not $repairEntry.written) { $entryError = "evidence was finalized, but entry ownership moved to '$($repairEntry.skippedFor)'" }
            } catch { $entryError = "evidence was finalized, but entry repair failed: $($_.Exception.Message)" }
        }
    }
    try {
        Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $Profile -Op 'verify.error' -Ok $false -Detail @{ error = $message; txnId = $txnId }
    } catch { }
    $failure = [ordered]@{
        ok    = $false
        phase = $actualPhase
        txnId = $txnId
        error = ConvertTo-AutoUpgradeSafeText -Text $message -DshHome $resolvedHome
    }
    if ($actualPhase -eq 'verified') {
        $failure.next = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $txnId, '-DryRun')
    } elseif ($actualPhase -eq 'rehearsed') {
        $failure.next = Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)
    }
    if ($entryError) { $failure.entryError = $entryError }
    Write-Result $failure $(if ($txnId) { $expectedFailureCode } else { 1 })
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}

