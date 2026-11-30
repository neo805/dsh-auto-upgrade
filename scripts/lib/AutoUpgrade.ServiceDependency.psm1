# AutoUpgrade.ServiceDependency - static platform-service dependencies between presets and bundles.
#
# Desktop prepare's disable list is derived from AC-6 ("the first boot of a new core runs no
# third-party bundle"), which treats every bundle as independent. They are not: a preset row can
# `inject` a service that only a third-party bundle provides. Disabling that provider leaves every
# preset pending ("waiting for service: ..."), so the post-upgrade session -- the session the
# resume protocol itself needs -- cannot be created.
#
# The demand side is declarative (a patch row's `inject:` list). The provider side is runtime
# (`ctx.reflect.provide(name, ...)`), so it can only be read from the bundle's own sources. This
# module keeps both sides honest:
#   * a demand is only counted for rows a platform component owns (`-RowPattern`, default preset-*),
#   * a provider is only counted when the service name appears next to a `provide` call,
#   * a provider the rehearsal proved unable to run is a hard conflict, never a silent exemption.

Set-StrictMode -Version Latest

$script:PatchFileNames = @('dsh.bundle.patch.yml', 'dsh.bundle.patch.yaml', 'cordis.patch.yml', 'cordis.patch.yaml')

function Get-ServiceDependencyText {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    try { return (Get-Content -LiteralPath $Path -Raw) } catch { return '' }
}

function Get-PatchInjectRows {
    <#
    .SYNOPSIS  Read `- id: <row>` / `inject: [...]` pairs out of a cordis patch document.
    .DESCRIPTION  Both the flow form (`inject: [a, b]`) and the block form are accepted. Only the
                  root plugin list carries rows, so a nested `inject:` inside a config body would
                  otherwise be mis-read; the row tracker requires an `- id:` line to appear first.
    #>
    param([string]$Text)

    $rows = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $currentId = $null
    $blockServices = $null
    foreach ($rawLine in ($Text -split "`r?`n")) {
        $line = $rawLine.TrimEnd()
        if ($line -match '^\s{0,2}-\s+id:\s*(.+?)\s*$') {
            $currentId = $Matches[1].Trim().Trim("'", '"')
            $blockServices = $null
            continue
        }
        if ($null -eq $currentId) { continue }
        if ($line -match '^\s{0,4}inject:\s*\[(.*)\]\s*$') {
            $items = @($Matches[1] -split ',' | ForEach-Object { $_.Trim().Trim("'", '"') } | Where-Object { $_ })
            $rows.Add([pscustomobject]@{ rowId = $currentId; services = @($items) })
            continue
        }
        if ($line -match '^\s{0,4}inject:\s*$') { $blockServices = [System.Collections.Generic.List[string]]::new(); continue }
        if ($null -ne $blockServices) {
            if ($line -match '^\s{2,}-\s+(.+?)\s*$') {
                $blockServices.Add($Matches[1].Trim().Trim("'", '"'))
                continue
            }
            if ($line.Trim().Length -gt 0) {
                if ($blockServices.Count -gt 0) { $rows.Add([pscustomobject]@{ rowId = $currentId; services = @($blockServices.ToArray()) }) }
                $blockServices = $null
            }
        }
    }
    if ($null -ne $blockServices -and $blockServices.Count -gt 0) {
        $rows.Add([pscustomobject]@{ rowId = $currentId; services = @($blockServices.ToArray()) })
    }
    return @($rows.ToArray())
}

function Get-AutoUpgradeServiceDemands {
    <#
    .SYNOPSIS  List the services a platform-owned patch row demands, attributed to the patch owner.
    .DESCRIPTION  Reads the profile patch and each requested bundle's own bundle patch. A demand is
                  only interesting when the row belongs to a platform component (the presets), so
                  `-RowPattern` defaults to `^preset-`. Attributing the demand to the *patching*
                  bundle is what lets a reader see that a third-party bundle wired itself into a
                  platform preset.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [string[]]$Bundles = @(),
        [string]$RowPattern = '^preset-'
    )
    $pattern = [regex]::new($RowPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $demands = [System.Collections.Generic.List[object]]::new()
    $sources = [System.Collections.Generic.List[object]]::new()
    $profilePatch = Join-Path $ProfilePath 'cordis.patch.yml'
    if (Test-Path -LiteralPath $profilePatch -PathType Leaf) {
        $sources.Add([pscustomobject]@{ scope = 'profile'; path = $profilePatch })
    }
    foreach ($bundle in @($Bundles)) {
        if ([string]::IsNullOrWhiteSpace($bundle)) { continue }
        foreach ($fileName in $script:PatchFileNames) {
            $candidate = Join-Path (Join-Path (Join-Path $ProfilePath 'node_modules') $bundle) $fileName
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $sources.Add([pscustomobject]@{ scope = $bundle; path = $candidate })
                break
            }
        }
    }
    foreach ($source in $sources) {
        foreach ($row in @(Get-PatchInjectRows -Text (Get-ServiceDependencyText -Path $source.path))) {
            if (-not $pattern.IsMatch([string]$row.rowId)) { continue }
            if (@($row.services).Count -eq 0) { continue }
            $demands.Add([pscustomobject][ordered]@{
                    rowId    = [string]$row.rowId
                    scope    = [string]$source.scope
                    services = @($row.services)
                })
        }
    }
    return @($demands.ToArray())
}

function Resolve-AutoUpgradeServiceProviders {
    <#
    .SYNOPSIS  Find the bundles whose sources provide a demanded service.
    .DESCRIPTION  A bundle is a provider only when the service name appears next to a `provide`
                  call; a bundle that merely injects the same service is a consumer. Only the
                  bundle's own package files are read (node_modules subtrees are skipped) and the
                  byte budget is bounded so a large dependency tree cannot stall preparation.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [string[]]$Bundles = @(),
        [string[]]$Services = @(),
        [int]$MaxFiles = 400,
        [int]$MaxBytes = 24MB
    )
    $wanted = @($Services | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    $providers = [System.Collections.Generic.List[object]]::new()
    if ($wanted.Count -eq 0) { return @() }
    foreach ($bundle in @($Bundles)) {
        if ([string]::IsNullOrWhiteSpace($bundle)) { continue }
        $bundleRoot = Join-Path (Join-Path $ProfilePath 'node_modules') $bundle
        if (-not (Test-Path -LiteralPath $bundleRoot -PathType Container)) { continue }
        $found = [System.Collections.Generic.List[string]]::new()
        $files = [System.Collections.Generic.List[string]]::new()
        $budget = $MaxBytes
        # -Include is ignored with -LiteralPath, so select by extension. Only the bundle's own
        # files are read: a nested dependency tree would be both slow and someone else's source.
        # The path test must be bundle-relative: the absolute path of every file already contains
        # a `node_modules` segment, so an absolute match would discard the whole bundle.
        $rootPrefix = $bundleRoot.TrimEnd([char]'\', [char]'/') + [System.IO.Path]::DirectorySeparatorChar
        $candidates = @(Get-ChildItem -LiteralPath $bundleRoot -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object {
                    $relative = $_.FullName.Substring($rootPrefix.Length)
                    ($relative -notmatch '^node_modules[\\/]') -and ($_.Extension -in @('.js', '.cjs', '.mjs', '.yml', '.yaml'))
                } |
                Select-Object -First $MaxFiles)
        foreach ($file in $candidates) {
            if ($budget -le 0) { break }
            if ($file.Length -gt $budget) { continue }
            $budget -= [int]$file.Length
            $text = Get-ServiceDependencyText -Path $file.FullName
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            foreach ($service in $wanted) {
                if ($found -contains $service) { continue }
                $needle = [regex]::Escape($service)
                # Direct form: provide("service", ...) / provide?.('service', ...)
                $direct = [regex]::IsMatch($text, ('provide\s*[\(\?\.]{0,4}\s*["'']' + $needle))
                # Bound form: the bundle aliases the name first, then provides the alias.
                #   var SERVICE = "biliBasicCompactionPolicy"; ctx.reflect?.provide?.(SERVICE, ...)
                # An alias that is only injected (never provided) keeps the bundle a consumer.
                if (-not $direct) {
                    foreach ($assignment in [regex]::Matches($text, ('([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*["'']' + $needle + '["'']'))) {
                        $alias = [regex]::Escape($assignment.Groups[1].Value)
                        if ([regex]::IsMatch($text, ('provide\s*[\(\?\.]{0,4}\s*' + $alias + '\b'))) { $direct = $true; break }
                    }
                }
                if ($direct) {
                    $found.Add($service)
                    $files.Add($file.FullName)
                }
            }
        }
        if ($found.Count -gt 0) {
            $providers.Add([pscustomobject][ordered]@{
                    bundle   = [string]$bundle
                    services = @($found.ToArray())
                    evidence = @($files.ToArray())
                })
        }
    }
    return @($providers.ToArray())
}

function Resolve-AutoUpgradeStagedDisableSet {
    <#
    .SYNOPSIS  Split the staged-disable candidates into "safe to disable" and "must stay enabled".
    .DESCRIPTION  A bundle that provides a service a platform row demands is exempted from the
                  staged disable set: without it every preset that injects the service stays
                  pending and no post-upgrade session can be created. The exemption is reported,
                  never silent.

                  `-EnabledProven` is the set the rehearsal proved runnable on the target core. A
                  provider outside it is a conflict: keeping it enabled breaks the first boot,
                  disabling it locks the presets, so the roster is refused instead of guessed.
    #>
    param(
        [string[]]$Candidates = @(),
        [object[]]$Demands = @(),
        [object[]]$Providers = @(),
        [string[]]$EnabledProven = @()
    )
    $providerIndex = [ordered]@{}
    foreach ($provider in @($Providers)) {
        if ($null -eq $provider) { continue }
        $providerIndex[[string]$provider.bundle] = @($provider.services)
    }
    # Every row that injects the service is kept: a reason that names only the last preset row
    # ("preset-cordis") understates the blast radius, which is exactly what the operator needs to see.
    $demanded = [ordered]@{}
    foreach ($demand in @($Demands)) {
        if ($null -eq $demand) { continue }
        foreach ($service in @($demand.services)) {
            $key = [string]$service
            if (-not $demanded.Contains($key)) { $demanded[$key] = [System.Collections.Generic.List[string]]::new() }
            $rowId = [string]$demand.rowId
            if (-not [string]::IsNullOrWhiteSpace($rowId) -and -not $demanded[$key].Contains($rowId)) { $demanded[$key].Add($rowId) }
        }
    }

    $disable = [System.Collections.Generic.List[object]]::new()
    $kept = [System.Collections.Generic.List[object]]::new()
    $conflicts = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in @($Candidates)) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (-not $providerIndex.Contains($candidate)) {
            $disable.Add([pscustomobject][ordered]@{ name = [string]$candidate })
            continue
        }
        $services = @($providerIndex[$candidate] | Where-Object { $demanded.Contains([string]$_) })
        $rows = [System.Collections.Generic.List[string]]::new()
        foreach ($service in $services) { foreach ($rowId in @($demanded[[string]$service])) { if (-not $rows.Contains($rowId)) { $rows.Add($rowId) } } }
        if ($services.Count -eq 0) {
            $disable.Add([pscustomobject][ordered]@{ name = [string]$candidate })
            continue
        }
        $proven = @($EnabledProven).Count -eq 0 -or (@($EnabledProven) -contains [string]$candidate)
        if (-not $proven) {
            $conflicts.Add([pscustomobject][ordered]@{
                    bundle   = [string]$candidate
                    services = @($services)
                    rows     = @($rows)
                })
            continue
        }
        $kept.Add([pscustomobject][ordered]@{
                name     = [string]$candidate
                reason   = "platform preset depends on a service only this bundle provides ($($services -join ', ') injected by $($rows -join ', ')); disabling it leaves every preset pending and no session can be created"
                services = @($services)
                rows     = @($rows)
            })
    }

    if ($conflicts.Count -gt 0) {
        $detail = @($conflicts | ForEach-Object { "$($_.bundle) [$($_.services -join ',')] for $($_.rows -join ',')" }) -join '; '
        throw "PRESET_SERVICE_DEPENDENCY_CONFLICT: the rehearsal did not prove these providers runnable on the target core, but a platform preset injects their service: $detail. Upgrade the provider, or ask the preset owner to make the injection optional, before preparing a Desktop roster."
    }

    return [pscustomobject][ordered]@{
        disable     = @($disable.ToArray())
        keptEnabled = @($kept.ToArray())
    }
}

Export-ModuleMember -Function Get-PatchInjectRows, Get-AutoUpgradeServiceDemands, Resolve-AutoUpgradeServiceProviders, Resolve-AutoUpgradeStagedDisableSet