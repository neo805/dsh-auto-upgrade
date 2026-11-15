# Durable live-profile activation state.
#
# The transaction overlay is not enough: a user can start the host directly after
# a crash. Every probed enabled set is therefore committed into the user's patch
# layer inside a single managed block. The block is replaced atomically and never
# touches unrelated user patch rows.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Isolation.psm1') -Force

$script:BeginMarker = '# BEGIN dsh-auto-upgrade managed activation'
$script:EndMarker = '# END dsh-auto-upgrade managed activation'

function Write-ProfileActivationText {
    param([string]$Path, [string]$Text)
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $temp = Join-Path $parent ('.cordis.patch.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($temp, $Text, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temp -Destination $Path -Force
    } finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
}

function Get-AutoUpgradeProfileActivationPatch {
    <# .SYNOPSIS Read the current user patch layer, or $null when absent. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $path = Join-Path $ProfilePath 'cordis.patch.yml'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return [System.IO.File]::ReadAllText($path)
}

function Remove-AutoUpgradeManagedActivationBlock {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $lines = [System.Collections.Generic.List[string]]::new()
    $inside = $false
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -ceq $script:BeginMarker) { $inside = $true; continue }
        if ($line -ceq $script:EndMarker) { $inside = $false; continue }
        if (-not $inside) { $lines.Add($line) }
    }
    while ($lines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { $lines.RemoveAt($lines.Count - 1) }
    if ($lines.Count -eq 0) { return '' }
    return (($lines -join [Environment]::NewLine) + [Environment]::NewLine)
}

function Get-AutoUpgradeUserDisabledEntryIds {
    <# .SYNOPSIS Entry ids the user's own patch layer disables (managed block already removed). #>
    param([AllowEmptyString()][string]$Text)
    $ids = [System.Collections.Generic.List[string]]::new()
    if ([string]::IsNullOrWhiteSpace($Text)) { return $ids.ToArray() }
    $currentId = $null
    $currentDisabled = $false
    $flush = {
        if ($null -ne $currentId -and $currentDisabled -and -not $ids.Contains($currentId)) { $ids.Add($currentId) }
    }
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^\s*-\s+id:\s*(?<value>.+?)\s*$') {
            & $flush
            $currentId = $Matches['value'].Trim().Trim("'").Trim('"')
            $currentDisabled = $false
            continue
        }
        if ($line -match '^\s*disabled:\s*true\s*$') { $currentDisabled = $true }
    }
    & $flush
    return $ids.ToArray()
}

function Set-AutoUpgradeProfileEnabledBundles {
    <#
    .SYNOPSIS  Commit the currently verified enabled bundle set into the live profile.
    .DESCRIPTION  Writes one managed block listing disabled entry ids for every isolatable
                  bundle outside the enabled set. Platform keep-list bundles are never
                  disabled. The rest of the user's patch file is preserved byte-for-byte.
                  The write is atomic and can be restored from the value in `PreviousText`.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ConfigText,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$EnabledBundles
    )
    $entries = @(ConvertFrom-AutoUpgradeConfigText -Text $ConfigText)
    $isolatable = Get-AutoUpgradeIsolatableBundles -Bundles $Bundles
    $groups = Get-AutoUpgradeBundleEntryGroups -Entries $entries -Bundles @($isolatable.bundles)
    $path = Join-Path $ProfilePath 'cordis.patch.yml'
    $previous = if (Test-Path -LiteralPath $path -PathType Leaf) { [System.IO.File]::ReadAllText($path) } else { $null }
    $baseText = Remove-AutoUpgradeManagedActivationBlock -Text $previous
    # A declared bundle can legitimately be absent from the merged config because the
    # user already pre-disabled its loader entry. Accept that case (no-op, no duplicate
    # row); any other missing bundle is a real configuration error and must fail closed.
    $userDisabledIds = @(Get-AutoUpgradeUserDisabledEntryIds -Text $baseText)
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($bundle in @($groups.missing)) {
        $segment = ([string]$bundle).Split('/', 2)[-1]
        $stem = $segment -replace '-plugin$', ''
        $alreadyInactive = $false
        foreach ($id in $userDisabledIds) {
            if ($id -match ('(?i)(^|[-_.])' + [regex]::Escape($stem) + '([-_.]|$)')) { $alreadyInactive = $true; break }
        }
        if (-not $alreadyInactive) { $missing.Add([string]$bundle) }
    }
    if ($missing.Count -gt 0) {
        throw "live activation: bundles have no loader entry: $($missing -join ', ')"
    }
    # A bundle with no merged loader entry is already inactive (for example the user
    # pre-disabled it, so the merged config omits it). Treat it as an accepted no-op:
    # removing it must not fail, and the user's own disable row must not be duplicated.
    $enabled = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($name in @($EnabledBundles)) { $null = $enabled.Add([string]$name) }
    $disabled = [System.Collections.Generic.List[string]]::new()
    foreach ($mapping in @($groups.mapped)) {
        if (-not $enabled.Contains([string]$mapping.bundle)) {
            foreach ($id in @($mapping.ids)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$id) -and -not $disabled.Contains([string]$id)) {
                    $disabled.Add([string]$id)
                }
            }
        }
    }
    $path = Join-Path $ProfilePath 'cordis.patch.yml'
    # A top-level `[]` is a complete flow sequence. Appending list items after it
    # produces two documents without a separator, which dsh rejects. Drop the
    # empty-sequence marker and re-emit it only when the managed block stays empty.
    $baseLines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($baseText -split "`r?`n")) {
        if ($line.Trim() -ceq '[]') { continue }
        $baseLines.Add($line)
    }
    $baseText = (($baseLines -join [Environment]::NewLine).TrimEnd() + [Environment]::NewLine)
    if ([string]::IsNullOrWhiteSpace(($baseLines -join ''))) { $baseText = '' }
    $hasUserEntries = [bool]($baseText -match '(?m)^\s*-\s')
    $block = [System.Collections.Generic.List[string]]::new()
    if ($disabled.Count -gt 0 -or -not $hasUserEntries) {
        $block.Add($script:BeginMarker)
        if ($disabled.Count -eq 0) {
            $block.Add('[]')
        } else {
            foreach ($id in $disabled) {
                $escaped = ([string]$id).Replace("'", "''")
                $block.Add("- id: '$escaped'")
                $block.Add('  disabled: true')
            }
        }
        $block.Add($script:EndMarker)
    }
    $text = if ($block.Count -eq 0) { $baseText } elseif ($baseText) { $baseText + (($block -join [Environment]::NewLine) + [Environment]::NewLine) } else { (($block -join [Environment]::NewLine) + [Environment]::NewLine) }
    Write-ProfileActivationText -Path $path -Text $text
    return [pscustomobject]@{
        ok                  = $true
        path                = $path
        previousText        = $previous
        disabledEntryIds    = @($disabled.ToArray())
        enabledBundles      = @($EnabledBundles)
    }
}

function Restore-AutoUpgradeProfileActivationPatch {
    <# .SYNOPSIS Restore exactly the bytes returned by Set-...previousText. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [AllowNull()][AllowEmptyString()][string]$PreviousText
    )
    $path = Join-Path $ProfilePath 'cordis.patch.yml'
    if ($null -eq $PreviousText) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
        return $true
    }
    Write-ProfileActivationText -Path $path -Text $PreviousText
    return $true
}

Export-ModuleMember -Function 'Get-AutoUpgradeProfileActivationPatch', 'Set-AutoUpgradeProfileEnabledBundles', 'Restore-AutoUpgradeProfileActivationPatch'
