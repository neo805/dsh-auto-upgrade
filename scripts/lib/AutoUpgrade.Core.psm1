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

# Single source of truth for live profile manifests. Snapshot and transaction
# fingerprints must use the same list, or two records can describe different states.
$script:ManifestFileNames = @(
    'package.json'
    'cordis.patch.yml'
    'cordis.yml'
    'pnpm-workspace.yaml'
    'pnpm-lock.yaml'
    'settings.yaml'
    'compatibility.json'
)

# Post-activation ownership deliberately excludes files the host may rewrite during
# a normal boot/postcheck. Full manifest-v1 remains the pre-promotion stale guard.
$script:OwnershipFileNames = @(
    'package.json'
    'cordis.patch.yml'
    'cordis.yml'
    'pnpm-workspace.yaml'
    'pnpm-lock.yaml'
)

# Every path, credential, query, assignment and URL-userinfo rule below needs at least
# one of these characters; Bearer is the only alphabetical trigger. A string containing
# none of them cannot change under redaction, so it can bypass the regex pipeline.
$script:RedactionSignalChars = [char[]]@('\', '/', '?', ':', '=', '&', '@')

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
    if ($Value -is [decimal]) {
        # Never round-trip decimal through double: it loses precision above 2^53 and turns
        # a JSON number into an approximate/exponential spelling.
        return $Value.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [double] -or $Value -is [single]) {
        if ([double]::IsNaN($Value) -or [double]::IsInfinity($Value)) {
            throw 'canonical JSON cannot encode a non-finite number'
        }
        return ([double]$Value).ToString('R', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [sbyte] -or $Value -is [byte] -or $Value -is [int16] -or $Value -is [uint16] -or
        $Value -is [int] -or $Value -is [uint32] -or $Value -is [long] -or $Value -is [uint64] -or
        $Value -is [System.Numerics.BigInteger]) {
        return $Value.ToString([System.Globalization.CultureInfo]::InvariantCulture)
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
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash($stream)
    } finally {
        $sha.Dispose()
        $stream.Dispose()
    }
    return [System.Convert]::ToHexString($digest).ToLowerInvariant()
}

function Test-AutoUpgradeSensitiveKey {
    <# .SYNOPSIS True for credential-like object keys, including common camelCase names. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Name)
    $compact = ($Name.ToLowerInvariant() -replace '[-_\s]', '')
    if ($compact -match '^(?:token|apikey|secret|password|passwd|passphrase|cookie|authorization|credential|credentials)$') { return $true }
    if ($compact -match '^(?:access|refresh|id|auth|client|api|session|bearer|security|personalaccess|delegation|xsrf|csrf)?token$') { return $true }
    if ($compact -match '^(?:client|api|app|access|session|webhook|totp|otp|aws)?secret$') { return $true }
    if ($compact -match '^(?:db|user|admin|client)?password$') { return $true }
    if ($compact -match '^(?:set)?cookie$' -or $compact -eq 'proxyauthorization') { return $true }
    # Credential-bearing proxy/client headers: the compacted name does not end in a bare
    # "token"/"key" word, so the rules below would otherwise leave them readable.
    if ($compact -match '^(?:x)?apikey$') { return $true }
    if ($compact -match '^(?:x)?authtoken$') { return $true }
    # Key material is not a credential identifier: accessKeyId remains readable,
    # while privateKey/rsaPrivateKey/secretAccessKey are treated as secrets.
    if ($compact -match '^(?:[a-z0-9]+)?(?:private|secret|access|signing|encryption)key$') { return $true }
    if ($compact -match '^(?:aws|gcp)?secretaccesskey$') { return $true }
    return $false
}

function Test-AutoUpgradeJsonBoolean {
    <#
    .SYNOPSIS  True only for a real JSON boolean, never for its string or numeric spelling.
    .DESCRIPTION  Authorization flags are a schema contract. PowerShell truthiness would treat
                  the string 'false' and the number 1 as true, so callers must type-check first.
    #>
    param([AllowNull()]$Value)
    return ($Value -is [bool])
}

function ConvertFrom-AutoUpgradeJsonQuotedKey {
    <#
    .SYNOPSIS  Decode one JSON string token so escaped key spellings share the sensitive-key rule.
    .DESCRIPTION  The token already came from a quoted-key regex; wrapping it in JSON quotes is a
                  safe decode of escapes. Malformed tokens fall back to their raw spelling.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$RawKey)
    try {
        $decoded = ConvertFrom-Json -InputObject ('"' + $RawKey + '"') -ErrorAction Stop
        if ($decoded -is [string]) { return $decoded }
    } catch {
        # The container/scalar callers still apply the raw key to the shared decision.
    }
    return $RawKey
}

function Hide-AutoUpgradeJsonContainerSecrets {
    <#
    .SYNOPSIS  Conservatively mask a container value that follows a sensitive JSON key.
    .DESCRIPTION  A raw error string may embed JSON that was never deserialized. A balanced
                  regex cannot safely express an object/array value, so this scanner tracks
                  quoted strings and nesting and replaces the whole container. An unbalanced
                  container is masked to the end of the text: under-redaction is the only
                  failure mode that can leak a credential.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $builder = [System.Text.StringBuilder]::new($Text.Length)
    $cursor = 0
    foreach ($match in [regex]::Matches($Text, '"(?<key>(?:[^"\\]|\\.)*)"\s*:\s*')) {
        if ($match.Index -lt $cursor) { continue }
        $rawKey = $match.Groups['key'].Value
        $key = ConvertFrom-AutoUpgradeJsonQuotedKey -RawKey $rawKey
        if (-not (Test-AutoUpgradeSensitiveKey -Name $key)) { continue }
        $start = $match.Index + $match.Length
        if ($start -ge $Text.Length) { continue }
        $open = $Text[$start]
        if ($open -ne '{' -and $open -ne '[') { continue }
        $close = if ($open -eq '{') { '}' } else { ']' }
        $depth = 0
        $inString = $false
        $escaped = $false
        $end = -1
        for ($i = $start; $i -lt $Text.Length; $i++) {
            $ch = $Text[$i]
            if ($inString) {
                if ($escaped) { $escaped = $false }
                elseif ($ch -eq '\') { $escaped = $true }
                elseif ($ch -eq '"') { $inString = $false }
                continue
            }
            if ($ch -eq '"') { $inString = $true; continue }
            if ($ch -eq $open) {
                $depth++
            } elseif ($ch -eq $close) {
                $depth--
                if ($depth -eq 0) { $end = $i; break }
            }
        }
        $stop = if ($end -ge 0) { $end + 1 } else { $Text.Length }
        $null = $builder.Append($Text.Substring($cursor, $match.Index - $cursor))
        $null = $builder.Append('"' + $rawKey + '":"[REDACTED]"')
        $cursor = $stop
    }
    if ($cursor -eq 0) { return $Text }
    $null = $builder.Append($Text.Substring($cursor))
    return $builder.ToString()
}

function ConvertTo-AutoUpgradeSafeText {
    <#
    .SYNOPSIS  Redact machine paths and credential values before reports/logs are persisted.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [string]$DshHome
    )
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    if ($Text.IndexOfAny($script:RedactionSignalChars) -lt 0 -and
        $Text.IndexOf('Bearer', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
        return $Text
    }
    $safe = $Text

    # A complete JSON document is redacted structurally. Regexes cannot see a container
    # value: {"apiKey":{"value":"secret"}} keeps the sentinel because the scalar rule only
    # matches strings/numbers/booleans/null. Parse first, then fall back to the text rules.
    $trimmed = $Text.Trim()
    if ($trimmed.Length -gt 1 -and
        (($trimmed[0] -eq '{' -and $trimmed[$trimmed.Length - 1] -eq '}') -or
            ($trimmed[0] -eq '[' -and $trimmed[$trimmed.Length - 1] -eq ']'))) {
        try {
            $document = ConvertFrom-Json -InputObject $trimmed -AsHashtable -Depth 64 -ErrorAction Stop
            # Scalar JSON text already arrives here as a string; coercing null keeps the
            # projection total instead of returning a bare $null from a text helper.
            $projected = ConvertTo-AutoUpgradeSafeValue -Value $document -DshHome $DshHome
            if ($null -ne $projected) {
                return (ConvertTo-Json -InputObject $projected -Compress -Depth 64)
            }
        } catch {
            # Not a complete JSON document; the text pipeline below still applies.
        }
    }
    # Embedded JSON (an error string that wraps a payload) is masked conservatively.
    $safe = Hide-AutoUpgradeJsonContainerSecrets -Text $safe

    if (-not [string]::IsNullOrWhiteSpace($DshHome)) {
        $home = [System.IO.Path]::GetFullPath($DshHome).TrimEnd('\', '/')
        $safe = [regex]::Replace($safe, [regex]::Escape($home), '$DSH_HOME', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $safe = [regex]::Replace($safe, [regex]::Escape($home.Replace('\', '/')), '$DSH_HOME', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }

    # TEMP is normally below USERPROFILE. Project the more specific root first so a
    # temporary diagnostic keeps its $TEMP identity instead of degrading to $HOME.
    $tempRoot = [System.IO.Path]::GetTempPath().TrimEnd('\', '/')
    if (-not [string]::IsNullOrWhiteSpace($tempRoot)) {
        $safe = [regex]::Replace($safe, [regex]::Escape($tempRoot), '$TEMP', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $safe = [regex]::Replace($safe, [regex]::Escape($tempRoot.Replace('\', '/')), '$TEMP', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }

    $userHome = [Environment]::GetFolderPath('UserProfile')
    if (-not [string]::IsNullOrWhiteSpace($userHome)) {
        $safe = [regex]::Replace($safe, [regex]::Escape($userHome), '$HOME', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $safe = [regex]::Replace($safe, [regex]::Escape($userHome.Replace('\', '/')), '$HOME', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }
    # A username may contain spaces; stop at the next path separator and keep the suffix.
    $safe = [regex]::Replace($safe, '(?i)(?<![A-Za-z0-9_])[A-Z]:[\\/]+Users[\\/]+[^\\/"''\r\n]+(?=[\\/"'']|$)', '$HOME')
    $safe = [regex]::Replace($safe, '(?i)(?<![A-Za-z0-9_])/(?:Users|home)/[^/"''\r\n]+(?=/["'']|$|/)', '$HOME')
    # The no-space forms also cover a user directory at the end of the text.
    $safe = [regex]::Replace($safe, '(?i)(?<![A-Za-z0-9_])[A-Z]:[\\/]+Users[\\/]+[^\\/\s"'']+', '$HOME')
    $safe = [regex]::Replace($safe, '(?i)(?<![A-Za-z0-9_])/(?:Users|home)/[^/\s"'']+', '$HOME')

    $safe = [regex]::Replace($safe, '(?i)\b([a-z][a-z0-9+.-]*://)([^/\s@]+)@', '$1[REDACTED]@')
    # Structured and textual projections share one credential-key definition. JSON keys are
    # handled first so the assignment rule below cannot leave quoted fragments behind.
    $redactJsonValue = {
        param($match)
        $rawKey = $match.Groups['key'].Value
        $key = ConvertFrom-AutoUpgradeJsonQuotedKey -RawKey $rawKey
        if (Test-AutoUpgradeSensitiveKey -Name $key) {
            return '"' + $rawKey + '":"[REDACTED]"'
        }
        return $match.Value
    }
    # A raw error string often contains JSON that was never deserialized. Cover every
    # scalar JSON value (string/number/boolean/null), not only quoted strings. The quoted-key
    # grammar deliberately matches the container scanner so space/escape spellings cannot
    # depend on whether a complete JSON document happened to parse.
    $safe = [regex]::Replace(
        $safe,
        '(?i)"(?<key>(?:[^"\\]|\\.)*)"\s*:\s*(?:"(?:[^"\\]|\\.)*"|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null)',
        $redactJsonValue
    )
    $redactQueryValue = {
        param($match)
        $key = $match.Groups['key'].Value
        if (Test-AutoUpgradeSensitiveKey -Name $key) {
            return $key + '=[REDACTED]'
        }
        return $match.Value
    }
    $safe = [regex]::Replace($safe, '(?<=[?&])(?<key>[A-Za-z0-9_.-]+)=(?<value>[^&#\s]*)', $redactQueryValue)
    # Composite HTTP header values are one credential, not one whitespace-delimited word.
    # Mask the complete logical line before the generic assignment rule can stop at the
    # first token and leave the remainder (the second Cookie pair, a Bearer tail) readable.
    $redactHeaderValue = {
        param($match)
        return $match.Groups['key'].Value + $match.Groups['sep'].Value + '[REDACTED]'
    }
    $safe = [regex]::Replace(
        $safe,
        '(?im)(?<![\w-])(?<key>Authorization|Proxy-Authorization|Cookie|Set-Cookie)(?<sep>\s*:\s*)(?<value>[^\r\n]*)',
        $redactHeaderValue
    )
    $redactAssignmentValue = {
        param($match)
        $key = $match.Groups['key'].Value
        if (Test-AutoUpgradeSensitiveKey -Name $key) {
            return $key + $match.Groups['sep'].Value + '[REDACTED]'
        }
        return $match.Value
    }
    $safe = [regex]::Replace($safe, '(?<![\w"&?-])(?<key>[A-Za-z0-9_.-]+)(?<sep>\s*[:=]\s*)(?<value>(?!//)"(?:[^"\\]|\\.)*"|(?!//)''[^'']*''|(?!//)[^\s,;]+)', $redactAssignmentValue)
    $safe = [regex]::Replace($safe, '(?i)(Bearer\s+)[A-Za-z0-9._~+/\-=]+', '$1[REDACTED]')
    return $safe
}

function ConvertTo-AutoUpgradeSafeValue {
    <# .SYNOPSIS Recursively project a value through path/credential redaction. #>
    param([AllowNull()]$Value, [string]$DshHome)
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return (ConvertTo-AutoUpgradeSafeText -Text $Value -DshHome $DshHome) }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in $Value.Keys) {
            $name = [string]$key
            $copy[$name] = if (Test-AutoUpgradeSensitiveKey -Name $name) {
                '[REDACTED]'
            } else {
                ConvertTo-AutoUpgradeSafeValue -Value $Value[$key] -DshHome $DshHome
            }
        }
        return $copy
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $copy = [ordered]@{}
        foreach ($prop in $Value.PSObject.Properties) {
            $copy[$prop.Name] = if (Test-AutoUpgradeSensitiveKey -Name $prop.Name) {
                '[REDACTED]'
            } else {
                ConvertTo-AutoUpgradeSafeValue -Value $prop.Value -DshHome $DshHome
            }
        }
        return $copy
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-AutoUpgradeSafeValue -Value $item -DshHome $DshHome)) }
        return ,$items.ToArray()
    }
    return $Value
}

function Get-AutoUpgradeManifestFileNames {
    <# .SYNOPSIS Shared manifest allowlist used by snapshots and ownership fingerprints. #>
    return @($script:ManifestFileNames)
}

function Write-AutoUpgradeCliJson {
    <#
    .SYNOPSIS  Project and emit a CLI result without letting -OutputPath throw.
    .DESCRIPTION  stdout is always produced. An optional file failure is reported as
                  outputError and changes a zero exit code to 1; it never escapes to the
                  transaction catch block and never rewrites entry/transaction state.
    #>
    param(
        [Parameter(Mandatory = $true)]$Value,
        [string]$DshHome,
        [string]$OutputPath,
        [int]$Code = 0
    )
    $safe = ConvertTo-AutoUpgradeSafeValue -Value $Value -DshHome $DshHome
    if ($OutputPath) {
        try {
            Write-TextAtomic -Path $OutputPath -Text (((ConvertTo-Json -InputObject $safe -Compress -Depth 8)) + "`n")
        } catch {
            $outputError = ConvertTo-AutoUpgradeSafeText -Text $_.Exception.Message -DshHome $DshHome
            Remove-Item -LiteralPath "$OutputPath.tmp" -Force -ErrorAction SilentlyContinue
            $safe['outputError'] = $outputError
            if ($Code -eq 0) { $Code = 1 }
        }
    }
    $json = ConvertTo-Json -InputObject $safe -Compress -Depth 8
    return [pscustomobject]@{ Json = $json; Code = $Code; Value = $safe }
}

function New-ManifestFingerprintFromRecords {
    <#
    .SYNOPSIS  Build one fingerprint document from already-read manifest records.
    .DESCRIPTION  The record order is the caller's documented allowlist order. Changing it
                  would change manifest-v1/ownership-v1, so this helper deliberately does not
                  re-sort the names.
    #>
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Records,
        [Parameter(Mandatory = $true)][string[]]$Names,
        [Parameter(Mandatory = $true)][string]$Algorithm
    )
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $Names) {
        $record = $Records[$name]
        $entries.Add([ordered]@{
                path  = $name
                state = [string]$record.state
                size  = $record.size
                hash  = $record.hash
            })
    }
    $document = [ordered]@{
        algorithm = $Algorithm
        files     = @($entries)
    }
    return (Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $document) -Length 64)
}

function Get-ProfileIdentitySnapshot {
    <#
    .SYNOPSIS  Read the profile allowlist once and derive both identity fingerprints.
    .DESCRIPTION  manifest-v1 includes runtime settings while ownership-v1 excludes them, so a
                  split read could otherwise compare two different disk states. Missing files are
                  encoded explicitly; raw bytes are hashed without YAML/JSON normalisation.
    #>
    param([Parameter(Mandatory = $true)][string]$ProfilePath)

    if (-not (Test-Path -LiteralPath $ProfilePath -PathType Container)) {
        throw "fingerprint: profile directory not found: $ProfilePath"
    }
    $manifestNames = @(Get-AutoUpgradeManifestFileNames)
    $ownershipNames = @($script:OwnershipFileNames)
    $modelNames = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($manifestNames + $ownershipNames)) {
        if ($seen.Add($name)) { $modelNames.Add($name) }
    }
    $records = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $hashedFileCount = 0
    foreach ($name in $modelNames) {
        $path = Join-Path $ProfilePath $name
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $file = Get-Item -LiteralPath $path
            $records[$name] = [ordered]@{
                state = 'file'
                size  = [long]$file.Length
                hash  = Get-FileHashHex -Path $path
            }
            $hashedFileCount++
        } else {
            $records[$name] = [ordered]@{
                state = 'missing'
                size  = $null
                hash  = $null
            }
        }
    }
    return [pscustomobject]@{
        manifest        = (New-ManifestFingerprintFromRecords -Records $records -Names $manifestNames -Algorithm 'manifest-v1')
        ownership       = (New-ManifestFingerprintFromRecords -Records $records -Names $ownershipNames -Algorithm 'ownership-v1')
        hashedFileCount = $hashedFileCount
    }
}

function Get-ProfileManifestFingerprint {
    <#
    .SYNOPSIS  Manifest-v1 digest proving which live profile state a transaction owns.
    .DESCRIPTION  This is the strict pre-promotion guard: runtime config such as
                  settings.yaml participates, so any live rewrite requires a fresh Verify.
    #>
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    return (Get-ProfileIdentitySnapshot -ProfilePath $ProfilePath).manifest
}

function Get-ProfileOwnershipFingerprint {
    <#
    .SYNOPSIS  Ownership-v1 digest for post-activation Commit/Rollback decisions.
    .DESCRIPTION  Only install/control manifests participate. Host-written runtime state
                  (settings.yaml, compatibility.json) is evidence, not transaction identity.
    #>
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    return (Get-ProfileIdentitySnapshot -ProfilePath $ProfilePath).ownership
}

function Get-ProfileContentFingerprint {
    <#
    .SYNOPSIS  Digest the physical content of a staged profile, including node_modules.
    .DESCRIPTION  The candidate has not booted since its gates settled, so every byte under
                  its profile directory is part of the artifact that would be promoted.
                  Reparse points are recorded by target but never followed: pnpm junctions
                  stay representable without escaping the candidate root or hashing twice.
                  Runtime files are absent here by design; post-activation ownership still
                  uses the narrower ownership-v1 fingerprint.
    #>
    param([Parameter(Mandatory = $true)][string]$ProfilePath)

    if (-not (Test-Path -LiteralPath $ProfilePath -PathType Container)) {
        throw "content-fingerprint: profile directory not found: $ProfilePath"
    }
    $root = [System.IO.Path]::GetFullPath($ProfilePath).TrimEnd('\', '/')
    $records = [System.Collections.Generic.List[object]]::new()
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push($root)
    $fileCount = 0
    $linkCount = 0
    $totalBytes = [long]0

    while ($pending.Count -gt 0) {
        $dir = $pending.Pop()
        # Traversal order is irrelevant: the final ordinal path sort defines the document.
        # Sorting every directory first was redundant IO/allocation, not part of the hash.
        $entries = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop)
        foreach ($entry in $entries) {
            $relative = [System.IO.Path]::GetRelativePath($root, $entry.FullName).Replace('\', '/')
            $isReparse = (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            if ($isReparse) {
                $target = try { [string]$entry.LinkTarget } catch { $null }
                $records.Add([ordered]@{
                        path   = $relative
                        state  = if ($entry.PSIsContainer) { 'link-directory' } else { 'link-file' }
                        target = $target
                    })
                $linkCount++
                continue
            }
            if ($entry.PSIsContainer) {
                $pending.Push($entry.FullName)
                continue
            }
            $records.Add([ordered]@{
                    path  = $relative
                    state = 'file'
                    size  = [long]$entry.Length
                    hash  = Get-FileHashHex -Path $entry.FullName
                })
            $fileCount++
            $totalBytes += [long]$entry.Length
        }
    }

    $records.Sort([System.Comparison[object]] {
            param($left, $right)
            [System.StringComparer]::Ordinal.Compare([string]$left.path, [string]$right.path)
        })
    $document = [ordered]@{
        algorithm = 'candidate-content-v2'
        files     = @($records)
    }
    return [pscustomobject]@{
        algorithm = 'candidate-content-v2'
        hash      = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $document) -Length 64
        fileCount = $fileCount
        linkCount = $linkCount
        totalBytes = $totalBytes
    }
}

function Get-ProfileInstallGraphFingerprint {
    <#
    .SYNOPSIS  Stable install-graph digest for tool A/B scene A.
    .DESCRIPTION  candidate-content-v2 hashes every byte under a profile, including runtime
                  state the host rewrites on each turn (.effort-router/state.json, logs,
                  settings). A live scene bound to that digest goes stale between the plan and
                  the probe. Scene A must therefore bind to what the A/B comparison is actually
                  about: the declared dependency ranges, the resolved package versions and the
                  enabled bundle list. Runtime state is deliberately excluded.
    #>
    param([Parameter(Mandatory = $true)][string]$ProfilePath)

    if (-not (Test-Path -LiteralPath $ProfilePath -PathType Container)) {
        throw "install-graph: profile directory not found: $ProfilePath"
    }
    $root = [System.IO.Path]::GetFullPath($ProfilePath).TrimEnd('\', '/')
    $manifestPath = Join-Path $root 'package.json'
    $manifest = $null
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try { $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable } catch { $manifest = $null }
    }
    $declared = [System.Collections.Generic.SortedDictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($section in @('dependencies', 'devDependencies', 'optionalDependencies')) {
        if ($null -eq $manifest -or -not $manifest.ContainsKey($section) -or $null -eq $manifest[$section]) { continue }
        foreach ($name in @($manifest[$section].Keys)) {
            $declared[[string]$name] = [string]$manifest[$section][$name]
        }
    }
    $dependencies = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $declared.Keys) {
        $installedPath = Join-Path (Join-Path $root 'node_modules') $name
        $installed = 'missing'
        $installedManifest = Join-Path $installedPath 'package.json'
        if (Test-Path -LiteralPath $installedManifest -PathType Leaf) {
            try {
                $value = Get-Content -LiteralPath $installedManifest -Raw | ConvertFrom-Json -AsHashtable
                $installed = [string]$value['version']
            } catch { $installed = 'unreadable' }
        }
        $dependencies.Add([ordered]@{ name = $name; declared = $declared[$name]; installed = $installed })
    }
    $bundles = @()
    if ($null -ne $manifest -and $manifest.ContainsKey('dsh') -and $null -ne $manifest['dsh']) {
        $dshSection = $manifest['dsh']
        if ($dshSection.ContainsKey('profile') -and $null -ne $dshSection['profile'] -and $dshSection['profile'].ContainsKey('bundles')) {
            $bundles = @(@($dshSection['profile']['bundles']) | ForEach-Object { [string]$_ } | Sort-Object -CaseSensitive)
        }
    }
    $document = [ordered]@{
        algorithm    = 'install-graph-v1'
        dependencies = @($dependencies)
        bundles      = @($bundles)
    }
    return [pscustomobject]@{
        algorithm    = 'install-graph-v1'
        hash         = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $document) -Length 64
        dependencies = @($dependencies).Count
        bundles      = @($bundles).Count
    }
}

function Get-AutoUpgradeTargetKind {
    <#
    .SYNOPSIS  Normalize the closed transaction target kinds.
    .DESCRIPTION  Records written before target-aware artifacts omit the field; those are
                  profile transactions. Any other value is rejected instead of guessed.
    #>
    param([AllowNull()][string]$TargetKind)

    if ([string]::IsNullOrWhiteSpace($TargetKind)) { return 'profile' }
    $normalized = $TargetKind.ToLowerInvariant()
    if ($normalized -notin @('profile', 'core')) {
        throw "invalid transaction target kind '$TargetKind' (expected profile or core)"
    }
    return $normalized
}

function Test-AutoUpgradePostcheckMatrixRequired {
    <#
    .SYNOPSIS  Decide whether a standalone/live postcheck needs a pre-change tool matrix.
    .DESCRIPTION  A plugin swap compares a pre-change and a post-change host tool probe, so
    the postcheck cannot be produced without that matrix. A core boot gate is the evidence
    itself and a core target has no tool matrix by design. Demanding one rejected every
    promoted core after the rename and told the operator to Restore a core that had booted.
    #>
    param([Parameter(Mandatory = $true)]$Record)
    if ($null -eq $Record) { return $true }
    $field = {
        param($Object, $Name)
        if ($null -eq $Object) { return $null }
        if ($Object -is [System.Collections.IDictionary]) {
            if ($Object.Contains($Name)) { return $Object[$Name] }
            return $null
        }
        $property = $Object.PSObject.Properties[$Name]
        if ($null -ne $property) { return $property.Value }
        return $null
    }
    $kind = [string](& $field $Record 'targetKind')
    $target = & $field $Record 'target'
    $targetKind = [string](& $field $target 'kind')
    # Either signal saying core is enough: a record copied from the profile schema can still
    # describe a core target, and demanding a matrix there costs the operator a rollback.
    return (-not (($kind -ceq 'core') -or ($targetKind -ceq 'core')))
}
function Test-AutoUpgradeToolAbV2Required {
    <#
    .SYNOPSIS  Decide whether a transaction must mint tool-ab-v2 evidence.
    .DESCRIPTION  A core transaction always needs v2. A plugin upgrade is a profile
                  transaction whose target names the plugin (production writes target.plugin;
                  the older target.kind/name shape is still honoured). Targetless profile
                  transactions keep their historical suite so pre-N10 receipts stay readable.
    #>
    param(
        [AllowNull()][string]$TargetKind,
        [AllowNull()]$Target
    )
    if ((Get-AutoUpgradeTargetKind -TargetKind $TargetKind) -ceq 'core') { return $true }
    if ($null -eq $Target) { return $false }
    $kindValue = if ($Target -is [System.Collections.IDictionary]) {
        [string]$Target['kind']
    } elseif ($Target.PSObject.Properties['kind']) { [string]$Target.kind } else { '' }
    if ($kindValue -ceq 'plugin') { return $true }
    foreach ($field in @('plugin', 'name')) {
        $value = if ($Target -is [System.Collections.IDictionary]) {
            [string]$Target[$field]
        } elseif ($Target.PSObject.Properties[$field]) { [string]$Target.$field } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $true }
    }
    return $false
}

function Get-CoreArtifactIdentitySnapshot {
    <#
    .SYNOPSIS  Cheap identity vectors for a DSH packageRoot.
    .DESCRIPTION  A core runtime holds tens of thousands of files. Manifest and ownership
                  use only the version declaration, the entry point and the dependency lock,
                  so identity checks do not walk the full tree. Candidate content is still
                  frozen separately by Get-ProfileContentFingerprint.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "fingerprint: core package root not found: $Path"
    }
    $packageJson = Join-Path $Path 'package.json'
    if (-not (Test-Path -LiteralPath $packageJson -PathType Leaf)) {
        throw "fingerprint: core package root has no package.json: $Path"
    }
    $manifestNames = @('package.json')
    $ownershipNames = @('package.json', 'lib/bin.js', 'node_modules/.package-lock.json')
    $records = [ordered]@{}
    $hashedFileCount = 0
    foreach ($name in $ownershipNames) {
        $filePath = Join-Path $Path ($name.Replace('/', '\'))
        if (Test-Path -LiteralPath $filePath -PathType Leaf) {
            $file = Get-Item -LiteralPath $filePath
            $records[$name] = [ordered]@{
                state = 'file'
                size  = [long]$file.Length
                hash  = Get-FileHashHex -Path $filePath
            }
            $hashedFileCount++
        } else {
            $records[$name] = [ordered]@{
                state = 'missing'
                size  = $null
                hash  = $null
            }
        }
    }
    $manifestDocument = [ordered]@{
        algorithm = 'core-package-v1'
        files     = @($records['package.json'])
    }
    $ownershipDocument = [ordered]@{
        algorithm = 'core-ownership-v1'
        files     = @($ownershipNames | ForEach-Object { $records[$_] })
    }
    return [pscustomobject]@{
        manifest        = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $manifestDocument) -Length 64
        ownership       = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $ownershipDocument) -Length 64
        hashedFileCount = $hashedFileCount
    }
}

function Get-AutoUpgradeArtifactIdentitySnapshot {
    <#
    .SYNOPSIS  Target-aware manifest/ownership snapshot for a profile or core packageRoot.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowNull()][string]$TargetKind
    )
    switch (Get-AutoUpgradeTargetKind -TargetKind $TargetKind) {
        'profile' { return Get-ProfileIdentitySnapshot -ProfilePath $Path }
        'core' { return Get-CoreArtifactIdentitySnapshot -Path $Path }
    }
}

function Assert-AutoUpgradeProfileName {
    <#
    .SYNOPSIS  Reject names that could escape a profile root or produce invalid artifact paths.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Profile)

    if ([string]::IsNullOrWhiteSpace($Profile)) { throw 'invalid profile name: empty' }
    if ($Profile -ne $Profile.Trim()) { throw "invalid profile name: surrounding whitespace" }
    if ($Profile -in @('.', '..')) { throw "invalid profile name: '$Profile'" }
    if ($Profile -match '[\\/]') { throw "invalid profile name: path separator in '$Profile'" }
    if ([System.IO.Path]::IsPathRooted($Profile)) { throw "invalid profile name: rooted path '$Profile'" }
    foreach ($char in [System.IO.Path]::GetInvalidFileNameChars()) {
        if ($Profile.IndexOf($char) -ge 0) { throw "invalid profile name: invalid filename character in '$Profile'" }
    }
    return $Profile
}

function Split-AutoUpgradeYamlComment {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Line)

    $quote = [char]0
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $char = $Line[$i]
        if ($quote -eq [char]0) {
            if ($char -eq "'" -or $char -eq '"') { $quote = $char; continue }
            if ($char -eq '#' -and ($i -eq 0 -or [char]::IsWhiteSpace($Line[$i - 1]))) {
                return $Line.Substring(0, $i)
            }
            continue
        }
        if ($quote -eq '"' -and $char -eq '\') { $i++; continue }
        if ($char -eq $quote) {
            if ($quote -eq "'" -and $i + 1 -lt $Line.Length -and $Line[$i + 1] -eq "'") { $i++; continue }
            $quote = [char]0
        }
    }
    return $Line
}

function Split-AutoUpgradeYamlInlineList {
    param([Parameter(Mandatory = $true)][string]$Text)

    $inner = $Text.Substring(1, $Text.Length - 2)
    $parts = [System.Collections.Generic.List[string]]::new()
    $start = 0
    $quote = [char]0
    $depth = 0
    for ($i = 0; $i -lt $inner.Length; $i++) {
        $char = $inner[$i]
        if ($quote -eq [char]0) {
            if ($char -eq "'" -or $char -eq '"') { $quote = $char; continue }
            if ($char -eq '[') { $depth++; continue }
            if ($char -eq ']') { $depth--; if ($depth -lt 0) { throw 'unbalanced inline list' }; continue }
            if ($char -eq ',' -and $depth -eq 0) {
                $parts.Add($inner.Substring($start, $i - $start).Trim())
                $start = $i + 1
            }
            continue
        }
        if ($quote -eq '"' -and $char -eq '\') { $i++; continue }
        if ($char -eq $quote) {
            if ($quote -eq "'" -and $i + 1 -lt $inner.Length -and $inner[$i + 1] -eq "'") { $i++; continue }
            $quote = [char]0
        }
    }
    if ($quote -ne [char]0 -or $depth -ne 0) { throw 'unterminated quote or inline list' }
    $tail = $inner.Substring($start).Trim()
    if ($tail.Length -gt 0) { $parts.Add($tail) } elseif ($parts.Count -eq 0) { return @() }
    return ,@($parts | ForEach-Object { ConvertFrom-AutoUpgradeYamlScalar -Text $_ })
}

function ConvertFrom-AutoUpgradeYamlScalar {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $value = $Text.Trim()
    if ($value.Length -eq 0) { return $null }
    if ($value[0] -in @('&', '*', '!', '|', '>', '{')) {
        throw "unsupported YAML scalar '$value'"
    }
    if ($value -eq '[]') { return @() }
    if ($value.StartsWith('[')) {
        if (-not $value.EndsWith(']')) { throw "unterminated inline list '$value'" }
        return @(Split-AutoUpgradeYamlInlineList -Text $value)
    }
    if ($value.StartsWith("'")) {
        if ($value.Length -lt 2 -or -not $value.EndsWith("'")) { throw "unterminated single-quoted scalar" }
        return $value.Substring(1, $value.Length - 2).Replace("''", "'")
    }
    if ($value.StartsWith('"')) {
        if ($value.Length -lt 2 -or -not $value.EndsWith('"')) { throw 'unterminated double-quoted scalar' }
        try { return [string](ConvertFrom-Json -InputObject $value) }
        catch { throw "invalid double-quoted YAML scalar: $($_.Exception.Message)" }
    }
    if ($value -match '^(?i:true)$') { return $true }
    if ($value -match '^(?i:false)$') { return $false }
    if ($value -match '^(?i:null|~)$') { return $null }
    if ($value -match '^[+-]?[0-9]+$') {
        $number = 0L
        if ([long]::TryParse($value, [ref]$number)) { return $number }
    }
    if ($value -match '^[+-]?[0-9]+\.[0-9]+$') {
        $number = 0.0
        if ([double]::TryParse($value, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
            return $number
        }
    }
    return $value
}

function Read-AutoUpgradeYamlMap {
    param(
        [Parameter(Mandatory = $true)][object[]]$Tokens,
        [Parameter(Mandatory = $true)][ref]$Index,
        [Parameter(Mandatory = $true)][int]$Indent
    )

    $map = [ordered]@{}
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    while ($Index.Value -lt $Tokens.Count) {
        $token = $Tokens[$Index.Value]
        if ($token.Indent -lt $Indent) { break }
        if ($token.Indent -gt $Indent) { throw "policy.yml: unexpected indentation at line $($token.Line)" }
        if ($token.Text -eq '-' -or $token.Text.StartsWith('- ')) {
            throw "policy.yml: sequence item is not valid in a mapping at line $($token.Line)"
        }
        $match = [regex]::Match($token.Text, '^([^:]+):(?:[ ]+(.*))?$')
        if (-not $match.Success) { throw "policy.yml: expected 'key: value' at line $($token.Line)" }
        $key = $match.Groups[1].Value.Trim()
        if ($key.Length -eq 0 -or $key.StartsWith('"') -or $key.StartsWith("'")) {
            throw "policy.yml: unsupported mapping key at line $($token.Line)"
        }
        if (-not $seen.Add($key)) { throw "policy.yml: duplicate key '$key' at line $($token.Line)" }
        $rest = $match.Groups[2].Value
        if ($match.Groups[2].Success -and $rest.Trim().Length -gt 0) {
            $map[$key] = ConvertFrom-AutoUpgradeYamlScalar -Text $rest
            $Index.Value++
            if ($Index.Value -lt $Tokens.Count -and $Tokens[$Index.Value].Indent -gt $Indent) {
                throw "policy.yml: unexpected indentation after '$key' at line $($Tokens[$Index.Value].Line)"
            }
            continue
        }
        $Index.Value++
        if ($Index.Value -lt $Tokens.Count -and $Tokens[$Index.Value].Indent -gt $Indent) {
            $childIndent = $Tokens[$Index.Value].Indent
            $map[$key] = Read-AutoUpgradeYamlBlock -Tokens $Tokens -Index $Index -Indent $childIndent
        } else {
            $map[$key] = $null
        }
    }
    return $map
}

function Read-AutoUpgradeYamlSequence {
    param(
        [Parameter(Mandatory = $true)][object[]]$Tokens,
        [Parameter(Mandatory = $true)][ref]$Index,
        [Parameter(Mandatory = $true)][int]$Indent
    )

    $list = [System.Collections.Generic.List[object]]::new()
    while ($Index.Value -lt $Tokens.Count) {
        $token = $Tokens[$Index.Value]
        if ($token.Indent -lt $Indent) { break }
        if ($token.Indent -gt $Indent) { throw "policy.yml: unexpected indentation at line $($token.Line)" }
        if ($token.Text -ne '-' -and -not $token.Text.StartsWith('- ')) { break }
        $rest = if ($token.Text -eq '-') { '' } else { $token.Text.Substring(2).Trim() }
        $Index.Value++
        if ($rest.Length -eq 0) {
            if ($Index.Value -lt $Tokens.Count -and $Tokens[$Index.Value].Indent -gt $Indent) {
                $list.Add((Read-AutoUpgradeYamlBlock -Tokens $Tokens -Index $Index -Indent $Tokens[$Index.Value].Indent))
            } else {
                $list.Add($null)
            }
            continue
        }
        $pair = [regex]::Match($rest, '^([^:\s][^:]*):(?:[ ]+(.*))?$')
        if (-not $pair.Success -or $rest.StartsWith('[')) {
            $list.Add((ConvertFrom-AutoUpgradeYamlScalar -Text $rest))
            if ($Index.Value -lt $Tokens.Count -and $Tokens[$Index.Value].Indent -gt $Indent) {
                throw "policy.yml: unexpected indentation after sequence item at line $($Tokens[$Index.Value].Line)"
            }
            continue
        }
        $item = [ordered]@{}
        $key = $pair.Groups[1].Value.Trim()
        $itemRest = $pair.Groups[2].Value
        if ($pair.Groups[2].Success -and $itemRest.Trim().Length -gt 0) {
            $item[$key] = ConvertFrom-AutoUpgradeYamlScalar -Text $itemRest
        } else {
            if ($Index.Value -lt $Tokens.Count -and $Tokens[$Index.Value].Indent -gt $Indent + 2) {
                $item[$key] = Read-AutoUpgradeYamlBlock -Tokens $Tokens -Index $Index -Indent $Tokens[$Index.Value].Indent
            } else {
                $item[$key] = $null
            }
        }
        if ($Index.Value -lt $Tokens.Count -and $Tokens[$Index.Value].Indent -eq $Indent + 2) {
            $extra = Read-AutoUpgradeYamlMap -Tokens $Tokens -Index $Index -Indent ($Indent + 2)
            foreach ($entry in $extra.GetEnumerator()) {
                if ($item.Contains($entry.Key)) { throw "policy.yml: duplicate key '$($entry.Key)' in sequence item" }
                $item[$entry.Key] = $entry.Value
            }
        }
        $list.Add($item)
    }
    return ,$list.ToArray()
}

function Read-AutoUpgradeYamlBlock {
    param(
        [Parameter(Mandatory = $true)][object[]]$Tokens,
        [Parameter(Mandatory = $true)][ref]$Index,
        [Parameter(Mandatory = $true)][int]$Indent
    )

    $first = $Tokens[$Index.Value]
    if ($first.Indent -ne $Indent) { throw "policy.yml: inconsistent indentation at line $($first.Line)" }
    if ($first.Text -eq '-' -or $first.Text.StartsWith('- ')) {
        return Read-AutoUpgradeYamlSequence -Tokens $Tokens -Index $Index -Indent $Indent
    }
    return Read-AutoUpgradeYamlMap -Tokens $Tokens -Index $Index -Indent $Indent
}

function ConvertFrom-AutoUpgradePolicyYaml {
    <#
    .SYNOPSIS  Parse the policy.yml subset used by auto-upgrade with fail-closed validation.
    .DESCRIPTION  This is deliberately not a general YAML implementation. It supports the
                  mapping/sequence/string/number/boolean/null forms in the documented policy
                  schema. Unsupported constructs fail instead of being silently ignored.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $tokens = [System.Collections.Generic.List[object]]::new()
    $lineNumber = 0
    foreach ($line in ($Text -split "\r?\n")) {
        $lineNumber++
        if ($line -match '^\s*\t') { throw "policy.yml: tab indentation is not supported at line $lineNumber" }
        $clean = (Split-AutoUpgradeYamlComment -Line $line).TrimEnd()
        if ([string]::IsNullOrWhiteSpace($clean)) { continue }
        $indentMatch = [regex]::Match($clean, '^( *)(.*)$')
        $content = $indentMatch.Groups[2].Value
        if ($content -in @('---', '...')) { throw "policy.yml: document markers are not supported at line $lineNumber" }
        $tokens.Add([pscustomobject]@{ Indent = $indentMatch.Groups[1].Length; Text = $content; Line = $lineNumber })
    }
    if ($tokens.Count -eq 0) { throw 'policy.yml: empty policy document' }
    if ($tokens[0].Indent -ne 0) { throw "policy.yml: root mapping must start at column zero (line $($tokens[0].Line))" }
    $index = 0
    $parsed = Read-AutoUpgradeYamlBlock -Tokens $tokens.ToArray() -Index ([ref]$index) -Indent 0
    if ($index -ne $tokens.Count) { throw "policy.yml: unexpected content at line $($tokens[$index].Line)" }
    if ($parsed -isnot [System.Collections.IDictionary]) { throw 'policy.yml: root value must be a mapping' }
    return $parsed
}

function Assert-AutoUpgradePolicyKeys {
    param([Parameter(Mandatory = $true)]$Map, [Parameter(Mandatory = $true)][string]$Context, [string[]]$Allowed = @())
    foreach ($key in @($Map.Keys)) {
        if ($Allowed -notcontains [string]$key) {
            throw "policy.yml: unknown $Context field '$key'"
        }
    }
}

function Get-AutoUpgradePolicySection {
    param([Parameter(Mandatory = $true)]$Map, [Parameter(Mandatory = $true)][string]$Name, [string[]]$Allowed = @())
    if (-not $Map.Contains($Name)) { return [ordered]@{} }
    $section = $Map[$Name]
    if ($section -isnot [System.Collections.IDictionary]) {
        throw "auto-upgrade policy: $Name must be a mapping"
    }
    Assert-AutoUpgradePolicyKeys -Map $section -Context $Name -Allowed $Allowed
    return $section
}

function Get-AutoUpgradePolicyValue {
    param([Parameter(Mandatory = $true)]$Map, [Parameter(Mandatory = $true)][string]$Name, $Default)
    if ($Map.Contains($Name)) { return $Map[$Name] }
    return $Default
}

function ConvertTo-AutoUpgradePolicyInt {
    param($Value, [Parameter(Mandatory = $true)][string]$Name, [int]$Minimum, [int]$Maximum)
    if ($Value -isnot [long] -and $Value -isnot [int]) {
        throw "auto-upgrade policy: $Name must be an integer in $Minimum..$Maximum"
    }
    $number = [int]$Value
    if ($number -lt $Minimum -or $number -gt $Maximum) {
        throw "auto-upgrade policy: $Name must be in $Minimum..$Maximum (got $number)"
    }
    return $number
}

function ConvertTo-AutoUpgradePolicyStringArray {
    param($Value, [Parameter(Mandatory = $true)][string]$Name)
    $result = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Value) { return @() }
    if ($Value -isnot [System.Collections.IList]) {
        throw "auto-upgrade policy: $Name must be an array of scalar values"
    }
    foreach ($item in @($Value)) {
        if ($null -eq $item -or $item -is [System.Collections.IDictionary] -or $item -is [System.Collections.IList]) {
            throw "auto-upgrade policy: $Name must contain scalar values"
        }
        $text = [string]$item
        if ([string]::IsNullOrWhiteSpace($text)) { throw "auto-upgrade policy: $Name contains an empty value" }
        if (-not $result.Contains($text)) { $result.Add($text) }
    }
    return @($result)
}

function Assert-AutoUpgradePolicyCron {
    param([AllowNull()]$Value, [Parameter(Mandatory = $true)][string]$Name)
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [System.Collections.IList] -or $null -eq $Value) {
        throw "auto-upgrade policy: schedule.$Name must be a five-field cron expression"
    }
    $fields = @(([string]$Value).Trim() -split '\s+')
    if ($fields.Count -ne 5) { throw "auto-upgrade policy: schedule.$Name must be a five-field cron expression" }
    $ranges = @(
        @{ Minimum = 0; Maximum = 59 },
        @{ Minimum = 0; Maximum = 23 },
        @{ Minimum = 1; Maximum = 31 },
        @{ Minimum = 1; Maximum = 12 },
        @{ Minimum = 0; Maximum = 7 }
    )
    for ($i = 0; $i -lt 5; $i++) {
        $minimum = [int]$ranges[$i].Minimum
        $maximum = [int]$ranges[$i].Maximum
        foreach ($part in ($fields[$i] -split ',')) {
            if ($part -ceq '*') { continue }
            if ($part -match '^\*/(\d+)$') {
                $step = [int]$Matches[1]
                if ($step -lt 1) { throw "auto-upgrade policy: schedule.$Name has an invalid cron step '$part'" }
                continue
            }
            if ($part -match '^(\d+)-(\d+)(?:/(\d+))?$') {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                if ($start -lt $minimum -or $end -gt $maximum -or $start -gt $end) {
                    throw "auto-upgrade policy: schedule.$Name has an out-of-range cron range '$part'"
                }
                if ($Matches[3] -and [int]$Matches[3] -lt 1) {
                    throw "auto-upgrade policy: schedule.$Name has an invalid cron step '$part'"
                }
                continue
            }
            if ($part -match '^\d+$') {
                $number = [int]$part
                if ($number -lt $minimum -or $number -gt $maximum) {
                    throw "auto-upgrade policy: schedule.$Name has an out-of-range cron value '$part'"
                }
                continue
            }
            throw "auto-upgrade policy: schedule.$Name has an invalid cron field '$($fields[$i])'"
        }
    }
}

function Get-AutoUpgradePolicyFromText {
    <#
    .SYNOPSIS  Parse and normalize one policy.yml document for execution or a draft preview.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $parsed = ConvertFrom-AutoUpgradePolicyYaml -Text $Text
    Assert-AutoUpgradePolicyKeys -Map $parsed -Context 'root' -Allowed @(
        'schemaVersion', 'schedule', 'mode', 'scope', 'budget', 'coreImpact', 'rollout',
        'retention', 'pins', 'excludes', 'exemptions', 'knownUnknowns'
    )
    if ($parsed.Contains('schemaVersion')) {
        $rawSchema = $parsed['schemaVersion']
        if ($rawSchema -isnot [long] -and $rawSchema -isnot [int]) {
            throw 'auto-upgrade policy: schemaVersion must be the integer 1'
        }
        if ([long]$rawSchema -ne 1) { throw "auto-upgrade policy: unsupported schemaVersion '$rawSchema'" }
    }

    $schedule = Get-AutoUpgradePolicySection -Map $parsed -Name 'schedule' -Allowed @('lightCron', 'deepCron', 'timezone', 'dutySession')
    $lightCron = [string](Get-AutoUpgradePolicyValue -Map $schedule -Name 'lightCron' -Default '5 18 * * *')
    $deepCron = [string](Get-AutoUpgradePolicyValue -Map $schedule -Name 'deepCron' -Default '5 3 * * 1')
    $timezone = [string](Get-AutoUpgradePolicyValue -Map $schedule -Name 'timezone' -Default 'Asia/Shanghai')
    $dutySession = [string](Get-AutoUpgradePolicyValue -Map $schedule -Name 'dutySession' -Default 'dedicated')
    Assert-AutoUpgradePolicyCron -Value $lightCron -Name 'lightCron'
    Assert-AutoUpgradePolicyCron -Value $deepCron -Name 'deepCron'
    if ([string]::IsNullOrWhiteSpace($timezone)) { throw 'auto-upgrade policy: schedule.timezone must be an IANA time zone' }
    try { $null = [System.TimeZoneInfo]::FindSystemTimeZoneById($timezone) }
    catch { throw "auto-upgrade policy: schedule.timezone '$timezone' is not a known IANA time zone" }
    if ($dutySession -cne 'dedicated') { throw "auto-upgrade policy: schedule.dutySession must be 'dedicated' (got '$dutySession')" }

    $mode = Get-AutoUpgradePolicySection -Map $parsed -Name 'mode' -Allowed @('core', 'plugins', 'self', 'newInstall')
    $coreMode = [string](Get-AutoUpgradePolicyValue -Map $mode -Name 'core' -Default 'approve')
    $pluginMode = [string](Get-AutoUpgradePolicyValue -Map $mode -Name 'plugins' -Default 'auto')
    $selfMode = [string](Get-AutoUpgradePolicyValue -Map $mode -Name 'self' -Default 'auto')
    $newInstallMode = [string](Get-AutoUpgradePolicyValue -Map $mode -Name 'newInstall' -Default 'explicit')
    if ($coreMode -cne 'approve') { throw "auto-upgrade policy: mode.core must be 'approve' (core can never bypass approval)" }
    if ($pluginMode -notin @('auto', 'approve')) { throw "auto-upgrade policy: mode.plugins must be 'auto' or 'approve'" }
    if ($selfMode -notin @('auto', 'approve')) { throw "auto-upgrade policy: mode.self must be 'auto' or 'approve'" }
    if ($newInstallMode -cne 'explicit') { throw "auto-upgrade policy: mode.newInstall must be 'explicit'" }

    $scope = Get-AutoUpgradePolicySection -Map $parsed -Name 'scope' -Allowed @('core', 'plugins', 'self')
    foreach ($scopeName in @('core', 'plugins', 'self')) {
        if ($scope.Contains($scopeName) -and $scope[$scopeName] -isnot [bool]) {
            throw "auto-upgrade policy: scope.$scopeName must be a boolean"
        }
    }

    $budget = Get-AutoUpgradePolicySection -Map $parsed -Name 'budget' -Allowed @('candidateMinutes', 'webRealMachineMinutes', 'probeTimeoutSeconds')
    $candidateMinutes = ConvertTo-AutoUpgradePolicyInt -Value (Get-AutoUpgradePolicyValue -Map $budget -Name 'candidateMinutes' -Default 15) -Name 'budget.candidateMinutes' -Minimum 1 -Maximum 1440
    $webMinutes = ConvertTo-AutoUpgradePolicyInt -Value (Get-AutoUpgradePolicyValue -Map $budget -Name 'webRealMachineMinutes' -Default 60) -Name 'budget.webRealMachineMinutes' -Minimum 1 -Maximum 1440
    $probeSeconds = ConvertTo-AutoUpgradePolicyInt -Value (Get-AutoUpgradePolicyValue -Map $budget -Name 'probeTimeoutSeconds' -Default 60) -Name 'budget.probeTimeoutSeconds' -Minimum 1 -Maximum 3600

    $coreImpact = Get-AutoUpgradePolicySection -Map $parsed -Name 'coreImpact' -Allowed @('skipProfiles')
    $skipProfiles = [System.Collections.Generic.List[string]]::new()
    $rawSkip = @()
    if ($coreImpact.Contains('skipProfiles')) { $rawSkip = $coreImpact['skipProfiles'] }
    if ($null -ne $rawSkip -and $rawSkip -isnot [System.Collections.IList]) {
        throw 'auto-upgrade policy: coreImpact.skipProfiles must be an array of profile names'
    }
    foreach ($item in @($rawSkip)) {
        if ($item -is [System.Collections.IDictionary] -or $item -is [System.Collections.IList]) {
            throw 'auto-upgrade policy: coreImpact.skipProfiles must contain profile names'
        }
        $name = [string]$item
        $null = Assert-AutoUpgradeProfileName -Profile $name
        if (-not $skipProfiles.Contains($name)) { $skipProfiles.Add($name) }
    }

    $rollout = Get-AutoUpgradePolicySection -Map $parsed -Name 'rollout' -Allowed @('batchSize', 'heartbeatSeconds', 'recovery')
    $batchSize = ConvertTo-AutoUpgradePolicyInt -Value (Get-AutoUpgradePolicyValue -Map $rollout -Name 'batchSize' -Default 5) -Name 'rollout.batchSize' -Minimum 1 -Maximum 5
    $heartbeatSeconds = ConvertTo-AutoUpgradePolicyInt -Value (Get-AutoUpgradePolicyValue -Map $rollout -Name 'heartbeatSeconds' -Default 5) -Name 'rollout.heartbeatSeconds' -Minimum 1 -Maximum 3600
    $recovery = [string](Get-AutoUpgradePolicyValue -Map $rollout -Name 'recovery' -Default 'attention')
    if ($recovery -notmatch '^(?i:attention)$') {
        throw "auto-upgrade policy: rollout.recovery must be 'attention' (got '$recovery')"
    }

    $retention = Get-AutoUpgradePolicySection -Map $parsed -Name 'retention' -Allowed @('snapshots', 'reports')
    $snapshots = ConvertTo-AutoUpgradePolicyInt -Value (Get-AutoUpgradePolicyValue -Map $retention -Name 'snapshots' -Default 5) -Name 'retention.snapshots' -Minimum 0 -Maximum 10000
    $reports = ConvertTo-AutoUpgradePolicyInt -Value (Get-AutoUpgradePolicyValue -Map $retention -Name 'reports' -Default 30) -Name 'retention.reports' -Minimum 0 -Maximum 100000

    $rawPins = @()
    $rawExcludes = @()
    if ($parsed.Contains('pins')) { $rawPins = $parsed['pins'] }
    if ($parsed.Contains('excludes')) { $rawExcludes = $parsed['excludes'] }
    $pins = ConvertTo-AutoUpgradePolicyStringArray -Value $rawPins -Name 'pins'
    $excludes = ConvertTo-AutoUpgradePolicyStringArray -Value $rawExcludes -Name 'excludes'
    $exemptions = @()
    $knownUnknowns = @()
    foreach ($listName in @('exemptions', 'knownUnknowns')) {
        if ($parsed.Contains($listName)) {
            $rawList = $parsed[$listName]
            if ($null -ne $rawList -and $rawList -isnot [System.Collections.IList]) {
                throw "auto-upgrade policy: $listName must be an array"
            }
            if ($listName -eq 'exemptions') { $exemptions = @($rawList) } else { $knownUnknowns = @($rawList) }
        }
    }

    return [pscustomobject]@{
        schemaVersion = 1
        schedule      = [pscustomobject]@{
            lightCron   = $lightCron
            deepCron    = $deepCron
            timezone    = $timezone
            dutySession = $dutySession
        }
        mode          = [pscustomobject]@{
            core       = $coreMode
            plugins    = $pluginMode
            self       = $selfMode
            newInstall = $newInstallMode
        }
        scope         = [pscustomobject]@{
            core    = if ($scope.Contains('core')) { [bool]$scope['core'] } else { $true }
            plugins = if ($scope.Contains('plugins')) { [bool]$scope['plugins'] } else { $true }
            self    = if ($scope.Contains('self')) { [bool]$scope['self'] } else { $true }
        }
        budget        = [pscustomobject]@{
            candidateMinutes     = $candidateMinutes
            webRealMachineMinutes = $webMinutes
            probeTimeoutSeconds  = $probeSeconds
        }
        coreImpact    = [pscustomobject]@{ skipProfiles = @($skipProfiles) }
        rollout       = [pscustomobject]@{
            batchSize        = $batchSize
            heartbeatSeconds = $heartbeatSeconds
            recovery         = 'attention'
        }
        retention     = [pscustomobject]@{ snapshots = $snapshots; reports = $reports }
        pins          = @($pins)
        excludes      = @($excludes)
        exemptions    = @($exemptions)
        knownUnknowns = @($knownUnknowns)
    }
}

function Get-AutoUpgradeConfig {
    <#
    .SYNOPSIS  Read the optional auto-upgrade configuration without weakening defaults.
    .DESCRIPTION  `$DSH_HOME/auto-upgrade/policy.yml` is the only user configuration source.
                  A missing file means "no skips" and documented defaults. A legacy
                  `config.json` is rejected with a migration message; malformed YAML, an
                  unsupported schema version, or an invalid profile fails closed.
    #>
    param([Parameter(Mandatory = $true)][string]$DshHome)

    $autoRoot = Join-Path $DshHome 'auto-upgrade'
    $path = [System.IO.Path]::GetFullPath((Join-Path $autoRoot 'policy.yml'))
    $legacyPath = Join-Path $autoRoot 'config.json'
    if (Test-Path -LiteralPath $legacyPath -PathType Leaf) {
        throw "auto-upgrade policy: legacy config.json is not a configuration source; migrate its values to policy.yml and remove config.json"
    }

    $exists = Test-Path -LiteralPath $path -PathType Leaf
    if ($exists) {
        $text = Get-Content -LiteralPath $path -Raw
        try {
            $normalized = Get-AutoUpgradePolicyFromText -Text $text
        } catch {
            throw "auto-upgrade policy: invalid policy.yml at '$path': $($_.Exception.Message)"
        }
    } else {
        $normalized = Get-AutoUpgradePolicyFromText -Text @'
schemaVersion: 1
'@
    }

    return [pscustomobject]@{
        schemaVersion  = 1
        path           = $path
        exists         = [bool]$exists
        schedule       = $normalized.schedule
        mode           = $normalized.mode
        scope          = $normalized.scope
        budget         = $normalized.budget
        coreImpact     = $normalized.coreImpact
        rollout        = $normalized.rollout
        retention      = $normalized.retention
        pins           = @($normalized.pins)
        excludes       = @($normalized.excludes)
        exemptions     = @($normalized.exemptions)
        knownUnknowns  = @($normalized.knownUnknowns)
    }
}

function Get-AutoUpgradeCoreImpactProfiles {
    <#
    .SYNOPSIS  Select the profiles that share the global npm core a core switch would replace.
    .DESCRIPTION  Every profile below `$DSH_HOME/profiles` participates by default, except
                  the already-tested target and Desktop (which owns a separate Electron
                  runtime). `coreImpact.skipProfiles` in config.json is the explicit,
                  auditable escape hatch for rarely used profiles. A directory without a
                  parseable package.json is not a profile and is ignored.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TargetProfile,
        [string[]]$SkipProfiles = @()
    )

    $null = Assert-AutoUpgradeProfileName -Profile $TargetProfile
    $skipSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($skip in @($SkipProfiles)) {
        $name = [string]$skip
        $null = Assert-AutoUpgradeProfileName -Profile $name
        $null = $skipSet.Add($name)
    }

    $profilesRoot = Join-Path $DshHome 'profiles'
    $profiles = [System.Collections.Generic.List[object]]::new()
    $excluded = [System.Collections.Generic.List[object]]::new()
    if (Test-Path -LiteralPath $profilesRoot -PathType Container) {
        foreach ($dir in @(Get-ChildItem -LiteralPath $profilesRoot -Directory -Force | Sort-Object Name)) {
            $name = [string]$dir.Name
            if ($name -ieq 'node_modules') { continue }
            if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'package.json') -PathType Leaf)) { continue }
            if ($name -ieq $TargetProfile) {
                $excluded.Add([pscustomobject]@{ name = $name; reason = 'target-profile-already-tested' })
                continue
            }
            if ($name -ieq 'desktop') {
                $excluded.Add([pscustomobject]@{ name = $name; reason = 'desktop-managed-exclusively-by-electron' })
                continue
            }
            if ($skipSet.Contains($name)) {
                $excluded.Add([pscustomobject]@{ name = $name; reason = 'skipped-by-config' })
                continue
            }
            try {
                $manifest = Get-Content -LiteralPath (Join-Path $dir.FullName 'package.json') -Raw | ConvertFrom-Json -AsHashtable
            } catch {
                $excluded.Add([pscustomobject]@{ name = $name; reason = 'unreadable-package-json' })
                continue
            }
            $bundles = @()
            if ($manifest -is [hashtable] -and $manifest.ContainsKey('dsh') -and $manifest['dsh'] -is [hashtable] -and
                $manifest['dsh'].ContainsKey('profile') -and $manifest['dsh']['profile'] -is [hashtable] -and
                $manifest['dsh']['profile'].ContainsKey('bundles')) {
                $bundles = @($manifest['dsh']['profile']['bundles'])
            }
            if ($bundles.Count -eq 0) {
                $excluded.Add([pscustomobject]@{ name = $name; reason = 'no-declared-profile-bundles' })
                continue
            }
            $profiles.Add([pscustomobject]@{
                    name        = $name
                    path        = $dir.FullName
                    bundles     = $bundles
                    bundleCount = $bundles.Count
                })
        }
    }

    return [pscustomobject]@{
        schemaVersion = 1
        targetProfile = $TargetProfile
        skipProfiles  = @($skipSet)
        profiles      = @($profiles)
        excluded      = @($excluded)
    }
}

function Get-AutoUpgradeCoreImpactRuntime {
    <#
    .SYNOPSIS  Classify how far an impact profile can be exercised without a model call.
    .DESCRIPTION  A profile that declares dsh-web-app has a real HTTP server and can be
                  booted with the normal BootGate. A headless-only profile has no server;
                  its merged config can still be loaded and parsed, but there is no web URL
                  to probe. Label that profile `config-only` rather than inventing a failed
                  web boot or silently claiming runtime health.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles
    )

    if (@($Bundles) -ccontains '@deepseek-ai/dsh-web-app') { return 'web-boot' }
    return 'config-only'
}

function Assert-AutoUpgradeTransactionId {
    <#
    .SYNOPSIS  Validate a transaction/source id before it becomes a path segment.
    .DESCRIPTION  Transaction ids are joined into tx/, shadow/ and quarantine/ paths. This
                  validator runs before any directory creation or record write, so an id can
                  never escape the data root. Context validation reuses the same rule.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { throw 'invalid transaction id: empty' }
    if ($Value -ne $Value.Trim()) { throw 'invalid transaction id: surrounding whitespace' }
    if ($Value -in @('.', '..')) { throw "invalid transaction id: '$Value'" }
    if ($Value -match '[\\/]') { throw "invalid transaction id: path separator in '$Value'" }
    if ([System.IO.Path]::IsPathRooted($Value)) { throw "invalid transaction id: rooted path '$Value'" }
    foreach ($char in [System.IO.Path]::GetInvalidFileNameChars()) {
        if ($Value.IndexOf($char) -ge 0) { throw "invalid transaction id: invalid filename character in '$Value'" }
    }
    return $Value
}

function Assert-AutoUpgradePackageName {
    <# .SYNOPSIS Accept only a normal or scoped npm package name. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Package)
    if ($Package -notmatch '^(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$') {
        throw "invalid package name: '$Package'"
    }
    return $Package
}

function Assert-AutoUpgradePathWithin {
    <# .SYNOPSIS Refuse a derived path that does not remain under its declared root. #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Root
    )
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $fullRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    if (-not $fullPath.StartsWith($fullRoot, $comparison)) {
        throw "path escapes root: $fullPath not under $fullRoot"
    }
    return $fullPath
}

# ---------------------------------------------------------------- semver

function ConvertTo-SemVer {
    <#
    .SYNOPSIS  Parse major.minor.patch[-prerelease][+build]; $null when unparsable.
    .DESCRIPTION  Strict SemVer 2 identifiers: numeric core and numeric prerelease
                  identifiers reject leading zeroes, empty identifiers and empty build
                  identifiers are rejected.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Version)

    $pattern = '^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$'
    if ($Version -notmatch $pattern) { return $null }
    $major = 0
    $minor = 0
    $patch = 0
    if (-not [int]::TryParse($Matches[1], [ref]$major) -or
        -not [int]::TryParse($Matches[2], [ref]$minor) -or
        -not [int]::TryParse($Matches[3], [ref]$patch)) {
        return $null
    }
    return [pscustomobject]@{
        Major = $major
        Minor = $minor
        Patch = $patch
        Pre   = if ($Matches[4]) { $Matches[4] } else { $null }
        Build = if ($Matches[5]) { $Matches[5] } else { $null }
        Raw   = $Version
    }
}

function Compare-SemVerValues {
    <#
    .SYNOPSIS  Compare two already parsed SemVer values without reparsing either side.
    #>
    param(
        [Parameter(Mandatory = $true)]$Left,
        [Parameter(Mandatory = $true)]$Right
    )
    $a = $Left
    $b = $Right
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
            # Strict SemVer forbids leading zeroes, so length then ordinal is numeric order
            # for arbitrary-length identifiers without an int64 ceiling.
            $c = if ($x.Length -ne $y.Length) { [Math]::Sign($x.Length - $y.Length) } else { [Math]::Sign([string]::CompareOrdinal($x, $y)) }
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
    return Compare-SemVerValues -Left $a -Right $b
}

function Get-SemVerPartial {
    <#
    .SYNOPSIS  Parse a full or partial npm-style version; wildcards become $null components.
    #>
    param([Parameter(Mandatory = $true)][string]$Version)

    $pattern = '^[vV]?(\d+|[xX*])(?:\.(\d+|[xX*]))?(?:\.(\d+|[xX*]))?(?:-([0-9A-Za-z.\-]+))?(?:\+([0-9A-Za-z.\-]+))?$'
    if ($Version -notmatch $pattern) { throw "semver: unparsable version or partial '$Version'" }

    $raw = @($Matches[1], $Matches[2], $Matches[3])
    $pre = $Matches[4]
    $build = $Matches[5]
    if ($pre) {
        foreach ($identifier in $pre.Split('.')) {
            if ($identifier -eq '') { throw "semver: empty prerelease identifier in '$Version'" }
            if ($identifier -match '^\d+$' -and $identifier -match '^0\d') {
                throw "semver: leading zero in prerelease identifier '$identifier'"
            }
        }
    }
    if ($build) {
        foreach ($identifier in $build.Split('.')) {
            if ($identifier -eq '') { throw "semver: empty build identifier in '$Version'" }
        }
    }
    $values = @($null, $null, $null)
    $wildcardSeen = $false
    $explicit = 0
    for ($i = 0; $i -lt 3; $i++) {
        $part = $raw[$i]
        if ([string]::IsNullOrEmpty($part) -or $part -in @('x', 'X', '*')) {
            $wildcardSeen = $true
            continue
        }
        if ($wildcardSeen) { throw "semver: numeric component after wildcard in '$Version'" }
        if ($part -match '^0\d+') { throw "semver: leading zero in '$Version'" }
        $values[$i] = [int]$part
        $explicit++
    }
    if ($pre -and ($wildcardSeen -or $explicit -ne 3)) { throw "semver: prerelease requires a full version in '$Version'" }

    return [pscustomobject]@{
        Major    = $values[0]
        Minor    = $values[1]
        Patch    = $values[2]
        Pre      = if ($pre) { $pre } else { $null }
        Explicit = $explicit
    }
}

function Format-SemVerBound {
    param($Partial, [switch]$FillZeros)
    if ($null -eq $Partial.Major) { throw 'semver: a range bound needs a numeric major' }
    $major = $Partial.Major
    $minor = if ($null -ne $Partial.Minor) { $Partial.Minor } elseif ($FillZeros) { 0 } else { $null }
    $patch = if ($null -ne $Partial.Patch) { $Partial.Patch } elseif ($FillZeros) { 0 } else { $null }
    if ($null -eq $minor -or $null -eq $patch) { throw 'semver: incomplete range bound' }
    $text = "$major.$minor.$patch"
    if ($Partial.Pre) { $text += "-$($Partial.Pre)" }
    return $text
}

function New-SemVerComparator {
    param([string]$Op, [string]$Target)
    return [pscustomobject]@{ op = $Op; target = $Target }
}

function Test-SemVerComparator {
    param(
        [string]$Version,
        $Comparator,
        $ParsedVersion = $null,
        $ParsedTarget = $null
    )
    if ($null -eq $ParsedVersion) { $ParsedVersion = ConvertTo-SemVer -Version $Version }
    if ($null -eq $ParsedTarget) { $ParsedTarget = ConvertTo-SemVer -Version ([string]$Comparator.target) }
    if ($null -eq $ParsedVersion -or $null -eq $ParsedTarget) {
        throw "Test-SemVerComparator: unparsable version ('$Version' vs '$($Comparator.target)')"
    }
    $c = Compare-SemVerValues -Left $ParsedVersion -Right $ParsedTarget
    $result = switch ($Comparator.op) {
        '>=' { $c -ge 0 }
        '<=' { $c -le 0 }
        '>' { $c -gt 0 }
        '<' { $c -lt 0 }
        '=' { $c -eq 0 }
        default { throw "semver: unknown comparator '$($Comparator.op)'" }
    }
    return $result
}

function Get-XRangeComparators {
    param($Partial)
    if ($null -eq $Partial.Major) { return @() }
    if ($null -eq $Partial.Minor) {
        return @(
            (New-SemVerComparator '>=' "$($Partial.Major).0.0-0")
            (New-SemVerComparator '<' "$($Partial.Major + 1).0.0-0")
        )
    }
    if ($null -eq $Partial.Patch) {
        return @(
            (New-SemVerComparator '>=' "$($Partial.Major).$($Partial.Minor).0-0")
            (New-SemVerComparator '<' "$($Partial.Major).$($Partial.Minor + 1).0-0")
        )
    }
    return @((New-SemVerComparator '=' (Format-SemVerBound $Partial -FillZeros)))
}

function Get-TildeComparators {
    param($Partial)
    if ($null -eq $Partial.Major) { return @() }
    $lower = Format-SemVerBound $Partial -FillZeros
    if (-not $Partial.Pre -and $Partial.Explicit -lt 3) { $lower += '-0' }
    if ($null -eq $Partial.Minor) {
        $upper = "$($Partial.Major + 1).0.0-0"
    } else {
        $upper = "$($Partial.Major).$($Partial.Minor + 1).0-0"
    }
    return @((New-SemVerComparator '>=' $lower), (New-SemVerComparator '<' $upper))
}

function Get-CaretComparators {
    param($Partial)
    if ($null -eq $Partial.Major) { return @() }
    $lower = Format-SemVerBound $Partial -FillZeros
    if (-not $Partial.Pre -and $Partial.Explicit -lt 3) { $lower += '-0' }
    if ($Partial.Major -gt 0) {
        $upper = "$($Partial.Major + 1).0.0-0"
    } elseif ($null -eq $Partial.Minor) {
        $upper = '1.0.0-0'
    } elseif ($Partial.Minor -gt 0) {
        $upper = "0.$($Partial.Minor + 1).0-0"
    } elseif ($null -eq $Partial.Patch) {
        $upper = '0.1.0-0'
    } else {
        $upper = "0.0.$($Partial.Patch + 1)-0"
    }
    return @((New-SemVerComparator '>=' $lower), (New-SemVerComparator '<' $upper))
}

function Get-SemVerRangeAlternatives {
    <#
    .SYNOPSIS  Parse every alternative up front. Any unsupported or invalid token throws, so callers fail closed.
    #>
    param([Parameter(Mandatory = $true)][string]$Range)

    if ([string]::IsNullOrWhiteSpace($Range)) { throw 'semver: empty range' }
    $alternatives = [System.Collections.Generic.List[object]]::new()

    foreach ($alternativeRaw in ($Range -split '\|\|')) {
        $alternative = $alternativeRaw.Trim()
        if ($alternative -eq '') { throw 'semver: empty alternative' }

        $comparators = [System.Collections.Generic.List[object]]::new()

        $hyphen = [regex]::Match($alternative, '^(?<low>[^\s]+)\s+-\s+(?<high>[^\s]+)$')
        if ($hyphen.Success) {
            $low = Get-SemVerPartial -Version $hyphen.Groups['low'].Value
            $high = Get-SemVerPartial -Version $hyphen.Groups['high'].Value
            if ($null -eq $low.Major) { throw 'semver: hyphen lower bound needs a numeric major' }
            $lowText = Format-SemVerBound $low -FillZeros
            if (-not $low.Pre -and $low.Explicit -lt 3) { $lowText += '-0' }
            $comparators.Add((New-SemVerComparator '>=' $lowText))
            if ($null -eq $high.Major) {
                # no upper bound
            } elseif ($null -eq $high.Minor) {
                $comparators.Add((New-SemVerComparator '<' "$($high.Major + 1).0.0-0"))
            } elseif ($null -eq $high.Patch) {
                $comparators.Add((New-SemVerComparator '<' "$($high.Major).$($high.Minor + 1).0-0"))
            } else {
                $comparators.Add((New-SemVerComparator '<=' (Format-SemVerBound $high -FillZeros)))
            }
            $alternatives.Add([pscustomobject]@{ comparators = $comparators.ToArray() })
            continue
        }

        # Whitespace is legal only between one complete operator and its operand. Collapsing
        # all operator whitespace first turned `> = 1.2.3` into a valid `>=1.2.3`; merge the
        # two-token form here instead, and reject an operator (or `=...`) as the operand.
        $rawTokens = @($alternative -split '\s+' | Where-Object { $_ -ne '' })
        $tokens = [System.Collections.Generic.List[string]]::new()
        $operators = @('>=', '<=', '>', '<', '=', '^', '~')
        for ($i = 0; $i -lt $rawTokens.Count; $i++) {
            if ($rawTokens[$i] -in $operators) {
                if ($i + 1 -ge $rawTokens.Count) { throw "semver: operator without operand in '$alternative'" }
                $operand = $rawTokens[$i + 1]
                if ($operand -match '^(?:>=|<=|>|<|=|\^|~)') {
                    throw "semver: operator without a version operand in '$alternative'"
                }
                $tokens.Add($rawTokens[$i] + $operand)
                $i++
            } else {
                $tokens.Add($rawTokens[$i])
            }
        }

        foreach ($token in $tokens) {
            if ($token -in @('*', 'x', 'X')) { continue }

            if ($token -match '^\^(.+)$') {
                foreach ($c in (Get-CaretComparators (Get-SemVerPartial -Version $Matches[1]))) { $comparators.Add($c) }
                continue
            }
            if ($token -match '^~(.+)$') {
                foreach ($c in (Get-TildeComparators (Get-SemVerPartial -Version $Matches[1]))) { $comparators.Add($c) }
                continue
            }
            if ($token -match '^(>=|<=|>|<|=)(.+)$') {
                $op = $Matches[1]
                $partial = Get-SemVerPartial -Version $Matches[2]
                if ($null -eq $partial.Major) { continue }
                if ($null -eq $partial.Minor -or $null -eq $partial.Patch) {
                    if ($op -eq '=') {
                        foreach ($c in (Get-XRangeComparators $partial)) { $comparators.Add($c) }
                        continue
                    }
                    $lower = Format-SemVerBound $partial -FillZeros
                    if (-not $partial.Pre -and $partial.Explicit -lt 3) { $lower += '-0' }
                    switch ($op) {
                        '>=' { $comparators.Add((New-SemVerComparator '>=' $lower)) }
                        '<' { $comparators.Add((New-SemVerComparator '<' $lower)) }
                        '>' {
                            $next = if ($null -eq $partial.Minor) {
                                "$($partial.Major + 1).0.0-0"
                            } else {
                                "$($partial.Major).$($partial.Minor + 1).0-0"
                            }
                            $comparators.Add((New-SemVerComparator '>=' $next))
                        }
                        '<=' {
                            $next = if ($null -eq $partial.Minor) {
                                "$($partial.Major + 1).0.0-0"
                            } else {
                                "$($partial.Major).$($partial.Minor + 1).0-0"
                            }
                            $comparators.Add((New-SemVerComparator '<' $next))
                        }
                    }
                    continue
                }
                $comparators.Add((New-SemVerComparator $op (Format-SemVerBound $partial -FillZeros)))
                continue
            }

            $partial = Get-SemVerPartial -Version $token
            foreach ($c in (Get-XRangeComparators $partial)) { $comparators.Add($c) }
        }
        $alternatives.Add([pscustomobject]@{ comparators = $comparators.ToArray() })
    }
    return $alternatives.ToArray()
}

function Test-SemVerRange {
    <#
    .SYNOPSIS  npm-style range membership with prereleases participating, matching DSH app-boot.
    .DESCRIPTION  Supports ||, comparator sets, exact/partial/x-ranges, ~, ^, and hyphen ranges.
                  Unsupported syntax throws; compatibility callers must turn that into `unknown`, never `ok`.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Range
    )
    $parsedVersion = ConvertTo-SemVer -Version $Version
    if ($null -eq $parsedVersion) { throw "semver: unparsable version '$Version'" }
    $targetCache = @{}
    foreach ($alternative in (Get-SemVerRangeAlternatives -Range $Range)) {
        $ok = $true
        foreach ($comparator in $alternative.comparators) {
            $target = [string]$comparator.target
            $parsedTarget = $targetCache[$target]
            if ($null -eq $parsedTarget) {
                $parsedTarget = ConvertTo-SemVer -Version $target
                $targetCache[$target] = $parsedTarget
            }
            if (-not (Test-SemVerComparator -Version $Version -Comparator $comparator `
                        -ParsedVersion $parsedVersion -ParsedTarget $parsedTarget)) {
                $ok = $false
                break
            }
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
    try {
        $null = Get-SemVerRangeAlternatives -Range $s
        return 'npm'
    } catch {
        # A bare token that is not a supported range is a legal npm dist-tag (stable, dev,
        # team-lts.2026, ...). Do not pin the classification to five built-in tag names.
        if ($s -match '^[A-Za-z0-9][A-Za-z0-9._-]*$') { return 'npm' }
        return 'unknown'
    }
}

# ---------------------------------------------------------------- journal

function Get-AutoUpgradeTransactionInventory {
    <#
    .SYNOPSIS  Read transaction records and report corrupt files instead of silently skipping them.
    #>
    param([Parameter(Mandatory = $true)][string]$DataDir)
    $records = [System.Collections.Generic.List[object]]::new()
    $corrupt = [System.Collections.Generic.List[string]]::new()
    $txDir = Join-Path $DataDir 'tx'
    if (Test-Path -LiteralPath $txDir -PathType Container) {
        foreach ($file in (Get-ChildItem -LiteralPath $txDir -File -Filter '*.json' | Sort-Object Name)) {
            try {
                $record = Get-JsonFile -Path $file.FullName
                if ($null -eq $record -or -not $record.Contains('txnId') -or -not $record.Contains('phase')) {
                    $corrupt.Add($file.FullName)
                    continue
                }
                $records.Add($record)
            } catch {
                $corrupt.Add($file.FullName)
            }
        }
    }
    return [pscustomobject]@{
        records      = $records.ToArray()
        corruptPaths = $corrupt.ToArray()
    }
}

function Get-NextJournalSequence {
    param([Parameter(Mandatory = $true)][string]$Path)
    $seq = 1
    if (Test-Path -LiteralPath $Path) {
        $lines = [System.IO.File]::ReadLines($Path, $script:Utf8NoBom)
        $maxSeq = 0
        $validSeq = $false
        $nonEmpty = 0
        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $nonEmpty++
            try {
                $record = $line | ConvertFrom-Json -AsHashtable
                if ($record.Contains('seq') -and $null -ne $record['seq']) {
                    $candidate = 0
                    if ([int]::TryParse([string]$record['seq'], [ref]$candidate) -and $candidate -gt $maxSeq) {
                        $maxSeq = $candidate
                        $validSeq = $true
                    }
                }
            } catch { }
        }
        # A torn or seq-less tail must not restart or duplicate the audit timeline.
        $seq = if ($validSeq) { $maxSeq + 1 } elseif ($nonEmpty -gt 0) { $nonEmpty + 1 } else { 1 }
    }
    return $seq
}

function Add-JournalEntries {
    <#
    .SYNOPSIS  Append several JSONL records with one sequence read and one file append.
    .DESCRIPTION  Retention can delete many artifacts in one operation. Re-reading the whole
                  journal for each deletion would turn O(J) per append into O(D*J + D^2).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Entries
    )
    if ($Entries.Count -eq 0) { return @() }

    $seq = Get-NextJournalSequence -Path $Path
    $journalDataDir = Split-Path -Parent $Path
    $journalHome = if ((Split-Path -Leaf $journalDataDir) -eq 'auto-upgrade') { Split-Path -Parent $journalDataDir } else { $null }
    $builder = [System.Text.StringBuilder]::new()
    $written = [System.Collections.Generic.List[object]]::new()
    foreach ($spec in $Entries) {
        if ($spec -isnot [System.Collections.IDictionary] -or
            -not $spec.Contains('Phase') -or -not $spec.Contains('Target') -or -not $spec.Contains('Op')) {
            throw 'journal batch entry is missing Phase/Target/Op'
        }
        $entry = [ordered]@{
            seq    = $seq
            at     = (Get-Date).ToString('o')
            phase  = [string]$spec['Phase']
            target = ConvertTo-AutoUpgradeSafeText -Text ([string]$spec['Target']) -DshHome $journalHome
            op     = [string]$spec['Op']
            ok     = if ($spec.Contains('Ok')) { [bool]$spec['Ok'] } else { $true }
        }
        if ($spec.Contains('Detail') -and $null -ne $spec['Detail']) {
            $entry.detail = ConvertTo-AutoUpgradeSafeValue -Value $spec['Detail'] -DshHome $journalHome
        }
        $null = $builder.Append((ConvertTo-CanonicalJson -Value $entry)).Append("`n")
        $written.Add($entry)
        $seq++
    }

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    [System.IO.File]::AppendAllText($Path, $builder.ToString(), $script:Utf8NoBom)
    return $written.ToArray()
}

function Add-JournalEntry {
    <# .SYNOPSIS Append one JSONL record through the shared batch writer. #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Phase,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][string]$Op,
        [bool]$Ok = $true,
        [AllowNull()]$Detail = $null
    )
    $null = Add-JournalEntries -Path $Path -Entries @(
        [ordered]@{ Phase = $Phase; Target = $Target; Op = $Op; Ok = $Ok; Detail = $Detail }
    )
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
    foreach ($line in [System.IO.File]::ReadLines($Path, $script:Utf8NoBom)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = $line | ConvertFrom-Json -AsHashtable
            if (-not $obj.Contains('seq') -or -not $obj.Contains('op')) { $corrupted++; continue }
            $sequence = 0
            if (-not [int]::TryParse([string]$obj['seq'], [ref]$sequence)) { $corrupted++; continue }
            $obj['seq'] = $sequence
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
    $stamp = ([datetimeoffset]::Parse($Now)).ToUniversalTime().ToString('yyyyMMddHHmmssfff')
    $hash = Get-ShortHash -Text $ManifestJson -Length 8
    return "$Profile.$stamp-$hash"
}

function Get-AutoUpgradeUtcSortTicks {
    <# .SYNOPSIS  UTC ticks for a round-trip timestamp, so offsets never affect ordering. #>
    param([AllowNull()]$Value)
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return [long]::MinValue }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse(
            [string]$Value,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind,
            [ref]$parsed
        )) {
        return $parsed.UtcTicks
    }
    return [long]::MinValue
}

# ---------------------------------------------------------------- environment helpers

function Resolve-DshHome {
    param([string]$Override)
    if (-not [string]::IsNullOrWhiteSpace($Override)) { return (Resolve-Path -LiteralPath $Override).Path }
    if (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) { return $env:DSH_HOME }
    return (Join-Path $HOME '.dsh')
}

function Resolve-AutoUpgradeCliHome {
    <#
    .SYNOPSIS  Resolve an explicit CLI home without escaping the JSON output contract.
    .DESCRIPTION  Only an explicit override is required to exist; the default/env home keeps
                  the historical create-on-first-write behaviour. The error never echoes the
                  caller-supplied path.
    #>
    param([string]$Override, [switch]$Explicit)
    if ([string]::IsNullOrWhiteSpace($Override)) {
        if ($Explicit) {
            return [pscustomobject]@{ ok = $false; path = $null; error = 'DshHome override must be a non-blank accessible directory' }
        }
        return [pscustomobject]@{ ok = $true; path = (Resolve-DshHome); error = $null }
    }
    try {
        $resolved = (Resolve-Path -LiteralPath $Override -ErrorAction Stop).Path
        if (-not (Test-Path -LiteralPath $resolved -PathType Container)) {
            return [pscustomobject]@{ ok = $false; path = $null; error = 'DshHome override is not an accessible directory' }
        }
        return [pscustomobject]@{ ok = $true; path = $resolved; error = $null }
    } catch {
        return [pscustomobject]@{ ok = $false; path = $null; error = 'DshHome override is not an accessible directory' }
    }
}

function Get-AutoUpgradeManifestField {
    <#
    .SYNOPSIS  Read one field from a JSON manifest without caring about its object flavour.
    #>
    param($Manifest, [string]$Name)
    if ($null -eq $Manifest) { return $null }
    if ($Manifest -is [System.Collections.IDictionary]) { return $Manifest[$Name] }
    $property = $Manifest.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Get-AutoUpgradeRegistrationState {
    <#
    .SYNOPSIS  Report whether the installed plugin is actually loaded by each profile.

    .DESCRIPTION  A profile can keep `dsh-auto-upgrade` in `dependencies` while its entry is
                  gone from `dsh.profile.bundles`. The installer still succeeds and the
                  files are on disk, but the host never loads the bundle: the skills vanish,
                  the tools are unavailable, and a transaction started from memory cannot
                  run. Nothing else in the pipeline notices that gap, so it is reported here
                  and repaired by Repair-AutoUpgradeRegistration.ps1.
    #>
    param([string]$DshHome)

    $profiles = [System.Collections.Generic.List[object]]::new()
    if (-not [string]::IsNullOrWhiteSpace($DshHome)) {
        $profilesRoot = Join-Path $DshHome 'profiles'
        if (Test-Path -LiteralPath $profilesRoot -PathType Container) {
            foreach ($directory in @(Get-ChildItem -LiteralPath $profilesRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
                $manifestPath = Join-Path $directory.FullName 'package.json'
                if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
                $manifest = Get-JsonFile -Path $manifestPath
                $dependencies = Get-AutoUpgradeManifestField -Manifest $manifest -Name 'dependencies'
                $declared = $null -ne (Get-AutoUpgradeManifestField -Manifest $dependencies -Name 'dsh-auto-upgrade')
                $packageManifest = Join-Path $directory.FullName 'node_modules\dsh-auto-upgrade\package.json'
                $present = Test-Path -LiteralPath $packageManifest -PathType Leaf
                $version = $null
                if ($present) {
                    $version = [string](Get-AutoUpgradeManifestField -Manifest (Get-JsonFile -Path $packageManifest) -Name 'version')
                }
                $dsh = Get-AutoUpgradeManifestField -Manifest $manifest -Name 'dsh'
                $profileNode = Get-AutoUpgradeManifestField -Manifest $dsh -Name 'profile'
                $bundlesNode = Get-AutoUpgradeManifestField -Manifest $profileNode -Name 'bundles'
                $bundles = @($bundlesNode | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
                $profiles.Add([pscustomobject]@{
                        profile      = $directory.Name
                        path         = $directory.FullName
                        manifestPath = $manifestPath
                        declared     = $declared
                        installed    = ($declared -or $present)
                        bundled      = ($bundles -contains 'dsh-auto-upgrade')
                        version      = $version
                    })
            }
        }
    }
    $unregistered = @($profiles | Where-Object { $_.installed -and -not $_.bundled } | ForEach-Object { $_.profile })
    return [pscustomobject]@{
        home         = $DshHome
        profiles     = @($profiles)
        unregistered = $unregistered
    }
}

function Get-AutoUpgradeDeploymentState {
    <#
    .SYNOPSIS  Compare the deployed script copy with the plugin that is actually installed.
    .DESCRIPTION  The operator-facing commands all point at `$DSH_HOME/auto-upgrade/scripts`.
                  That copy is produced by Install-AutoUpgradeRuntime.ps1, not by the installer,
                  so it can lag behind the installed plugin indefinitely — the exact way a
                  candidate core gets judged by an old gate implementation. The decision is
                  pure: the caller supplies the script root and the home, nothing here touches
                  a package registry.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ScriptRoot,
        [string]$DshHome,
        [string]$ScriptsSourceRoot
    )
    $deployRoot = if ([string]::IsNullOrWhiteSpace($DshHome)) { $null } else { Join-Path $DshHome 'auto-upgrade' }
    $deployedScripts = if ($deployRoot) { Join-Path $deployRoot 'scripts' } else { $null }
    $markerPath = if ($deployRoot) { Join-Path $deployRoot '.scripts-version' } else { $null }
    $markerText = $null
    if ($markerPath -and (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        $markerText = ([string](Get-Content -LiteralPath $markerPath -Raw)).Trim()
    }
    $markerVersion = $null
    if (-not [string]::IsNullOrWhiteSpace($markerText)) {
        $markerVersion = ($markerText -split '\s+')[0]
    }

    $sourceRoot = $ScriptsSourceRoot
    if ([string]::IsNullOrWhiteSpace($sourceRoot)) { $sourceRoot = Split-Path -Parent $PSScriptRoot }

    $installedVersion = $null
    $installedPackageRoot = $null
    $installedVersions = @()
    if (-not [string]::IsNullOrWhiteSpace($DshHome)) {
        $candidates = @()
        $profilesRoot = Join-Path $DshHome 'profiles'
        if (Test-Path -LiteralPath $profilesRoot -PathType Container) {
            $candidates = @(Get-ChildItem -LiteralPath $profilesRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                    Join-Path $_.FullName 'node_modules\dsh-auto-upgrade\package.json'
                })
        }
        $roots = @{}
        foreach ($candidate in $candidates) {
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
            $manifest = Get-JsonFile -Path $candidate
            if ($null -eq $manifest -or [string]$manifest['name'] -cne 'dsh-auto-upgrade') { continue }
            $version = [string]$manifest['version']
            if ([string]::IsNullOrWhiteSpace($version)) { continue }
            $roots[$version] = Split-Path -Parent (Split-Path -Parent $candidate)
            $installedVersions += $version
        }
        # One home can hold several profiles at different plugin versions; the marker only has
        # to match one of them, and the reported list stays de-duplicated.
        $installedVersions = @($installedVersions | Sort-Object -Unique)
        # The deployed copy is shared by the whole home, so a marker matching any installed
        # plugin is deployable. Ranking by profile order would let a stale desktop copy make a
        # freshly deployed web copy look drifted forever.
        if ($installedVersions.Count -gt 0) {
            $match = @($installedVersions | Where-Object { $markerVersion -and $_ -ceq $markerVersion })
            $installedVersion = if ($match.Count -gt 0) { $match[0] } else { (@($installedVersions | Sort-Object)[0]) }
            $installedPackageRoot = $roots[$installedVersion]
        }
    }

    $callerIsDeployed = $false
    if ($deployedScripts) {
        $normalizedScriptRoot = [System.IO.Path]::GetFullPath($ScriptRoot).TrimEnd('\', '/')
        $normalizedDeployed = [System.IO.Path]::GetFullPath($deployedScripts).TrimEnd('\', '/')
        $callerIsDeployed = $normalizedScriptRoot.Equals($normalizedDeployed, [System.StringComparison]::OrdinalIgnoreCase)
    }

    $reason = $null
    if (-not $deployedScripts -or -not (Test-Path -LiteralPath $deployedScripts -PathType Container)) {
        $reason = 'not-deployed'
    } elseif ([string]::IsNullOrWhiteSpace($markerVersion)) {
        $reason = 'unversioned-copy'
    } elseif ($installedVersions.Count -gt 0 -and -not (@($installedVersions | Where-Object { $_ -ceq $markerVersion }).Count -gt 0)) {
        $reason = 'version-drift'
    } elseif ($installedVersions.Count -eq 0 -and $callerIsDeployed) {
        $reason = 'plugin-not-installed'
    }

    # Registration is a separate fact from script drift: a profile can hold a perfectly
    # current copy while never loading it. Keep it out of driftReason so `-Check` keeps one
    # meaning, but report it here so the scan and the operator can see it.
    $registration = Get-AutoUpgradeRegistrationState -DshHome $DshHome

    return [pscustomobject]@{
        scriptRoot           = $ScriptRoot
        scriptsSourceRoot    = $sourceRoot
        unregisteredProfiles = @($registration.unregistered)
        deployedScriptsRoot  = $deployedScripts
        markerPath           = $markerPath
        markerVersion        = $markerVersion
        installedVersion     = $installedVersion
        installedVersions    = @($installedVersions)
        installedPackageRoot = $installedPackageRoot
        callerIsDeployedCopy = $callerIsDeployed
        driftReason          = $reason
        drifted              = $null -ne $reason
    }
}

function Assert-AutoUpgradeDeploymentCurrent {
    <#
    .SYNOPSIS  Refuse to run stale deployed scripts against an installed plugin.
    .DESCRIPTION  A copy that is older than the installed plugin judges candidates with old
                  gates and reports old reasons. That must fail loudly when the caller *is* the
                  stale copy; a repository or package caller merely reports the drift so a scan
                  can surface it without blocking development.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ScriptRoot,
        [string]$DshHome
    )
    $state = Get-AutoUpgradeDeploymentState -ScriptRoot $ScriptRoot -DshHome $DshHome
    if (-not $state.callerIsDeployedCopy) { return $state }
    if (-not $state.drifted -or $state.driftReason -in @('not-deployed')) { return $state }
    $repair = Join-Path $state.scriptsSourceRoot 'Install-AutoUpgradeRuntime.ps1'
    throw ("DEPLOYED_SCRIPTS_STALE: deployed scripts '$($state.markerVersion)' do not match the installed plugin " +
        "'$($state.installedVersion)' ($($state.driftReason)); refresh with: pwsh -File '$repair' -DshHome '$DshHome' -Force")
}

function Resolve-AutoUpgradeExecutableShim {
    <#
    .SYNOPSIS  Normalize a public .ps1 command to the sibling executable the host launches.
    .DESCRIPTION  Process.Start cannot launch a PowerShell script. The shared resolver and the
                  host descriptor must record the same .cmd/.exe/.bat identity; otherwise a
                  postcheck can describe a different executable from the one it probed.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "executable path is missing: $Path" }
    $source = (Resolve-Path -LiteralPath $Path).Path
    if ($source -notmatch '\.ps1$') { return $source }
    foreach ($extension in @('.cmd', '.exe', '.bat')) {
        $candidate = [System.IO.Path]::ChangeExtension($source, $extension)
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return (Resolve-Path -LiteralPath $candidate).Path }
    }
    throw "dsh resolved to a PowerShell script with no executable shim: $source"
}

function Get-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable)
}

function Get-DshInstallation {
    <#
    .SYNOPSIS  Resolve the host package used for both version and peer checks.
    .DESCRIPTION  A portable runtime under the scanned DSH_HOME wins over ambient global npm.
                  The returned nodeModulesRoot/packageRoot are reused by peer resolution so
                  version and peers cannot silently come from different installations.
    #>
    param(
        [string]$DshHome,
        [string]$GlobalNpmRoot
    )

    $candidates = [System.Collections.Generic.List[object]]::new()
    $add = {
        param([string]$Path, [string]$Source)
        if ([string]::IsNullOrWhiteSpace($Path)) { return }
        $full = [System.IO.Path]::GetFullPath($Path)
        if (-not ($candidates | Where-Object { [string]::Equals($_.path, $full, [System.StringComparison]::OrdinalIgnoreCase) })) {
            $candidates.Add([pscustomobject]@{ path = $full; source = $Source })
        }
    }

    if ($DshHome) {
        & $add ([System.IO.Path]::Combine($DshHome, 'dsh-runtimes', 'dsh-primary-runtime', 'dependencies', 'node', 'node_modules', '@deepseek-ai', 'dsh', 'package.json')) 'portable-runtime'
    }
    if ($GlobalNpmRoot) {
        & $add ([System.IO.Path]::Combine($GlobalNpmRoot, '@deepseek-ai', 'dsh', 'package.json')) 'global-npm'
    }
    if ($env:APPDATA) {
        & $add ([System.IO.Path]::Combine($env:APPDATA, 'npm', 'node_modules', '@deepseek-ai', 'dsh', 'package.json')) 'global-npm'
    }
    if (-not $IsWindows) {
        $prefixes = @('/usr/local/lib/node_modules', '/usr/lib/node_modules')
        if ($HOME) { $prefixes += [System.IO.Path]::Combine($HOME, '.npm-global', 'lib', 'node_modules') }
        foreach ($prefix in $prefixes) {
            & $add ([System.IO.Path]::Combine($prefix, '@deepseek-ai', 'dsh', 'package.json')) 'global-npm'
        }
    }

    # Follow the dsh command shim upward as a last resort. This covers custom npm prefixes
    # without assuming a Windows-only APPDATA layout.
    $command = Get-Command dsh -ErrorAction SilentlyContinue
    if ($null -ne $command -and $command.Source) {
        $cursor = Split-Path -Parent $command.Source
        for ($i = 0; $i -lt 6 -and $cursor; $i++) {
            & $add ([System.IO.Path]::Combine($cursor, 'node_modules', '@deepseek-ai', 'dsh', 'package.json')) 'command-prefix'
            $cursor = Split-Path -Parent $cursor
        }
    }

    foreach ($candidate in $candidates) {
        if (-not (Test-Path -LiteralPath $candidate.path)) { continue }
        $pkg = Get-JsonFile -Path $candidate.path
        if ($null -eq $pkg -or -not $pkg.Contains('version')) { continue }
        if ($null -eq (ConvertTo-SemVer -Version ([string]$pkg['version']))) { continue }
        $packageRoot = Split-Path -Parent $candidate.path
        $scopeRoot = Split-Path -Parent $packageRoot
        $nodeModulesRoot = Split-Path -Parent $scopeRoot
        return [pscustomobject]@{
            version        = [string]$pkg['version']
            source         = $candidate.source
            path           = $candidate.path
            packageRoot    = $packageRoot
            nodeModulesRoot = $nodeModulesRoot
        }
    }
    return [pscustomobject]@{ version = $null; source = 'unknown'; path = $null; packageRoot = $null; nodeModulesRoot = $null }
}

function Resolve-AutoUpgradeHostDescriptor {
    <#
    .SYNOPSIS  Resolve the installation that actually owns one dsh executable.
    .DESCRIPTION  An explicit DshCommand is authoritative: its package.json must exist and
                  carry a version, otherwise resolution fails closed. Ambient/home
                  installations are never consulted to rescue an explicit command. When no
                  command is given, the portable runtime under DshHome wins, then the ambient
                  installation used historically.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [string]$DshCommand,
        [string]$PnpmCommand
    )

    $homeFull = [System.IO.Path]::GetFullPath($DshHome)
    $explicit = -not [string]::IsNullOrWhiteSpace($DshCommand)
    $packageJson = $null
    $source = $null
    $executable = $null

    if ($explicit) {
        if (-not (Test-Path -LiteralPath $DshCommand -PathType Leaf)) {
            throw "host descriptor: explicit dsh command is missing: $DshCommand"
        }
        $executable = Resolve-AutoUpgradeExecutableShim -Path $DshCommand
        $cursor = Split-Path -Parent $executable
        for ($i = 0; $i -lt 8 -and -not [string]::IsNullOrWhiteSpace($cursor); $i++) {
            # A DSH checkout/package root can itself be the owning package. Accept it only
            # when its manifest really names @deepseek-ai/dsh; an arbitrary package beside
            # a shim must not be mistaken for a host installation.
            $self = Join-Path $cursor 'package.json'
            if (Test-Path -LiteralPath $self -PathType Leaf) {
                try {
                    $selfPackage = Get-JsonFile -Path $self
                    if ([string]$selfPackage.name -ceq '@deepseek-ai/dsh') { $packageJson = $self; break }
                } catch { }
            }
            $direct = Join-Path $cursor '@deepseek-ai\dsh\package.json'
            if (Test-Path -LiteralPath $direct -PathType Leaf) { $packageJson = $direct; break }
            $nested = Join-Path $cursor 'node_modules\@deepseek-ai\dsh\package.json'
            if (Test-Path -LiteralPath $nested -PathType Leaf) { $packageJson = $nested; break }
            $cursor = Split-Path -Parent $cursor
        }
        if ([string]::IsNullOrWhiteSpace($packageJson)) {
            throw 'host descriptor: explicit dsh command does not belong to a DSH installation'
        }
        $source = if ($executable -match '[\\/]dsh-runtimes[\\/]') { 'portable-runtime' } else { 'explicit-command' }
    } else {
        $portable = Join-Path $homeFull 'dsh-runtimes\dsh-primary-runtime\dependencies\node\node_modules\@deepseek-ai\dsh\package.json'
        if (Test-Path -LiteralPath $portable -PathType Leaf) {
            $packageJson = $portable
            $source = 'portable-runtime'
        } else {
            $installation = Get-DshInstallation -DshHome $homeFull
            if ([string]::IsNullOrWhiteSpace([string]$installation.packageRoot)) {
                throw 'host descriptor: no DSH installation can be resolved'
            }
            $packageJson = Join-Path $installation.packageRoot 'package.json'
            $source = [string]$installation.source
        }
    }

    $package = Get-JsonFile -Path $packageJson
    if ($null -eq $package -or -not $package.Contains('version') -or
        $null -eq (ConvertTo-SemVer -Version ([string]$package['version']))) {
        throw 'host descriptor: owning installation has no valid version'
    }
    $packageRoot = Split-Path -Parent $packageJson
    $scopeRoot = Split-Path -Parent $packageRoot
    $nodeModulesRoot = Split-Path -Parent $scopeRoot

    if ([string]::IsNullOrWhiteSpace($executable)) {
        $bin = Join-Path $nodeModulesRoot '.bin'
        foreach ($name in @('dsh.cmd', 'dsh')) {
            $candidate = Join-Path $bin $name
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $executable = $candidate; break }
        }
        if ([string]::IsNullOrWhiteSpace($executable)) {
            if ($source -eq 'portable-runtime') {
                # A portable packageRoot without its own shim cannot be paired with an ambient
                # executable: that descriptor would mix two installations in one identity.
                throw "host descriptor: portable runtime '$packageRoot' has no .bin/dsh shim; refusing ambient fallback"
            }
            $command = Get-Command dsh -ErrorAction SilentlyContinue
            if ($null -ne $command -and $command.Source) { $executable = [string]$command.Source }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($executable)) {
        $executable = Resolve-AutoUpgradeExecutableShim -Path $executable
    }

    $nodeHome = Split-Path -Parent $nodeModulesRoot
    $node = $null
    $nodeCandidates = [System.Collections.Generic.List[string]]::new()
    $nodeCandidates.Add((Join-Path $nodeHome $(if ($IsWindows) { 'node.exe' } else { 'node' })))
    if (-not [string]::IsNullOrWhiteSpace($executable)) {
        $nodeCandidates.Add((Join-Path (Split-Path -Parent $executable) $(if ($IsWindows) { 'node.exe' } else { 'node' })))
    }
    foreach ($candidate in $nodeCandidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $node = $candidate; break }
    }

    $pnpm = $null
    if (-not [string]::IsNullOrWhiteSpace($PnpmCommand)) {
        if (-not (Test-Path -LiteralPath $PnpmCommand -PathType Leaf)) {
            throw "host descriptor: explicit pnpm command is missing: $PnpmCommand"
        }
        $pnpm = (Resolve-Path -LiteralPath $PnpmCommand).Path
    } else {
        $dependenciesRoot = Split-Path -Parent $nodeHome
        $pnpmCandidates = [System.Collections.Generic.List[string]]::new()
        $pnpmCandidates.Add((Join-Path $dependenciesRoot 'pnpm\bin\pnpm.mjs'))
        if (-not [string]::IsNullOrWhiteSpace($executable)) {
            $pnpmCandidates.Add((Join-Path (Split-Path -Parent $executable) 'pnpm.mjs'))
        }
        foreach ($candidate in $pnpmCandidates) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $pnpm = $candidate; break }
        }
    }

    return [pscustomobject][ordered]@{
        executable      = $executable
        version         = [string]$package['version']
        source          = $source
        packageJson     = $packageJson
        packageRoot     = $packageRoot
        nodeModulesRoot = $nodeModulesRoot
        node            = $node
        pnpm            = $pnpm
    }
}

function Get-AutoUpgradeHostIdentity {
    <#
    .SYNOPSIS  Canonical host identity used to bind verification, postcheck and commit.
    .DESCRIPTION  A descriptor is already the one resolved host installation; this projection
                  only normalizes every field to a string so JSON round-trips compare exactly.
                  It deliberately does not inspect the process or filesystem again.
    #>
    param([AllowNull()]$HostDescriptor)
    if ($null -eq $HostDescriptor) { return $null }
    $value = {
        param([string]$Name)
        if ($HostDescriptor -is [System.Collections.IDictionary]) {
            if (-not $HostDescriptor.Contains($Name)) { return '' }
            return [string]$HostDescriptor[$Name]
        }
        $property = $HostDescriptor.PSObject.Properties[$Name]
        if ($null -eq $property) { return '' }
        return [string]$property.Value
    }
    return [ordered]@{
        executable      = & $value 'executable'
        version         = & $value 'version'
        source          = & $value 'source'
        packageJson     = & $value 'packageJson'
        packageRoot     = & $value 'packageRoot'
        nodeModulesRoot = & $value 'nodeModulesRoot'
        node            = & $value 'node'
        pnpm            = & $value 'pnpm'
    }
}

function Get-AutoUpgradeHostIdentityDigest {
    <#
    .SYNOPSIS  Stable digest of the canonical host identity.
    #>
    param([AllowNull()]$HostDescriptor)
    $identity = Get-AutoUpgradeHostIdentity -HostDescriptor $HostDescriptor
    if ($null -eq $identity) { return $null }
    return Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $identity) -Length 64
}

function Get-DshVersion {
    <#
    .SYNOPSIS  Version of the running host, read from disk. Offline-safe; never runs dsh.
    #>
    param([string]$DshHome)
    $installation = Get-DshInstallation -DshHome $DshHome
    return [pscustomobject]@{ version = $installation.version; source = $installation.source; path = $installation.path }
}

function Get-ProfileDependencies {
    <#
    .SYNOPSIS  Classify every dependency of one profile without touching the network.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$Profile,
        [AllowNull()]$Installation
    )

    $profileDir = Join-Path $DshHome (Join-Path 'profiles' $Profile)
    $manifest = Join-Path $profileDir 'package.json'
    if (-not (Test-Path -LiteralPath $manifest)) { return @() }

    $pkg = Get-JsonFile -Path $manifest
    if (-not $pkg -or -not $pkg.Contains('dependencies') -or -not $pkg['dependencies']) { return @() }

    if ($null -eq $Installation) {
        $Installation = Get-DshInstallation -DshHome $DshHome
    }
    $peerRoots = [System.Collections.Generic.List[string]]::new()
    $peerRoots.Add([System.IO.Path]::Combine($profileDir, 'node_modules'))
    if ($Installation.packageRoot) {
        $peerRoots.Add([System.IO.Path]::Combine($Installation.packageRoot, 'node_modules'))
        $peerRoots.Add($Installation.nodeModulesRoot)
    }

    $deps = [System.Collections.Generic.List[object]]::new()

    $declared = $pkg['dependencies']
    foreach ($name in ($declared.Keys | Sort-Object)) {
        $spec = [string]$declared[$name]
        $kind = Get-PluginSpecKind -Spec $spec
        # The declared name becomes a path segment. Validate before any Join-Path/Test-Path:
        # '../outside' or a rooted path must never be read, even to classify it as broken.
        $validName = $true
        try { $null = Assert-AutoUpgradePackageName -Package ([string]$name) } catch { $validName = $false }
        if (-not $validName) {
            $deps.Add([pscustomobject]@{
                    name      = [string]$name
                    spec      = $spec
                    kind      = 'invalid'
                    installed = $null
                    present   = $false
                    engines   = $null
                    peers     = @()
                    invalidName = $true
                })
            continue
        }
        $installed = $null
        $engines = $null
        $peers = @()
        $pkgJson = [System.IO.Path]::Combine($profileDir, 'node_modules', $name, 'package.json')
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
                            $peerCandidates = @(foreach ($root in $peerRoots) {
                                    [System.IO.Path]::Combine($root, $peerName, 'package.json')
                                })
                            foreach ($candidate in ($peerCandidates | Select-Object -Unique)) {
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
    if ($Dependency.PSObject.Properties['invalidName'] -and [bool]$Dependency.invalidName) {
        $reasons.Add('package name is not a valid npm package identifier')
        return [pscustomobject]@{ gate = 'broken'; unknownKind = 'invalid-name'; reasons = $reasons.ToArray() }
    }
    if (-not $Dependency.present) {
        $reasons.Add('package not installed in node_modules')
        return [pscustomobject]@{ gate = 'broken'; unknownKind = $null; reasons = $reasons.ToArray() }
    }
    if ([string]::IsNullOrWhiteSpace($DshVersion)) {
        return [pscustomobject]@{ gate = 'unknown'; unknownKind = 'host-unknown'; reasons = @('host version unknown') }
    }

    $declared = [System.Collections.Generic.List[object]]::new()
    $missing = [System.Collections.Generic.List[string]]::new()

    if ($Dependency.engines) {
        $declared.Add([pscustomobject]@{ source = 'engines.dsh'; range = $Dependency.engines; against = $DshVersion })
    }
    foreach ($peer in $Dependency.peers) {
        if ($peer.resolved) {
            $range = $peer.range
            $against = $peer.resolved
            if ($range -in @('workspace:^', 'workspace:~', 'workspace:*')) {
                $range = $against
            }
            $declared.Add([pscustomobject]@{ source = $peer.name; range = $range; against = $against })
        } else {
            $missing.Add($peer.name)
        }
    }

    # Evaluate every resolvable declaration first: a missing client-side peer must not
    # mask a real range failure (e.g. a plugin pinned to the pre-0.2 line).
    $mismatch = $false
    $evaluationFailed = $false
    foreach ($entry in $declared) {
        try {
            if (-not (Test-SemVerRange -Version $entry.against -Range $entry.range)) {
                $mismatch = $true
                $reasons.Add("$($entry.source) '$($entry.range)' does not include $($entry.against)")
            }
        } catch {
            $evaluationFailed = $true
            $reasons.Add("$($entry.source) '$($entry.range)' cannot be evaluated: $($_.Exception.Message)")
        }
    }

    if ($mismatch) {
        foreach ($name in $missing) { $reasons.Add("peer $name not resolvable on disk (client-side or removed)") }
        return [pscustomobject]@{ gate = 'version-mismatch'; unknownKind = $null; reasons = $reasons.ToArray() }
    }

    if ($evaluationFailed) {
        # Fail closed: an unsupported or malformed declaration is unknown, never ok.
        foreach ($name in $missing) { $reasons.Add("peer $name not resolvable on disk (client-side or removed)") }
        return [pscustomobject]@{ gate = 'unknown'; unknownKind = 'invalid-range'; reasons = $reasons.ToArray() }
    }

    if ($missing.Count -gt 0) {
        # Client-side packages are bundled into the web client and are never on disk;
        # a removed host package looks identical. Both land in "unknown", not "broken":
        # the judge escalates only with runtime evidence.
        foreach ($name in $missing) { $reasons.Add("peer $name not resolvable on disk (client-side or removed)") }
        return [pscustomobject]@{ gate = 'unknown'; unknownKind = 'peer-unresolved'; reasons = $reasons.ToArray() }
    }

    if ($declared.Count -eq 0) {
        return [pscustomobject]@{ gate = 'unknown'; unknownKind = 'no-declaration'; reasons = @('no engines.dsh and no @deepseek-ai/* peer declared') }
    }

    return [pscustomobject]@{ gate = 'ok'; unknownKind = $null; reasons = @() }
}

Export-ModuleMember -Function @(
    'ConvertTo-CanonicalJson'
    'Get-ShortHash'
    'Get-FileHashHex'
    'Get-AutoUpgradeManifestFileNames'
    'Write-AutoUpgradeCliJson'
    'Get-ProfileIdentitySnapshot'
    'Get-AutoUpgradeTargetKind'
    'Test-AutoUpgradeToolAbV2Required', 'Test-AutoUpgradePostcheckMatrixRequired'
    'Get-AutoUpgradeArtifactIdentitySnapshot'
    'Get-ProfileManifestFingerprint'
    'Get-ProfileOwnershipFingerprint'
    'Get-ProfileContentFingerprint'
    'Get-ProfileInstallGraphFingerprint'
    'ConvertTo-AutoUpgradeSafeText'
    'ConvertTo-AutoUpgradeSafeValue'
    'Test-AutoUpgradeSensitiveKey'
    'Test-AutoUpgradeJsonBoolean'
    'Assert-AutoUpgradeProfileName'
    'Get-AutoUpgradeConfig'
    'Get-AutoUpgradePolicyFromText'
    'Get-AutoUpgradeCoreImpactProfiles'
    'Get-AutoUpgradeCoreImpactRuntime'
    'Assert-AutoUpgradeTransactionId'
    'Assert-AutoUpgradePackageName'
    'Assert-AutoUpgradePathWithin'
    'ConvertTo-SemVer'
    'Compare-SemVer'
    'Test-SemVerRange'
    'Get-PluginSpecKind'
    'Get-AutoUpgradeTransactionInventory'
    'Add-JournalEntry'
    'Add-JournalEntries'
    'Read-Journal'
    'Enter-AutoUpgradeLock'
    'Exit-AutoUpgradeLock'
    'Write-TextAtomic'
    'New-SnapshotId'
    'Get-AutoUpgradeUtcSortTicks'
    'Resolve-DshHome'
    'Resolve-AutoUpgradeCliHome'
    'Get-AutoUpgradeRegistrationState'
    'Get-AutoUpgradeDeploymentState'
    'Assert-AutoUpgradeDeploymentCurrent'
    'Resolve-AutoUpgradeExecutableShim'
    'Get-JsonFile'
    'Get-DshInstallation'
    'Resolve-AutoUpgradeHostDescriptor'
    'Get-AutoUpgradeHostIdentity'
    'Get-AutoUpgradeHostIdentityDigest'
    'Get-DshVersion'
    'Get-ProfileDependencies'
    'Test-PluginCompatibility'
)
