<#
.SYNOPSIS  Pure policy draft validation and diff for the natural-language workflow.
.DESCRIPTION
    The model turns a user's request into a proposed policy.yml document. This module only
    validates that proposal with the same parser/executor used by Get-AutoUpgradeConfig and
    returns a reviewable line diff. It never writes policy.yml: the user confirms the diff,
    and only then may the caller write the approved text.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1') -Force

function New-AutoUpgradePolicyDraft {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$CurrentText,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ProposedText
    )

    try {
        $config = Get-AutoUpgradePolicyFromText -Text $ProposedText
    } catch {
        return [pscustomobject]@{
            ok                   = $false
            requiresConfirmation = $false
            diff                 = @()
            config               = $null
            error                = $_.Exception.Message
        }
    }

    $currentLines = @($CurrentText -split "\r?\n")
    $proposedLines = @($ProposedText -split "\r?\n")
    $comparison = @(Compare-Object -ReferenceObject $currentLines -DifferenceObject $proposedLines -CaseSensitive)
    $diff = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $comparison) {
        if ([string]$entry.SideIndicator -eq '<=') {
            $diff.Add("- $($entry.InputObject)")
        } else {
            $diff.Add("+ $($entry.InputObject)")
        }
    }

    return [pscustomobject]@{
        ok                   = $true
        requiresConfirmation = $true
        diff                 = @($diff)
        config               = $config
        error                = $null
    }
}

Export-ModuleMember -Function @('New-AutoUpgradePolicyDraft')
