#requires -Version 7.0
<#
.SYNOPSIS
    Call the next package's CLI contract without importing its modules.

.DESCRIPTION
    The caller is the N package. The candidate script belongs to N+1 and is a
    separate process with a bounded deadline and bounded capture. A compatible
    handshake is the only result that may authorise a switch.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Gates.psm1')

function Invoke-AutoUpgradeChildContract {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CandidateScript,
        [Parameter(Mandatory = $true)][string]$ContractVersion,
        [Parameter(Mandatory = $true)][string]$Action,
        [int]$TimeoutMs = 30000
    )

    $result = [ordered]@{
        ok = $false
        canSwitch = $false
        reasonCode = $null
        error = $null
        contractVersion = $ContractVersion
        action = $Action
        capabilities = @()
        childExitCode = $null
        durationMs = 0
    }

    if (-not (Test-Path -LiteralPath $CandidateScript -PathType Leaf)) {
        $result.reasonCode = 'CONTRACT_CHILD_FAILED'
        $result.error = "candidate contract entry '$CandidateScript' does not exist"
        return [pscustomobject]$result
    }

    $pwsh = (Get-Command pwsh -ErrorAction Stop).Source
    $run = Invoke-ProcessWithTimeout -FilePath $pwsh -Arguments @(
        '-NoProfile', '-NonInteractive', '-File', $CandidateScript,
        '--contract-version', $ContractVersion, '--action', $Action
    ) -TimeoutMs $TimeoutMs -CaptureFull -CaptureLimitChars 1048576 -CaptureMode 'boot'
    $result.durationMs = [int]$run.durationMs
    $result.childExitCode = $run.exitCode

    if ([bool]$run.timedOut) {
        $result.reasonCode = 'CONTRACT_TIMEOUT'
        $result.error = "candidate contract did not answer within ${TimeoutMs}ms"
        return [pscustomobject]$result
    }
    if ([bool]$run.cleanupTimedOut) {
        $result.reasonCode = 'CONTRACT_CHILD_FAILED'
        $result.error = 'candidate contract process tree could not be cleaned up'
        return [pscustomobject]$result
    }
    # A capture that hit its budget has an unknown tail, so neither the exit code nor any
    # trailing JSON document can be trusted. This is checked before parsing, because the
    # overflowing prefix could hide or mimic a well-formed answer.
    if (-not [string]::IsNullOrWhiteSpace([string]$run.captureError)) {
        $result.reasonCode = 'CONTRACT_CAPTURE_TRUNCATED'
        $result.error = "candidate contract capture is incomplete: $([string]$run.captureError)"
        return [pscustomobject]$result
    }

    $stdout = ([string]$run.stdoutFull).Trim()
    $exitedCleanly = ($null -ne $run.exitCode -and [int]$run.exitCode -eq 0)
    $body = $null
    if (-not [string]::IsNullOrWhiteSpace($stdout)) {
        try {
            $body = $stdout | ConvertFrom-Json -AsHashtable -Depth 32
        } catch {
            $body = $null
        }
    }
    if ($body -isnot [System.Collections.IDictionary]) {
        if (-not $exitedCleanly) {
            $result.reasonCode = 'CONTRACT_CHILD_FAILED'
            $stderr = ([string]$run.stderrFull).Trim()
            $result.error = if ($stderr) { "candidate contract exited $($run.exitCode): $stderr" } else { "candidate contract exited $($run.exitCode)" }
            return [pscustomobject]$result
        }
        $result.reasonCode = 'CONTRACT_OUTPUT_INVALID'
        $result.error = if ([string]::IsNullOrWhiteSpace($stdout)) {
            'candidate contract emitted no JSON document'
        } else {
            'candidate contract emitted invalid JSON'
        }
        return [pscustomobject]$result
    }

    $reportedVersion = if ($body.Contains('contractVersion')) { [string]$body.contractVersion } else { '' }
    $reportedAction = if ($body.Contains('action')) { [string]$body.action } else { '' }
    $reportedOk = if ($body.Contains('ok')) { $body.ok -eq $true } else { $false }

    # A candidate that answers "no" keeps its own structured reason. Flattening that into a
    # generic CHILD_FAILED hid why a conversation stopped: a version mismatch, an unsupported
    # action and a crashed child are three different operator decisions.
    if (-not $reportedOk) {
        $reportedReason = if ($body.Contains('reasonCode') -and $body.reasonCode) { [string]$body.reasonCode } else { $null }
        $result.reasonCode = if ($reportedReason) { $reportedReason } else { 'CONTRACT_CHILD_FAILED' }
        $result.error = if ($body.Contains('error') -and $body.error) { [string]$body.error } else { 'candidate contract reported failure' }
        return [pscustomobject]$result
    }

    # An affirmative claim is only believable from a clean exit that answers the exact
    # question asked; anything else is an output contract violation, not consent to switch.
    if (-not $exitedCleanly) {
        $result.reasonCode = 'CONTRACT_CHILD_FAILED'
        $result.error = "candidate contract answered ok but exited $($run.exitCode)"
        return [pscustomobject]$result
    }
    if ($reportedAction -cne $Action) {
        $result.reasonCode = 'CONTRACT_OUTPUT_INVALID'
        $result.error = "candidate contract action '$reportedAction' does not match requested '$Action'"
        return [pscustomobject]$result
    }
    if ($reportedVersion -cne $ContractVersion) {
        $result.reasonCode = 'CONTRACT_VERSION_MISMATCH'
        $result.error = "candidate contract version '$reportedVersion' does not match '$ContractVersion'"
        return [pscustomobject]$result
    }

    $capabilities = if ($body.Contains('capabilities')) { @($body.capabilities | ForEach-Object { [string]$_ }) } else { @() }
    if ($capabilities -notcontains 'automation-rebuild') {
        $result.reasonCode = 'CONTRACT_OUTPUT_INVALID'
        $result.error = 'candidate contract does not declare automation-rebuild'
        return [pscustomobject]$result
    }

    $result.ok = $true
    $result.canSwitch = $true
    $result.capabilities = $capabilities
    $result.contractVersion = $reportedVersion
    return [pscustomobject]$result
}

Export-ModuleMember -Function @('Invoke-AutoUpgradeChildContract')
