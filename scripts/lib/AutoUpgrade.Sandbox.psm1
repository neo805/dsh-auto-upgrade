# Host sandbox and production-state watch for candidate verification.
#
# A verification host runs the candidate's own plugin code. Some plugins are daemons
# that keep state (and a port) outside the profile: billion-context, for example,
# records an instance under `$XDG_STATE_HOME/billion-context/instances` and rotates any
# older instance it finds on the same lane. Booting such a candidate next to the
# production host therefore lets the candidate shut the production proxy down.
#
# The sandbox redirects the XDG directories and TEMP into a transaction-owned root, so a
# candidate daemon starts with an empty instance registry. The external-state watch is a
# second line of defence: it fingerprints the production daemon roots before and after
# the gate and fails the gate when anything there moved, including plugins that ignore
# the XDG variables and write to the user profile directly.
Set-StrictMode -Version Latest

$script:SandboxSchemaVersion = 1
$script:DaemonBundleNames = @('billion-context', 'billion-context-dsh')
# Only rotation/shutdown artifacts are watched. The daemon's log and session files change
# during normal production use, so watching them would fail every gate that runs while a
# user is working. An instance appearing, disappearing or changing identity is exactly the
# signature of the incident this watch exists for.
$script:ExternalStateRootNames = @(
    '.local\state\billion-context\instances',
    '.local\state\billion-context\port-zone.json',
    '.local\state\billion-context\proxy-origin'
)

function Get-AutoUpgradeSandboxHash {
    param([AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return -join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })
    } finally {
        $sha.Dispose()
    }
}

function Get-AutoUpgradeDaemonBundleNames {
    <#
    .SYNOPSIS  Bundle names known to keep global daemon state outside the profile.
    .DESCRIPTION  The list is deliberately short and explicit: adding a name here makes
                  candidate boots refuse to run without a sandbox. Unknown plugins are
                  covered by the external-state watch instead.
    #>
    return @($script:DaemonBundleNames)
}

function New-AutoUpgradeHostSandbox {
    <#
    .SYNOPSIS  Create a private XDG/TEMP root for one candidate host.
    .DESCRIPTION  Returns an ordered descriptor whose `environment` hashtable can be
                  merged into the host process environment. The descriptor is also written
                  to `sandbox.json` next to the directories so a report can point at it.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [ValidatePattern('^[A-Za-z0-9._-]+$')][string]$Name = 'host'
    )
    $base = Join-Path $Root $Name
    $paths = [ordered]@{
        root   = $base
        state  = Join-Path $base 'xdg-state'
        data   = Join-Path $base 'xdg-data'
        cache  = Join-Path $base 'xdg-cache'
        config = Join-Path $base 'xdg-config'
        temp   = Join-Path $base 'tmp'
    }
    foreach ($path in $paths.Values) {
        $null = New-Item -ItemType Directory -Force -Path $path
    }
    $environment = [ordered]@{
        XDG_STATE_HOME  = [string]$paths.state
        XDG_DATA_HOME   = [string]$paths.data
        XDG_CACHE_HOME  = [string]$paths.cache
        XDG_CONFIG_HOME = [string]$paths.config
        TEMP            = [string]$paths.temp
        TMP             = [string]$paths.temp
    }
    $descriptor = [ordered]@{
        schemaVersion = $script:SandboxSchemaVersion
        kind          = 'host-sandbox'
        name          = $Name
        root          = $base
        paths         = $paths
        environment   = $environment
        createdAt     = (Get-Date).ToString('o')
    }
    $manifest = Join-Path $base 'sandbox.json'
    Set-Content -LiteralPath $manifest -Value (($descriptor | ConvertTo-Json -Depth 8 -Compress) + "`n") -Encoding UTF8
    return $descriptor
}

function Get-AutoUpgradeExternalDaemonStateRoots {
    <#
    .SYNOPSIS  Production daemon-state directories that a verification host must not touch.
    #>
    $profileRoot = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) { $env:USERPROFILE } elseif (-not [string]::IsNullOrWhiteSpace($env:HOME)) { $env:HOME } else { '' }
    if ([string]::IsNullOrWhiteSpace($profileRoot)) { return @() }
    $roots = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $script:ExternalStateRootNames) {
        $roots.Add((Join-Path $profileRoot $name))
    }
    return @($roots)
}

function Get-AutoUpgradeExternalStateSnapshot {
    <#
    .SYNOPSIS  Cheap structural fingerprint of production daemon state.
    .DESCRIPTION  Records every file's relative path, length and last-write time, then
                  hashes the sorted listing. It catches both new writes and in-place
                  rewrites without reading multi-megabyte state files.
    #>
    param([AllowEmptyCollection()][string[]]$Paths = @())
    if ($null -eq $Paths -or $Paths.Count -eq 0) { $Paths = @(Get-AutoUpgradeExternalDaemonStateRoots) }
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($path in @($Paths)) {
        if ([string]::IsNullOrWhiteSpace([string]$path)) { continue }
        $full = [System.IO.Path]::GetFullPath([string]$path)
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $item = Get-Item -LiteralPath $full -Force
            $stamp = Get-AutoUpgradeSandboxHash -Text ('{0}|{1}|{2}' -f $item.Name, $item.Length, $item.LastWriteTimeUtc.Ticks)
            $entries.Add([pscustomobject]@{ path = $full; exists = $true; fileCount = 1; totalBytes = [long]$item.Length; stamp = $stamp })
            continue
        }
        if (-not (Test-Path -LiteralPath $full -PathType Container)) {
            $entries.Add([pscustomobject]@{ path = $full; exists = $false; fileCount = 0; totalBytes = 0; stamp = $null })
            continue
        }
        $lines = [System.Collections.Generic.List[string]]::new()
        $count = 0
        [long]$bytes = 0
        foreach ($file in @(Get-ChildItem -LiteralPath $full -Recurse -Force -File -ErrorAction SilentlyContinue)) {
            $relative = $file.FullName.Substring($full.Length).TrimStart('\', '/')
            $lines.Add(('{0}|{1}|{2}' -f $relative, $file.Length, $file.LastWriteTimeUtc.Ticks))
            $count++
            $bytes += [long]$file.Length
        }
        $stamp = if ($count -eq 0) { 'empty' } else { Get-AutoUpgradeSandboxHash -Text ((@($lines | Sort-Object) -join "`n")) }
        $entries.Add([pscustomobject]@{ path = $full; exists = $true; fileCount = $count; totalBytes = $bytes; stamp = $stamp })
    }
    return [pscustomobject]@{ schemaVersion = $script:SandboxSchemaVersion; kind = 'external-state'; entries = @($entries.ToArray()) }
}

function Compare-AutoUpgradeExternalState {
    <#
    .SYNOPSIS  Compare two external-state snapshots.
    #>
    param([AllowNull()]$Before, [AllowNull()]$After)
    $changed = [System.Collections.Generic.List[object]]::new()
    $beforeEntries = if ($null -ne $Before) { @($Before.entries) } else { @() }
    $afterEntries = if ($null -ne $After) { @($After.entries) } else { @() }
    for ($i = 0; $i -lt [Math]::Min($beforeEntries.Count, $afterEntries.Count); $i++) {
        $beforeEntry = $beforeEntries[$i]
        $afterEntry = $afterEntries[$i]
        if ([string]$beforeEntry.path -cne [string]$afterEntry.path) {
            $changed.Add([pscustomobject]@{ path = [string]$beforeEntry.path; before = $beforeEntry.stamp; after = $afterEntry.stamp; reason = 'path-order-changed' })
            continue
        }
        if ([string]$beforeEntry.stamp -cne [string]$afterEntry.stamp) {
            $changed.Add([pscustomobject]@{
                    path          = [string]$beforeEntry.path
                    before        = $beforeEntry.stamp
                    after         = $afterEntry.stamp
                    beforeFiles   = [int]$beforeEntry.fileCount
                    afterFiles    = [int]$afterEntry.fileCount
                    beforeBytes   = [long]$beforeEntry.totalBytes
                    afterBytes    = [long]$afterEntry.totalBytes
                    reason        = 'content-changed'
                })
        }
    }
    if ($beforeEntries.Count -ne $afterEntries.Count) {
        $changed.Add([pscustomobject]@{ path = '(root-count)'; reason = 'root-set-changed' })
    }
    return [pscustomobject]@{
        schemaVersion = $script:SandboxSchemaVersion
        kind          = 'external-state-comparison'
        changed       = $changed.Count -gt 0
        changes       = @($changed.ToArray())
    }
}

function Test-AutoUpgradeProfileDaemonBundles {
    <#
    .SYNOPSIS  Daemon bundles declared by one profile's `dsh.profile.bundles`.
    #>
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $manifestPath = Join-Path $ProfilePath 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return @() }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable -Depth 32
    } catch {
        return @()
    }
    if ($null -eq $manifest -or -not $manifest.Contains('dsh')) { return @() }
    $dsh = $manifest['dsh']
    if ($dsh -isnot [System.Collections.IDictionary] -or -not $dsh.Contains('profile')) { return @() }
    $profile = $dsh['profile']
    if ($profile -isnot [System.Collections.IDictionary] -or -not $profile.Contains('bundles')) { return @() }
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($bundle in @($profile['bundles'])) {
        if ([string]::IsNullOrWhiteSpace([string]$bundle)) { continue }
        foreach ($daemon in $script:DaemonBundleNames) {
            if ([string]$bundle -ieq $daemon) {
                if (-not $found.Contains([string]$bundle)) { $found.Add([string]$bundle) }
            }
        }
    }
    return @($found.ToArray())
}

function Get-AutoUpgradeSandboxDaemonHealth {
    <#
    .SYNOPSIS  Is the candidate daemon alive inside its own sandbox?
    .DESCRIPTION  Daemons that fail fast (busy port, strict mode) leave the web host up while
                  the plugin is unusable. Reading the sandbox instance registry and checking
                  the recorded PID is the smallest proof that the candidate daemon actually
                  runs. Ports are recorded but not probed: a sandboxed daemon may ladder.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$StateRoot,
        [AllowEmptyCollection()][string[]]$BundleNames = @()
    )
    $instances = [System.Collections.Generic.List[object]]::new()
    $reasons = [System.Collections.Generic.List[string]]::new()
    $healthyBundles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $identityMismatch = $false
    $missingInstance = $false
    foreach ($bundle in @($BundleNames)) {
        if ([string]::IsNullOrWhiteSpace($bundle)) { continue }
        $healthyBundles.Remove([string]$bundle) | Out-Null
        $instancesDir = Join-Path (Join-Path $StateRoot $bundle) 'instances'
        if (-not (Test-Path -LiteralPath $instancesDir -PathType Container)) {
            $reasons.Add("$bundle wrote no instance registry under the sandbox")
            $missingInstance = $true
            continue
        }
        $files = @(Get-ChildItem -LiteralPath $instancesDir -Filter '*.json' -File -Force -ErrorAction SilentlyContinue)
        if ($files.Count -eq 0) {
            $reasons.Add("$bundle wrote no instance file under the sandbox")
            $missingInstance = $true
            continue
        }
        foreach ($file in $files) {
            $record = $null
            try { $record = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -AsHashtable -Depth 16 } catch { }
            if ($null -eq $record -or -not $record.Contains('pid')) {
                $reasons.Add("$bundle instance '$($file.Name)' has no pid")
                continue
            }
            $pidValue = 0
            if (-not [int]::TryParse([string]$record['pid'], [ref]$pidValue) -or $pidValue -le 0) {
                $reasons.Add("$bundle instance '$($file.Name)' has a non-numeric pid")
                continue
            }
            $process = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
            $alive = $null -ne $process
            $identityMatches = $false
            if ($alive) {
                $startText = if ($record.Contains('processStartTimeUtc')) { [string]$record['processStartTimeUtc'] } else { '' }
                $executable = if ($record.Contains('executable')) { [string]$record['executable'] } else { '' }
                if ([string]::IsNullOrWhiteSpace($startText) -or [string]::IsNullOrWhiteSpace($executable)) {
                    $reasons.Add("$bundle instance pid $pidValue has no process identity (processStartTimeUtc/executable)")
                } else {
                    try {
                        $actualStart = $process.StartTime.ToUniversalTime()
                        $recordedValue = $record['processStartTimeUtc']
                        # ConvertFrom-Json eagerly materialises ISO-8601 timestamps as
                        # DateTime. Converting that object back through ToString drops the
                        # Z suffix and would reinterpret the timestamp as local time.
                        $recordedStart = if ($recordedValue -is [datetime]) {
                            ([datetime]$recordedValue).ToUniversalTime()
                        } else {
                            [datetime]::Parse([string]$recordedValue, [System.Globalization.CultureInfo]::InvariantCulture,
                                [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                        }
                        $actualExecutable = [string]$process.Path
                        $identityMatches = ($actualStart.Ticks -eq $recordedStart.Ticks) -and
                            [string]::Equals($actualExecutable, $executable, [System.StringComparison]::OrdinalIgnoreCase)
                        if (-not $identityMatches) {
                            $identityMismatch = $true
                            $reasons.Add("$bundle instance pid $pidValue does not match the recorded process start time/executable (actual: $actualStart $actualExecutable; recorded: $recordedStart $executable)")
                        }
                    } catch {
                        $reasons.Add("$bundle instance pid $pidValue identity could not be read: $($_.Exception.Message)")
                    }
                }
            } else {
                $reasons.Add("$bundle instance pid $pidValue is not alive")
            }
            if ($identityMatches) { $null = $healthyBundles.Add([string]$bundle) }
            $instances.Add([pscustomobject]@{
                    bundle          = $bundle
                    instance        = $file.Name
                    pid             = $pidValue
                    port            = if ($record.Contains('port')) { $record['port'] } else { $null }
                    alive           = $alive
                    identityMatches = $identityMatches
                })
        }
    }
    # Stale instance files from an earlier sandboxed boot are expected; every required
    # bundle needs at least one live instance bound to the recorded process identity.
    $required = @($BundleNames | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    $ok = $required.Count -gt 0
    foreach ($bundle in $required) {
        if (-not $healthyBundles.Contains($bundle)) {
            $ok = $false
            if (-not @($reasons | Where-Object { $_.StartsWith($bundle, [System.StringComparison]::OrdinalIgnoreCase) }).Count) {
                $reasons.Add("$bundle has no live identity-bound instance")
            }
        }
    }
    $reasonCode = if ($ok) { $null } elseif ($identityMismatch -and -not $missingInstance) { 'DAEMON_IDENTITY_MISMATCH' } else { 'DAEMON_NOT_HEALTHY' }
    return [pscustomobject]@{
        schemaVersion = $script:SandboxSchemaVersion
        kind          = 'daemon-health'
        ok            = $ok
        reasonCode    = $reasonCode
        instances     = @($instances.ToArray())
        reason        = if ($ok) { $null } else { (@($reasons) -join '; ') }
    }
}

function Wait-AutoUpgradeSandboxDaemonHealth {
    param(
        [Parameter(Mandatory = $true)][string]$StateRoot,
        [AllowEmptyCollection()][string[]]$BundleNames = @(),
        [ValidateRange(0, 60000)][int]$TimeoutMs = 5000
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $health = $null
    do {
        $health = Get-AutoUpgradeSandboxDaemonHealth -StateRoot $StateRoot -BundleNames $BundleNames
        if ($health.ok) { return $health }
        Start-Sleep -Milliseconds 100
    } while ($watch.ElapsedMilliseconds -lt $TimeoutMs)
    return $health
}

Export-ModuleMember -Function @(
    'Get-AutoUpgradeDaemonBundleNames',
    'New-AutoUpgradeHostSandbox',
    'Get-AutoUpgradeExternalStateSnapshot',
    'Compare-AutoUpgradeExternalState',
    'Get-AutoUpgradeExternalDaemonStateRoots',
    'Test-AutoUpgradeProfileDaemonBundles',
    'Get-AutoUpgradeSandboxDaemonHealth',
    'Wait-AutoUpgradeSandboxDaemonHealth'
)
