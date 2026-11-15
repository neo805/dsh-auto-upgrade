#requires -Version 7.0
<#
.SYNOPSIS
    Resolve loader module names that a profile patch or an agent preset asks the target core to load.

.DESCRIPTION
    A bundle-level engine/peer check cannot see one class of breakage: a profile patch or an
    agent preset that still names a module subpath the target core no longer exports. The
    package itself is installed and its own `engines`/`peerDependencies` are satisfied, yet the
    loader fails at `session/create` with `never started` because the export map is gone.

    This module collects every `name:` reference from:

        * the profile's `cordis.patch.yml`;
        * each installed bundle's `cordis.patch.yml`;
        * each installed bundle's `presets/**/*.yml` (agent-plane compositions).

    and resolves it against the profile's `node_modules`, the scopes next to installed bundles,
    and the target core's `node_modules` using the package `exports` map. References inside a
    profile `preset-*` override or inside an agent preset are BLOCKING: a preset that cannot
    compose makes every session that selects it unusable even though the host itself booted.
    Host-plane patch rows are reported as advisory because a bad row already fails the boot gate.

    The resolver is intentionally conservative: it only claims a reference is broken when the
    package is installed and its `exports` map (or on-disk file) proves the subpath is absent.
    Unknown packages are reported with reason `package not found` so the caller can decide.
#>

Set-StrictMode -Version Latest

function Get-LoaderJsonFile {
    <# .SYNOPSIS  Read a JSON file as hashtables without importing another module. #>
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "loader resolution: file not found: $Path" }
    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -Depth 32
}

function Get-LoaderOptional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Split-LoaderModuleName {
    param([string]$Name)
    $trimmed = $Name.Trim()
    if ($trimmed.StartsWith('@')) {
        $parts = $trimmed.Split('/', 3)
        if ($parts.Count -lt 2) { return [pscustomobject]@{ package = $trimmed; subpath = '' } }
        $package = "$($parts[0])/$($parts[1])"
        $subpath = if ($parts.Count -ge 3) { $parts[2] } else { '' }
        return [pscustomobject]@{ package = $package; subpath = $subpath }
    }
    $index = $trimmed.IndexOf('/')
    if ($index -lt 0) { return [pscustomobject]@{ package = $trimmed; subpath = '' } }
    return [pscustomobject]@{ package = $trimmed.Substring(0, $index); subpath = $trimmed.Substring($index + 1) }
}

function Test-LoaderExportsSubpath {
    param([object]$Exports, [string]$Subpath)
    if ($null -eq $Exports) { return $false }
    $target = './' + $Subpath.TrimStart('./')
    if ($Exports -is [System.Collections.IDictionary]) {
        foreach ($key in $Exports.Keys) {
            $pattern = [string]$key
            if ($pattern -ceq $target) { return $true }
            if ($pattern.Contains('*')) {
                # Node export patterns match any suffix, including further '/' segments.
                $regex = '^' + [regex]::Escape($pattern).Replace('\*', '.*') + '$'
                if ($target -match $regex) { return $true }
            }
        }
        return $false
    }
    if ($Exports -is [string] -or $Exports -is [array]) { return $false }
    $properties = $Exports.PSObject.Properties
    if ($null -eq $properties) { return $false }
    foreach ($property in $properties) {
        $pattern = [string]$property.Name
        if ($pattern -ceq $target) { return $true }
        if ($pattern.Contains('*')) {
            $regex = '^' + [regex]::Escape($pattern).Replace('\*', '.*') + '$'
            if ($target -match $regex) { return $true }
        }
    }
    return $false
}

function Test-LoaderExportsRoot {
    param([object]$Exports)
    if ($null -eq $Exports) { return $true }
    if ($Exports -is [string] -or $Exports -is [array]) { return $true }
    if ($Exports -is [System.Collections.IDictionary]) { return $Exports.Contains('.') }
    return ($null -ne $Exports.PSObject.Properties['.'])
}

function Test-LoaderFileSubpath {
    param([string]$PackageRoot, [string]$Subpath)
    $candidate = Join-Path $PackageRoot $Subpath
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $true }
    foreach ($extension in @('.js', '.mjs', '.cjs', '.json', '.node')) {
        if (Test-Path -LiteralPath ($candidate + $extension) -PathType Leaf) { return $true }
    }
    if (Test-Path -LiteralPath $candidate -PathType Container) {
        foreach ($indexName in @('index.js', 'index.mjs', 'index.cjs')) {
            if (Test-Path -LiteralPath (Join-Path $candidate $indexName) -PathType Leaf) { return $true }
        }
    }
    return $false
}

function Get-LoaderSearchRoots {
    param([string]$ProfilePath, [string[]]$Bundles, [string]$CorePath)
    $roots = [System.Collections.Generic.List[string]]::new()
    $profileModules = Join-Path $ProfilePath 'node_modules'
    if (Test-Path -LiteralPath $profileModules -PathType Container) { $roots.Add($profileModules) }
    foreach ($bundle in @($Bundles)) {
        if ([string]::IsNullOrWhiteSpace($bundle)) { continue }
        $bundleModules = Join-Path (Join-Path $profileModules $bundle) 'node_modules'
        if (Test-Path -LiteralPath $bundleModules -PathType Container) { $roots.Add($bundleModules) }
    }
    if (-not [string]::IsNullOrWhiteSpace($CorePath)) {
        $coreModules = Join-Path $CorePath 'node_modules'
        if (Test-Path -LiteralPath $coreModules -PathType Container) { $roots.Add($coreModules) }
        # Some core halves live one level deeper (e.g. dsh-web-app/node_modules).
        $coreScopes = Join-Path $coreModules '@deepseek-ai'
        if (Test-Path -LiteralPath $coreScopes -PathType Container) {
            foreach ($scopeDir in @(Get-ChildItem -LiteralPath $coreScopes -Directory -ErrorAction SilentlyContinue)) {
                $nested = Join-Path $scopeDir.FullName 'node_modules'
                if (Test-Path -LiteralPath $nested -PathType Container) { $roots.Add($nested) }
            }
        }
    }
    return @($roots | Select-Object -Unique)
}

function Find-LoaderPackageRoot {
    param([string]$Package, [string[]]$Roots)
    foreach ($root in @($Roots)) {
        $candidate = Join-Path $root $Package
        if (Test-Path -LiteralPath (Join-Path $candidate 'package.json') -PathType Leaf) { return $candidate }
    }
    return $null
}

function Resolve-LoaderReference {
    param([string]$Name, [string[]]$Roots)
    $parts = Split-LoaderModuleName -Name $Name
    $packageRoot = Find-LoaderPackageRoot -Package $parts.package -Roots $Roots
    if ($null -eq $packageRoot) {
        return [pscustomobject]@{ ok = $false; version = ''; reason = "package '$($parts.package)' is not installed for this profile or core" }
    }
    $manifest = $null
    try { $manifest = Get-LoaderJsonFile -Path (Join-Path $packageRoot 'package.json') } catch { }
    $version = if ($null -ne $manifest) { [string](Get-LoaderOptional -Object $manifest -Name 'version') } else { '' }
    if ([string]::IsNullOrWhiteSpace($parts.subpath)) {
        $exports = if ($null -ne $manifest) { Get-LoaderOptional -Object $manifest -Name 'exports' } else { $null }
        if (Test-LoaderExportsRoot -Exports $exports) { return [pscustomobject]@{ ok = $true; version = $version } }
        return [pscustomobject]@{ ok = $false; version = $version; reason = "package '$($parts.package)' publishes an exports map without a root entry" }
    }
    $exports = if ($null -ne $manifest) { Get-LoaderOptional -Object $manifest -Name 'exports' } else { $null }
    if ($null -ne $exports) {
        if (Test-LoaderExportsSubpath -Exports $exports -Subpath $parts.subpath) { return [pscustomobject]@{ ok = $true; version = $version } }
        return [pscustomobject]@{ ok = $false; version = $version; reason = "subpath './$($parts.subpath)' is not exported by '$($parts.package)@$version'" }
    }
    if (Test-LoaderFileSubpath -PackageRoot $packageRoot -Subpath $parts.subpath) { return [pscustomobject]@{ ok = $true; version = $version } }
    return [pscustomobject]@{ ok = $false; version = $version; reason = "subpath './$($parts.subpath)' does not exist under '$($parts.package)@$version'" }
}

function Get-LoaderRows {
    <#
    .SYNOPSIS  Extract plugin-row names from a cordis patch or an agent-preset file.
    .DESCRIPTION  A `name:` key only names a loader module when it is the sibling of a plugin
                  list item's `id:` (the cordis patch/preset row shape). Nested `name:` fields
                  such as model display names or permission-preset labels must be ignored, so
                  this parser tracks the mapping-key stack and only accepts a `name:` whose
                  indentation is the row indentation plus two.
    #>
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $lines = [System.IO.File]::ReadAllLines($Path)
    $rows = [System.Collections.Generic.List[object]]::new()
    $keyStack = [System.Collections.Generic.List[object]]::new()
    $itemStack = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $lines.Count; $index++) {
        $line = $lines[$index]
        if ($line.TrimStart().StartsWith('#')) { continue }
        $itemMatch = [regex]::Match($line, '^(\s*)-\s+id:\s*(.+)$')
        if ($itemMatch.Success) {
            $itemIndent = $itemMatch.Groups[1].Value.Length
            $itemId = ($itemMatch.Groups[2].Value -replace '\s+#.*$', '').Trim().Trim([char[]]@("'", '"'))
            while ($itemStack.Count -gt 0 -and $itemStack[$itemStack.Count - 1].indent -ge $itemIndent) { $itemStack.RemoveAt($itemStack.Count - 1) }
            $itemStack.Add([pscustomobject]@{ indent = $itemIndent; id = $itemId })
            continue
        }
        $keyMatch = [regex]::Match($line, '^(\s*)([A-Za-z_][A-Za-z0-9_.-]*):\s*(.*)$')
        if (-not $keyMatch.Success) { continue }
        $keyIndent = $keyMatch.Groups[1].Value.Length
        $key = [string]$keyMatch.Groups[2].Value
        if ($key -cne 'name') {
            while ($keyStack.Count -gt 0 -and $keyStack[$keyStack.Count - 1].indent -ge $keyIndent) { $keyStack.RemoveAt($keyStack.Count - 1) }
            $keyStack.Add([pscustomobject]@{ indent = $keyIndent; name = $key })
            continue
        }
        $nameMatch = [regex]::Match($line, '^\s*(?:-\s+)?name:\s*[''"]?([^''"#\s]+)')
        if (-not $nameMatch.Success) { continue }
        $name = [string]$nameMatch.Groups[1].Value
        $candidate = $null
        for ($position = $itemStack.Count - 1; $position -ge 0; $position--) {
            if ($itemStack[$position].indent -lt $keyIndent) { $candidate = $itemStack[$position]; break }
        }
        if ($null -eq $candidate -or ($candidate.indent + 2) -ne $keyIndent) { continue }
        $parent = $null
        for ($position = $keyStack.Count - 1; $position -ge 0; $position--) {
            if ($keyStack[$position].indent -lt $candidate.indent) { $parent = $keyStack[$position]; break }
        }
        $owner = $null
        for ($position = $itemStack.Count - 1; $position -ge 0; $position--) {
            if ($itemStack[$position].indent -lt $candidate.indent) { $owner = $itemStack[$position]; break }
        }
        $rows.Add([pscustomobject][ordered]@{
            name      = $name
            line      = $index + 1
            parentKey = if ($null -ne $parent) { [string]$parent.name } else { '' }
            itemId    = [string]$candidate.id
            ownerId   = if ($null -ne $owner) { [string]$owner.id } else { '' }
        })
    }
    return @($rows.ToArray())
}

function Test-LoaderRowName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    # Loader protocol aliases (cordis:group) and relative/expression values are not modules.
    if ($Name.StartsWith('.') -or $Name.StartsWith('/') -or $Name.StartsWith('$') -or $Name.Contains(':')) { return $false }
    return $true
}

function Get-LoaderPresetReferences {
    param([string]$ProfilePatch, [string]$ProfilePath, [string[]]$Bundles)
    $references = [System.Collections.Generic.List[object]]::new()
    if (Test-Path -LiteralPath $ProfilePatch -PathType Leaf) {
        foreach ($row in @(Get-LoaderRows -Path $ProfilePatch)) {
            # Only the root plugin list and a preset override's `plugins:` list carry loader rows.
            # A nested `models:` / `presets:` mapping also uses `name:` for display labels.
            if ($row.parentKey -notin @('', 'plugins')) { continue }
            if (-not (Test-LoaderRowName -Name $row.name)) { continue }
            # Rows nested under a preset override's `plugins:` compose every session that
            # selects that preset, so they are blocking; host-plane rows are advisory.
            $inPreset = ($row.parentKey -ceq 'plugins' -and $row.ownerId -like 'preset-*')
            $references.Add([pscustomobject][ordered]@{
                name     = [string]$row.name
                file     = $ProfilePatch
                line     = [int]$row.line
                blocking = $inPreset
                scope    = if ($inPreset) { "preset override '$($row.ownerId)'" } else { 'profile patch' }
            })
        }
    }
    foreach ($bundle in @($Bundles)) {
        if ([string]::IsNullOrWhiteSpace($bundle)) { continue }
        $bundleDir = Join-Path (Join-Path $ProfilePath 'node_modules') $bundle
        if (-not (Test-Path -LiteralPath (Join-Path $bundleDir 'package.json') -PathType Leaf)) { continue }
        $patch = Join-Path $bundleDir 'cordis.patch.yml'
        foreach ($row in @(Get-LoaderRows -Path $patch)) {
            if (-not (Test-LoaderRowName -Name $row.name)) { continue }
            $references.Add([pscustomobject][ordered]@{
                name     = [string]$row.name
                file     = $patch
                line     = [int]$row.line
                blocking = $false
                scope    = "bundle '$bundle' patch"
            })
        }
        $presetsDir = Join-Path $bundleDir 'presets'
        if (Test-Path -LiteralPath $presetsDir -PathType Container) {
            foreach ($file in @(Get-ChildItem -LiteralPath $presetsDir -Recurse -File -Include '*.yml', '*.yaml' -ErrorAction SilentlyContinue)) {
                foreach ($row in @(Get-LoaderRows -Path $file.FullName)) {
                    if ($row.parentKey -notin @('', 'plugins')) { continue }
                    if (-not (Test-LoaderRowName -Name $row.name)) { continue }
                    # A preset that cannot compose makes every session selecting it unusable.
                    $references.Add([pscustomobject][ordered]@{
                        name     = [string]$row.name
                        file     = $file.FullName
                        line     = [int]$row.line
                        blocking = $true
                        scope    = "bundle '$bundle' agent preset '$($file.Name)'"
                    })
                }
            }
        }
    }
    return @($references.ToArray())
}

function Resolve-AutoUpgradeLoaderReferences {
    <#
    .SYNOPSIS
        Resolve every loader name a profile patch or agent preset asks the target core to load.
    .DESCRIPTION
        Returns `ok` (no blocking unresolved reference), the complete reference list with
        `ok`/`reason`/`version`, and only the blocking failures. Callers must treat any
        blocking failure as "this profile cannot create a session with that preset", regardless
        of the host inventory showing every bundle active.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [Parameter(Mandatory = $true)][string]$CorePath,
        [string[]]$Bundles
    )
    $profilePathResolved = [System.IO.Path]::GetFullPath($ProfilePath)
    $manifest = Get-LoaderJsonFile -Path (Join-Path $profilePathResolved 'package.json')
    $declared = @($manifest.dsh.profile.bundles | ForEach-Object { [string]$_ } | Where-Object { $_ })
    $effectiveBundles = if ($null -ne $Bundles -and @($Bundles).Count -gt 0) { @($Bundles) } else { $declared }
    $roots = @(Get-LoaderSearchRoots -ProfilePath $profilePathResolved -Bundles $effectiveBundles -CorePath $CorePath)
    $patchPath = Join-Path $profilePathResolved 'cordis.patch.yml'
    $references = @(Get-LoaderPresetReferences -ProfilePatch $patchPath -ProfilePath $profilePathResolved -Bundles $effectiveBundles)
    $resolved = [System.Collections.Generic.List[object]]::new()
    foreach ($reference in $references) {
        $result = Resolve-LoaderReference -Name $reference.name -Roots $roots
        $resolved.Add([pscustomobject][ordered]@{
            name     = [string]$reference.name
            scope    = [string]$reference.scope
            file     = [string]$reference.file
            line     = [int]$reference.line
            blocking = [bool]$reference.blocking
            ok       = [bool]$result.ok
            version  = [string]$result.version
            reason   = if ($result.ok) { $null } else { [string]$result.reason }
        })
    }
    $list = @($resolved.ToArray())
    $blocking = @($list | Where-Object { -not $_.ok -and $_.blocking })
    return [pscustomobject][ordered]@{
        schemaVersion        = 1
        kind                 = 'loader-resolution'
        ok                   = ($blocking.Count -eq 0)
        referenceCount       = $list.Count
        blockingFailureCount = $blocking.Count
        references           = $list
        failures             = @($list | Where-Object { -not $_.ok })
    }
}

Export-ModuleMember -Function @('Resolve-AutoUpgradeLoaderReferences')
