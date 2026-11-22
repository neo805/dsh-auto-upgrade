#requires -Version 7.0
<#
.SYNOPSIS
    Versioned, machine-readable boundary for the next installed auto-upgrade package.

.DESCRIPTION
    This entrypoint deliberately parses GNU-style arguments itself. PowerShell's
    -File parameter binding does not bind `--contract-version`, so relying on
    param([string]$ContractVersion) silently succeeded with no output.

    The caller starts this script as a child process and reads exactly one JSON
    document. This script must not import the next package's business modules.
#>
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$ContractArgs = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ContractVersion = '1'

function Write-ContractResult {
    param([System.Collections.IDictionary]$Body, [int]$ExitCode)
    $json = [ordered]@{
        schemaVersion = 1
        ok = [bool]$Body.ok
        contractVersion = $script:ContractVersion
        action = if ($Body.Contains('action')) { [string]$Body.action } else { $null }
        reasonCode = if ($Body.Contains('reasonCode')) { [string]$Body.reasonCode } else { $null }
        error = if ($Body.Contains('error')) { [string]$Body.error } else { $null }
        capabilities = @($Body.capabilities)
    } | ConvertTo-Json -Depth 8 -Compress
    [Console]::Out.WriteLine($json)
    exit $ExitCode
}

$values = @{}
$index = 0
while ($index -lt $ContractArgs.Count) {
    $name = [string]$ContractArgs[$index]
    if ($name -notin @('--contract-version', '--action')) {
        Write-ContractResult -Body ([ordered]@{
                ok = $false; reasonCode = 'CONTRACT_ARGUMENT_INVALID'
                error = "unknown argument '$name'"; capabilities = @()
            }) -ExitCode 3
    }
    if ($values.ContainsKey($name)) {
        Write-ContractResult -Body ([ordered]@{
                ok = $false; reasonCode = 'CONTRACT_ARGUMENT_INVALID'
                error = "duplicate argument '$name'"; capabilities = @()
            }) -ExitCode 3
    }
    if ($index + 1 -ge $ContractArgs.Count) {
        Write-ContractResult -Body ([ordered]@{
                ok = $false; reasonCode = 'CONTRACT_ARGUMENT_INVALID'
                error = "missing value for '$name'"; capabilities = @()
            }) -ExitCode 3
    }
    $values[$name] = [string]$ContractArgs[$index + 1]
    $index += 2
}

if (-not $values.ContainsKey('--contract-version') -or -not $values.ContainsKey('--action')) {
    Write-ContractResult -Body ([ordered]@{
            ok = $false; reasonCode = 'CONTRACT_ARGUMENT_INVALID'
            error = 'both --contract-version and --action are required'; capabilities = @()
        }) -ExitCode 3
}
if ($values['--contract-version'] -cne $script:ContractVersion) {
    Write-ContractResult -Body ([ordered]@{
            ok = $false; reasonCode = 'CONTRACT_VERSION_MISMATCH'
            error = "this package speaks contract version $($script:ContractVersion), not '$($values['--contract-version'])'"
            action = $values['--action']; capabilities = @()
        }) -ExitCode 3
}
if ($values['--action'] -cne 'handshake') {
    Write-ContractResult -Body ([ordered]@{
            ok = $false; reasonCode = 'CONTRACT_ACTION_INVALID'
            error = "unsupported action '$($values['--action'])'"
            action = $values['--action']; capabilities = @()
        }) -ExitCode 3
}

Write-ContractResult -Body ([ordered]@{
        ok = $true
        action = 'handshake'
        error = $null
        capabilities = @('handshake', 'automation-rebuild')
    }) -ExitCode 0
