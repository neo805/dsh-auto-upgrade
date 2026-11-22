#requires -Version 7.0
<#
.SYNOPSIS
    Turn an explicitly named package into a Verify plan.

.DESCRIPTION
    This module never installs anything and never edits a live profile. It only
    validates user intent and returns arguments for the existing Verify pipeline.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

function Get-InstallNewPolicyMode {
    param($Policy)
    if ($null -eq $Policy -or $null -eq $Policy.mode) { return $null }
    $mode = $Policy.mode
    if ($mode -is [System.Collections.IDictionary]) {
        if ($mode.Contains('newInstall')) { return [string]$mode['newInstall'] }
        return $null
    }
    $property = $mode.PSObject.Properties['newInstall']
    if ($null -eq $property) { return $null }
    return [string]$property.Value
}

function New-AutoUpgradeInstallPlan {
    [CmdletBinding()]
    param(
        $Policy,
        [string]$PackageName,
        [string]$Spec,
        [switch]$ExplicitUserRequest,
        [string[]]$CandidateNames = @()
    )

    $result = [ordered]@{
        ok = $false
        changed = $false
        reasonCode = $null
        error = $null
        verify = $null
        package = $PackageName
        spec = $Spec
    }

    $mode = Get-InstallNewPolicyMode -Policy $Policy
    if ($mode -cne 'explicit') {
        $result.reasonCode = 'INSTALL_POLICY_DISABLED'
        $result.error = 'mode.newInstall must be explicit before a new package can enter the candidate pipeline'
        return [pscustomobject]$result
    }
    if (-not $ExplicitUserRequest) {
        $result.reasonCode = 'INSTALL_EXPLICIT_NAME_REQUIRED'
        $result.error = 'the user must explicitly name the package; inference and fuzzy matching are not accepted'
        return [pscustomobject]$result
    }
    if ([string]::IsNullOrWhiteSpace($PackageName)) {
        $result.reasonCode = 'INSTALL_EXPLICIT_NAME_REQUIRED'
        $result.error = 'a package name is required'
        return [pscustomobject]$result
    }
    $candidates = @($CandidateNames | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    if ($candidates.Count -gt 1) {
        $result.reasonCode = 'INSTALL_NAME_AMBIGUOUS'
        $result.error = "multiple candidate identities were supplied: $($candidates -join ', ')"
        return [pscustomobject]$result
    }
    if ($candidates.Count -eq 1 -and $candidates[0] -cne $PackageName) {
        $result.reasonCode = 'INSTALL_EXPLICIT_NAME_REQUIRED'
        $result.error = "named package '$PackageName' does not match the only candidate '$($candidates[0])'"
        return [pscustomobject]$result
    }
    try {
        $null = Assert-AutoUpgradePackageName -Package $PackageName
    } catch {
        $result.reasonCode = 'INSTALL_NAME_INVALID'
        $result.error = $_.Exception.Message
        return [pscustomobject]$result
    }
    if ([string]::IsNullOrWhiteSpace($Spec)) {
        $result.reasonCode = 'INSTALL_SPEC_INVALID'
        $result.error = 'an exact version or dist-tag is required; the package name alone is not a spec'
        return [pscustomobject]$result
    }

    $result.ok = $true
    $result.changed = $false
    $result.verify = [ordered]@{
        plugin = $PackageName
        spec = $Spec
        addBundle = $true
        targetType = 'Plugin'
        entrypoint = 'Invoke-AutoUpgradeVerify.ps1'
    }
    return [pscustomobject]$result
}

Export-ModuleMember -Function @('New-AutoUpgradeInstallPlan')
