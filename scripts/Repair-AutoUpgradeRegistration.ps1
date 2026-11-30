#requires -Version 7.0
<#
.SYNOPSIS
    Put `dsh-auto-upgrade` back into a profile's `dsh.profile.bundles` list.

.DESCRIPTION
    The plugin installer keeps `dsh-auto-upgrade` in `dependencies` and normally appends it
    to `dsh.profile.bundles`. A real upgrade left the dependency in place while the bundle
    entry disappeared: the host stopped loading the bundle, the skills vanished and the
    transaction aborted with "auto-upgrade 未注册". The scan now reports that state, and this
    script repairs it without touching the dependency spec, the lockfile or any other field.

    The repair is append-only, idempotent and backs the manifest up first. `-DryRun` reports
    what would change without writing. A profile that never installed the plugin is left
    alone: bundling a package that is not installed would break the next host start.

.PARAMETER DshHome
    Target DSH home. Defaults to `$env:DSH_HOME`, then `~/.dsh`.

.PARAMETER Profile
    One or more profile names to repair.

.PARAMETER AllProfiles
    Repair every profile that installs the plugin but does not bundle it.

.PARAMETER DryRun
    Report the planned changes without writing a manifest.

.EXAMPLE
    pwsh -File scripts/Repair-AutoUpgradeRegistration.ps1 -Profile web -DryRun
.EXAMPLE
    pwsh -File scripts/Repair-AutoUpgradeRegistration.ps1 -AllProfiles
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string[]]$Profile,
    [switch]$AllProfiles,
    [switch]$DryRun,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')

function Write-RepairResult {
    param([System.Collections.IDictionary]$Result, [int]$Code)
    $json = ConvertTo-CanonicalJson -Value $Result
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        Write-TextAtomic -Path $OutputPath -Text ($json + "`n")
    }
    Write-Output $json
    exit $Code
}

function Get-ManifestField {
    param($Manifest, [string]$Name)
    if ($null -eq $Manifest) { return $null }
    if ($Manifest -is [System.Collections.IDictionary]) { return $Manifest[$Name] }
    $property = $Manifest.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

try {
    $homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
    if (-not $homeResolution.ok) {
        Write-RepairResult ([ordered]@{ ok = $false; phase = 'REGISTRATION'; status = 'invalid-home'; error = $homeResolution.error }) 1
    }
    $resolvedHome = [string]$homeResolution.path

    $state = Get-AutoUpgradeRegistrationState -DshHome $resolvedHome
    $requested = @()
    if ($AllProfiles) {
        $requested = @($state.unregistered)
    }
    elseif ($PSBoundParameters.ContainsKey('Profile')) {
        $requested = @($Profile | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | Select-Object -Unique)
    }
    if ($requested.Count -eq 0) {
        Write-RepairResult ([ordered]@{
                ok      = $true
                phase   = 'REGISTRATION'
                status  = 'nothing-to-repair'
                home    = $resolvedHome
                repaired = @()
                skipped = @()
                dryRun  = [bool]$DryRun
            }) 0
    }

    $repaired = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $backups = [System.Collections.Generic.List[string]]::new()

    foreach ($profileName in $requested) {
        $entry = @($state.profiles | Where-Object { $_.profile -ceq $profileName })
        if ($entry.Count -eq 0) {
            $skipped.Add([ordered]@{ profile = $profileName; status = 'unknown-profile'; manifestPath = $null })
            continue
        }
        $profileState = $entry[0]
        if (-not $profileState.installed) {
            # Never bundle a package that is not installed: the next host start would fail.
            $skipped.Add([ordered]@{ profile = $profileName; status = 'not-installed'; manifestPath = $profileState.manifestPath })
            continue
        }
        if ($profileState.bundled) {
            $skipped.Add([ordered]@{ profile = $profileName; status = 'already-registered'; manifestPath = $profileState.manifestPath })
            continue
        }
        if ($DryRun) {
            $repaired.Add([ordered]@{ profile = $profileName; status = 'would-register'; manifestPath = $profileState.manifestPath })
            continue
        }

        $manifestPath = [string]$profileState.manifestPath
        $manifest = Get-JsonFile -Path $manifestPath
        if ($null -eq $manifest) {
            $skipped.Add([ordered]@{ profile = $profileName; status = 'unreadable-manifest'; manifestPath = $manifestPath })
            continue
        }
        $dsh = Get-ManifestField -Manifest $manifest -Name 'dsh'
        if ($null -eq $dsh) {
            $dsh = [pscustomobject]@{}
            if ($manifest -is [System.Collections.IDictionary]) { $manifest['dsh'] = $dsh } else { $manifest | Add-Member -NotePropertyName 'dsh' -NotePropertyValue $dsh }
        }
        $profileNode = Get-ManifestField -Manifest $dsh -Name 'profile'
        if ($null -eq $profileNode) {
            $profileNode = [pscustomobject]@{}
            if ($dsh -is [System.Collections.IDictionary]) { $dsh['profile'] = $profileNode } else { $dsh | Add-Member -NotePropertyName 'profile' -NotePropertyValue $profileNode }
        }
        $existing = @((Get-ManifestField -Manifest $profileNode -Name 'bundles') | ForEach-Object { [string]$_ })
        $existing = @($existing | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $updated = @($existing + 'dsh-auto-upgrade')

        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupPath = "$manifestPath.bak-au-registration-$stamp"
        Copy-Item -LiteralPath $manifestPath -Destination $backupPath -Force
        $backups.Add($backupPath)

        if ($profileNode -is [System.Collections.IDictionary]) {
            $profileNode['bundles'] = $updated
        } else {
            $profileNode | Add-Member -NotePropertyName 'bundles' -NotePropertyValue $updated -Force
        }
        $json = (ConvertTo-Json -InputObject $manifest -Depth 20) + "`n"
        Write-TextAtomic -Path $manifestPath -Text $json
        $repaired.Add([ordered]@{ profile = $profileName; status = 'registered'; manifestPath = $manifestPath; backup = $backupPath })
    }

    $failed = @($skipped | Where-Object { $_.status -in @('unknown-profile', 'unreadable-manifest') })
    Write-RepairResult ([ordered]@{
            ok       = ($failed.Count -eq 0)
            phase    = 'REGISTRATION'
            status   = if ($failed.Count -gt 0) { 'partial' } else { 'completed' }
            home     = $resolvedHome
            dryRun   = [bool]$DryRun
            repaired = @($repaired)
            skipped  = @($skipped)
            backups  = @($backups)
        }) $(if ($failed.Count -gt 0) { 1 } else { 0 })
}
catch {
    Write-RepairResult ([ordered]@{ ok = $false; phase = 'REGISTRATION'; status = 'error'; error = $_.Exception.Message }) 2
}
