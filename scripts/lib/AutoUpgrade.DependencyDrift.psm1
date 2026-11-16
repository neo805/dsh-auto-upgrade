Set-StrictMode -Version Latest

# Root dependency drift detection.
#
# pnpm hoists what the union of dependency ranges allows. Installing a plugin whose optional
# dependency wants an older major (billion-context 0.1.215 pulls jimp@1.6.1 -> zod ^3.23.8) can
# therefore silently move the profile root from zod 4 to zod 3 while every other plugin keeps a
# nested copy. Boot still succeeds and only the bare-zod consumers break at runtime, so the
# verifier has to compare the root packages before and after the candidate install.

function Get-AutoUpgradeVersionMajor {
    param([AllowNull()][string]$Version)

    if ([string]::IsNullOrWhiteSpace($Version)) { return $null }
    if ($Version -match '^(\d+)') { return [int]$Matches[1] }
    return $null
}

function Read-AutoUpgradePackageVersion {
    param([Parameter(Mandatory)][string]$PackageRoot)

    $manifestPath = Join-Path $PackageRoot 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $null }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -Depth 8
    } catch {
        return $null
    }
    if ($null -eq $manifest -or -not ($manifest -is [System.Collections.IDictionary])) { return $null }
    if (-not $manifest.Contains('version')) { return $null }
    $version = [string]$manifest['version']
    if ([string]::IsNullOrWhiteSpace($version)) { return $null }
    return $version
}

function Get-AutoUpgradeRootPackageVersions {
    param([Parameter(Mandatory)][string]$ProfilePath)

    $versions = [ordered]@{}
    $root = Join-Path $ProfilePath 'node_modules'
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $versions }

    foreach ($entry in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
        $name = [string]$entry.Name
        if ($name.StartsWith('.')) { continue }
        if ($name.StartsWith('@')) {
            foreach ($child in @(Get-ChildItem -LiteralPath $entry.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
                $childName = [string]$child.Name
                if ($childName.StartsWith('.')) { continue }
                $version = Read-AutoUpgradePackageVersion -PackageRoot $child.FullName
                if ($null -ne $version) { $versions["$name/$childName"] = $version }
            }
            continue
        }
        $version = Read-AutoUpgradePackageVersion -PackageRoot $entry.FullName
        if ($null -ne $version) { $versions[$name] = $version }
    }

    return $versions
}

function Compare-AutoUpgradeRootDependencies {
    param(
        [AllowNull()][object]$Base,
        [AllowNull()][object]$Candidate
    )

    function Get-DriftEntry {
        param($Table, [string]$Name)
        if ($null -eq $Table) { return $null }
        if ($Table -is [System.Collections.IDictionary]) {
            if ($Table.Contains($Name)) { return [string]$Table[$Name] }
            return $null
        }
        $property = $Table.PSObject.Properties[$Name]
        if ($null -ne $property) { return [string]$property.Value }
        return $null
    }

    $names = New-Object System.Collections.Generic.List[string]
    if ($null -ne $Base) {
        foreach ($key in @($Base.Keys)) { $names.Add([string]$key) }
    }
    if ($null -ne $Candidate) {
        foreach ($key in @($Candidate.Keys)) {
            if (-not $names.Contains([string]$key)) { $names.Add([string]$key) }
        }
    }

    $changes = New-Object System.Collections.Generic.List[object]
    $blocking = New-Object System.Collections.Generic.List[object]
    foreach ($name in @($names | Sort-Object -CaseSensitive)) {
        $from = Get-DriftEntry -Table $Base -Name $name
        $to = Get-DriftEntry -Table $Candidate -Name $name
        if ([string]::IsNullOrEmpty($from) -and [string]::IsNullOrEmpty($to)) { continue }
        if ($from -ceq $to) { continue }

        $change = 'changed'
        if ([string]::IsNullOrEmpty($from)) { $change = 'added' }
        elseif ([string]::IsNullOrEmpty($to)) { $change = 'removed' }
        else {
            $fromMajor = Get-AutoUpgradeVersionMajor -Version $from
            $toMajor = Get-AutoUpgradeVersionMajor -Version $to
            if ($null -ne $fromMajor -and $null -ne $toMajor) {
                if ($toMajor -lt $fromMajor) { $change = 'major-downgrade' }
                elseif ($toMajor -gt $fromMajor) { $change = 'major-upgrade' }
                else { $change = 'changed' }
            }
        }

        $entry = [ordered]@{ name = $name; from = $from; to = $to; change = $change }
        $changes.Add($entry)
        if ($change -in @('major-downgrade')) { $blocking.Add($entry) }
    }

    return [ordered]@{
        schemaVersion   = 1
        kind            = 'dependency-drift'
        blocking        = ($blocking.Count -gt 0)
        baseCount       = if ($null -eq $Base) { 0 } else { @($Base.Keys).Count }
        candidateCount  = if ($null -eq $Candidate) { 0 } else { @($Candidate.Keys).Count }
        changes         = $changes.ToArray()
        blockingChanges = $blocking.ToArray()
    }
}

Export-ModuleMember -Function Get-AutoUpgradeRootPackageVersions, Compare-AutoUpgradeRootDependencies
