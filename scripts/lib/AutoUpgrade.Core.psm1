#requires -Version 7.0
<#
.SYNOPSIS
    Pure, deterministic helpers for dsh-auto-upgrade.

.DESCRIPTION
    Nothing in this module touches a live profile: it parses, hashes, compares,
    serializes and appends. Side effects are limited to the paths the caller passes
    (journal, lock, atomic write).

    The canonical-JSON and hash helpers exist because PowerShell's ConvertTo-Json
    does not promise key order, and every plan/report fingerprint depends on a
    stable byte sequence.
#>

Set-StrictMode -Version Latest

$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

# ---------------------------------------------------------------- serialization

function ConvertTo-CanonicalJson {
    <#
    .SYNOPSIS  Deterministic JSON: object keys sorted (ordinal), fixed numbers, no whitespace.
    #>
    param([Parameter(Mandatory = $true)][AllowNull()]$Value)

    if ($null -eq $Value) { return 'null' }

    if ($Value -is [string] -or $Value -is [char] -or $Value -is [guid] -or $Value -is [datetime] -or $Value -is [datetimeoffset]) {
        return (ConvertTo-Json -InputObject ([string]$Value) -Compress)
    }
    if ($Value -is [bool]) {
        if ($Value) { return 'true' } else { return 'false' }
    }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        return ([double]$Value).ToString('R', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [uint32] -or $Value -is [uint64]) {
        return ([string]$Value)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $pairs = [System.Collections.Generic.List[string]]::new()
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($key in $Value.Keys) { $names.Add([string]$key) }
        $arr = $names.ToArray()
        [Array]::Sort($arr, [System.StringComparer]::Ordinal)
        foreach ($name in $arr) {
            $pairs.Add((ConvertTo-Json -InputObject $name -Compress) + ':' + (ConvertTo-CanonicalJson -Value $Value[$name]))
        }
        return '{' + ($pairs -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-CanonicalJson -Value $item)) }
        return '[' + ($items -join ',') + ']'
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $props = @($Value.PSObject.Properties)
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($prop in $props) { $names.Add($prop.Name) }
        $arr = $names.ToArray()
        [Array]::Sort($arr, [System.StringComparer]::Ordinal)
        $pairs = [System.Collections.Generic.List[string]]::new()
        foreach ($name in $arr) {
            $pairs.Add((ConvertTo-Json -InputObject $name -Compress) + ':' + (ConvertTo-CanonicalJson -Value $Value.$name))
        }
        return '{' + ($pairs -join ',') + '}'
    }

    return (ConvertTo-Json -InputObject ([string]$Value) -Compress)
}

function Get-ShortHash {
    <#
    .SYNOPSIS  First N hex chars of the SHA-256 of a UTF-8 string.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [ValidateRange(6, 64)][int]$Length = 12
    )
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash($script:Utf8NoBom.GetBytes($Text))
    } finally {
        $sha.Dispose()
    }
    $hex = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    return $hex.Substring(0, $Length)
}

function Get-FileHashHex {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# ---------------------------------------------------------------- semver

function ConvertTo-SemVer {
    <#
    .SYNOPSIS  Parse major.minor.patch[-prerelease][+build]; $null when unparsable.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Version)

    if ($Version -notmatch '^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.\-]+))?(?:\+[0-9A-Za-z.\-]+)?$') {
        return $null
    }
    return [pscustomobject]@{
        Major = [int]$Matches[1]
        Minor = [int]$Matches[2]
        Patch = [int]$Matches[3]
        Pre   = $Matches[4]
        Raw   = $Version
    }
}

function Compare-SemVer {
    <#
    .SYNOPSIS  -1 / 0 / 1, semver precedence (prerelease < release, numeric identifiers compared numerically).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Left,
        [Parameter(Mandatory = $true)][string]$Right
    )
    $a = ConvertTo-SemVer -Version $Left
    $b = ConvertTo-SemVer -Version $Right
    if ($null -eq $a -or $null -eq $b) {
        throw "Compare-SemVer: unparsable version ('$Left' vs '$Right')"
    }
    foreach ($field in 'Major', 'Minor', 'Patch') {
        if ($a.$field -ne $b.$field) { return [Math]::Sign($a.$field - $b.$field) }
    }
    $ap = $a.Pre
    $bp = $b.Pre
    if ([string]::IsNullOrEmpty($ap) -and [string]::IsNullOrEmpty($bp)) { return 0 }
    if ([string]::IsNullOrEmpty($ap)) { return 1 }
    if ([string]::IsNullOrEmpty($bp)) { return -1 }

    $pa = $ap.Split('.')
    $pb = $bp.Split('.')
    $max = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $max; $i++) {
        if ($i -ge $pa.Count) { return -1 }
        if ($i -ge $pb.Count) { return 1 }
        $x = $pa[$i]
        $y = $pb[$i]
        $xn = $x -match '^\d+$'
        $yn = $y -match '^\d+$'
        if ($xn -and $yn) {
            $c = [Math]::Sign([int64]$x - [int64]$y)
        } elseif ($xn) {
            $c = -1
        } elseif ($yn) {
            $c = 1
        } else {
            $c = [Math]::Sign([string]::CompareOrdinal($x, $y))
        }
        if ($c -ne 0) { return $c }
    }
    return 0
}

function Test-SemVerRange {
    <#
    .SYNOPSIS  Comparator-set membership: '>=a <b', '^x.y.z', 'x.y.z', '*', and '||' alternatives.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Range
    )
    $range = $Range.Trim()
    if ($range -eq '' -or $range -eq '*') { return $true }

    foreach ($alternative in ($range -split '\|\|')) {
        $ok = $true
        foreach ($token in ($alternative.Trim() -split '\s+')) {
            if ([string]::IsNullOrWhiteSpace($token)) { continue }
            if ($token -eq '*') { continue }

            if ($token -match '^\^(.+)$') {
                $base = $Matches[1]
                $parsed = ConvertTo-SemVer -Version $base
                if ($null -eq $parsed) { $ok = $false; break }
                # caret: ^1.2.3 -> <2.0.0-0;  ^0.2.3 -> <0.3.0-0;  ^0.0.3 -> <0.0.4-0
                if ($parsed.Major -gt 0) {
                    $upper = '{0}.0.0-0' -f ($parsed.Major + 1)
                } elseif ($parsed.Minor -gt 0) {
                    $upper = '0.{0}.0-0' -f ($parsed.Minor + 1)
                } else {
                    $upper = '0.0.{0}-0' -f ($parsed.Patch + 1)
                }
                if ((Compare-SemVer -Left $Version -Right $base) -lt 0) { $ok = $false; break }
                if ((Compare-SemVer -Left $Version -Right $upper) -ge 0) { $ok = $false; break }
                continue
            }

            if ($token -match '^(>=|<=|>|<|=)(.+)$') {
                $op = $Matches[1]
                $target = $Matches[2]
                $c = Compare-SemVer -Left $Version -Right $target
                $pass = switch ($op) {
                    '>=' { $c -ge 0 }
                    '<=' { $c -le 0 }
                    '>'  { $c -gt 0 }
                    '<'  { $c -lt 0 }
                    '='  { $c -eq 0 }
                }
                if (-not $pass) { $ok = $false; break }
                continue
            }

            $c = Compare-SemVer -Left $Version -Right $token
            if ($c -ne 0) { $ok = $false; break }
        }
        if ($ok) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------- spec parsing

function Get-PluginSpecKind {
    <#
    .SYNOPSIS  npm | file | link | workspace | git | unknown
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Spec)

    $s = $Spec.Trim()
    if ($s -eq '') { return 'unknown' }

    if ($s -match '^(file):') { return 'file' }
    if ($s -match '^(link):') { return 'link' }
    if ($s -match '^(workspace):') { return 'workspace' }
    if ($s -match '^npm:') { return 'npm' }
    if ($s -match '^(git\+|git:|github:|gitlab:|bitbucket:|ssh://)') { return 'git' }
    if ($s -match '^https?://.+\.git(#.*)?$') { return 'git' }
    if ($s -in @('latest', 'next', 'beta', 'alpha', 'canary')) { return 'npm' }
    if ($s -match '^[v^~=<>*]?\d+(\.\d+){0,2}(-[0-9A-Za-z.\-]+)?(\+[0-9A-Za-z.\-]+)?$') { return 'npm' }
    if ($s -match '^[v^~=<>*]') { return 'npm' }
    return 'unknown'
}

# ---------------------------------------------------------------- journal

function Add-JournalEntry {
    <#
    .SYNOPSIS  Append one JSONL record; seq is derived from the last line.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Phase,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][string]$Op,
        [bool]$Ok = $true,
        [AllowNull()]$Detail = $null
    )

    $seq = 1
    if (Test-Path -LiteralPath $Path) {
        $lines = [System.IO.File]::ReadAllLines($Path, $script:Utf8NoBom)
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
            try {
                $last = $lines[$i] | ConvertFrom-Json -AsHashtable
                if ($last.Contains('seq') -and $null -ne $last['seq']) { $seq = [int]$last['seq'] + 1 }
            } catch {
                $seq = @($lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count + 1
            }
            break
        }
    }

    $entry = [ordered]@{
        seq    = $seq
        at     = (Get-Date).ToString('o')
        phase  = $Phase
        target = $Target
        op     = $Op
        ok     = [bool]$Ok
    }
    if ($null -ne $Detail) { $entry.detail = $Detail }

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $line = (ConvertTo-CanonicalJson -Value $entry) + "`n"
    [System.IO.File]::AppendAllText($Path, $line, $script:Utf8NoBom)
}

function Read-Journal {
    <#
    .SYNOPSIS  Replay entries; torn lines are counted, never fatal.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    $result = [pscustomobject]@{ entries = @(); corrupted = 0 }
    if (-not (Test-Path -LiteralPath $Path)) { return $result }

    $entries = [System.Collections.Generic.List[object]]::new()
    $corrupted = 0
    foreach ($line in [System.IO.File]::ReadAllLines($Path, $script:Utf8NoBom)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = $line | ConvertFrom-Json -AsHashtable
            if (-not $obj.Contains('seq') -or -not $obj.Contains('op')) { $corrupted++; continue }
            $entries.Add($obj)
        } catch {
            $corrupted++
        }
    }
    $sorted = @($entries | Sort-Object { [int]$_.seq })
    return [pscustomobject]@{ entries = $sorted; corrupted = $corrupted }
}

# ---------------------------------------------------------------- lock / atomic write

function Enter-AutoUpgradeLock {
    <#
    .SYNOPSIS  Exclusive file handle as the single-instance lock; $null when held elsewhere.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$TimeoutSeconds = 0
    )

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }

    $deadline = (Get-Date).AddSeconds([Math]::Max(0, $TimeoutSeconds))
    do {
        try {
            return [System.IO.File]::Open($Path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) { return $null }
            Start-Sleep -Milliseconds 200
        }
    } while ($true)
}

function Exit-AutoUpgradeLock {
    param([AllowNull()]$Lock)
    if ($null -ne $Lock) { $Lock.Dispose() }
}

function Write-TextAtomic {
    <#
    .SYNOPSIS  Write adjacent tmp file, then replace the target in one move.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $Text, $script:Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function New-SnapshotId {
    param(
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$Now,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ManifestJson
    )
    $stamp = ([datetimeoffset]::Parse($Now)).ToString('yyyyMMddHHmmss')
    $hash = Get-ShortHash -Text $ManifestJson -Length 8
    return "$Profile.$stamp-$hash"
}

# ---------------------------------------------------------------- environment helpers

function Resolve-DshHome {
    param([string]$Override)
    if (-not [string]::IsNullOrWhiteSpace($Override)) { return (Resolve-Path -LiteralPath $Override).Path }
    if (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) { return $env:DSH_HOME }
    return (Join-Path $HOME '.dsh')
}

function Get-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable)
}

function Get-DshVersion {
    <#
    .SYNOPSIS  Version of the running host, read from disk. Offline-safe; never runs dsh.
    #>
    param([string]$DshHome)

    $candidates = @()
    if ($env:APPDATA) { $candidates += (Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh\package.json') }
    if ($DshHome) { $candidates += (Join-Path $DshHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node\node_modules\@deepseek-ai\dsh\package.json') }
    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) {
            $pkg = Get-JsonFile -Path $path
            if ($pkg -and $pkg.Contains('version')) {
                return [pscustomobject]@{ version = [string]$pkg['version']; source = 'disk'; path = $path }
            }
        }
    }
    return [pscustomobject]@{ version = $null; source = 'unknown'; path = $null }
}

function Get-ProfileDependencies {
    <#
    .SYNOPSIS  Classify every dependency of one profile without touching the network.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$Profile
    )

    $profileDir = Join-Path $DshHome (Join-Path 'profiles' $Profile)
    $manifest = Join-Path $profileDir 'package.json'
    if (-not (Test-Path -LiteralPath $manifest)) { return @() }

    $hostRoot = if ($env:APPDATA) { Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh\node_modules' } else { $null }

    $pkg = Get-JsonFile -Path $manifest
    $deps = [System.Collections.Generic.List[object]]::new()
    if (-not $pkg -or -not $pkg.Contains('dependencies') -or -not $pkg['dependencies']) { return @() }

    $declared = $pkg['dependencies']
    foreach ($name in ($declared.Keys | Sort-Object)) {
        $spec = [string]$declared[$name]
        $kind = Get-PluginSpecKind -Spec $spec
        $installed = $null
        $engines = $null
        $peers = @()
        $pkgJson = Join-Path $profileDir (Join-Path 'node_modules' (Join-Path $name 'package.json'))
        if (Test-Path -LiteralPath $pkgJson) {
            $installedPkg = Get-JsonFile -Path $pkgJson
            if ($installedPkg) {
                if ($installedPkg.Contains('version')) { $installed = [string]$installedPkg['version'] }
                if ($installedPkg.Contains('engines') -and $installedPkg['engines']) {
                    $enginesTable = $installedPkg['engines']
                    if ($enginesTable -is [System.Collections.IDictionary] -and $enginesTable.Contains('dsh')) {
                        $engines = [string]$enginesTable['dsh']
                    }
                }
                if ($installedPkg.Contains('peerDependencies') -and $installedPkg['peerDependencies']) {
                    $peerTable = $installedPkg['peerDependencies']
                    $peers = @(foreach ($peerName in ($peerTable.Keys | Where-Object { $_ -match '^@deepseek-ai/dsh($|-)' } | Sort-Object)) {
                            # Resolve the peer against what the host actually ships; an absent
                            # peer package (e.g. dsh-invariants after 0.2.1) is itself a finding.
                            $resolved = $null
                            $candidates = @((Join-Path $profileDir "node_modules\$peerName\package.json"))
                            if ($hostRoot) {
                                $candidates += (Join-Path $hostRoot "$peerName\package.json")
                                $candidates += (Join-Path (Split-Path $hostRoot) "$peerName\package.json")
                            }
                            foreach ($candidate in $candidates) {
                                if (-not $candidate -or -not (Test-Path -LiteralPath $candidate)) { continue }
                                $peerPkg = Get-JsonFile -Path $candidate
                                if ($peerPkg -and $peerPkg.Contains('version')) {
                                    $resolved = [string]$peerPkg['version']
                                    break
                                }
                            }
                            [pscustomobject]@{ name = $peerName; range = [string]$peerTable[$peerName]; resolved = $resolved }
                        })
                }
            }
        }
        $deps.Add([pscustomobject]@{
            name      = $name
            spec      = $spec
            kind      = $kind
            installed = $installed
            present   = ($null -ne $installed)
            engines   = $engines
            peers     = $peers
        })
    }
    return $deps.ToArray()
}

function Test-PluginCompatibility {
    <#
    .SYNOPSIS  Gate classification: ok | version-mismatch | broken | unknown  (+ reasons).
    #>
    param(
        [Parameter(Mandatory = $true)]$Dependency,
        [AllowNull()][string]$DshVersion
    )

    $reasons = [System.Collections.Generic.List[string]]::new()
    if (-not $Dependency.present) {
        $reasons.Add('package not installed in node_modules')
        return [pscustomobject]@{ gate = 'broken'; reasons = $reasons.ToArray() }
    }
    if ([string]::IsNullOrWhiteSpace($DshVersion)) {
        return [pscustomobject]@{ gate = 'unknown'; reasons = @('host version unknown') }
    }

    $declared = [System.Collections.Generic.List[object]]::new()
    $missing = [System.Collections.Generic.List[string]]::new()

    if ($Dependency.engines) {
        $declared.Add([pscustomobject]@{ source = 'engines.dsh'; range = $Dependency.engines; against = $DshVersion })
    }
    foreach ($peer in $Dependency.peers) {
        if ($peer.resolved) {
            $declared.Add([pscustomobject]@{ source = $peer.name; range = $peer.range; against = $peer.resolved })
        } else {
            $missing.Add($peer.name)
        }
    }

    # Evaluate every resolvable declaration first: a missing client-side peer must not
    # mask a real range failure (e.g. a plugin pinned to the pre-0.2 line).
    $mismatch = $false
    foreach ($entry in $declared) {
        try {
            if (-not (Test-SemVerRange -Version $entry.against -Range $entry.range)) {
                $mismatch = $true
                $reasons.Add("$($entry.source) '$($entry.range)' does not include $($entry.against)")
            }
        } catch {
            $reasons.Add("$($entry.source) '$($entry.range)' unparsable")
        }
    }

    if ($mismatch) {
        foreach ($name in $missing) { $reasons.Add("peer $name not resolvable on disk (client-side or removed)") }
        return [pscustomobject]@{ gate = 'version-mismatch'; reasons = $reasons.ToArray() }
    }

    if ($missing.Count -gt 0) {
        # Client-side packages are bundled into the web client and are never on disk;
        # a removed host package looks identical. Both land in "unknown", not "broken":
        # the judge escalates only with runtime evidence.
        foreach ($name in $missing) { $reasons.Add("peer $name not resolvable on disk (client-side or removed)") }
        return [pscustomobject]@{ gate = 'unknown'; reasons = $reasons.ToArray() }
    }

    if ($declared.Count -eq 0) {
        return [pscustomobject]@{ gate = 'unknown'; reasons = @('no engines.dsh and no @deepseek-ai/dsh-* peer declared') }
    }

    return [pscustomobject]@{ gate = 'ok'; reasons = @() }
}

Export-ModuleMember -Function @(
    'ConvertTo-CanonicalJson'
    'Get-ShortHash'
    'Get-FileHashHex'
    'ConvertTo-SemVer'
    'Compare-SemVer'
    'Test-SemVerRange'
    'Get-PluginSpecKind'
    'Add-JournalEntry'
    'Read-Journal'
    'Enter-AutoUpgradeLock'
    'Exit-AutoUpgradeLock'
    'Write-TextAtomic'
    'New-SnapshotId'
    'Resolve-DshHome'
    'Get-JsonFile'
    'Get-DshVersion'
    'Get-ProfileDependencies'
    'Test-PluginCompatibility'
)
