#requires -Version 7.0
<#
.SYNOPSIS
    Moves historical upgrade ledgers out of <DshHome>/auto-upgrade so a test run starts clean.
.DESCRIPTION
    Reports, transaction records, shadow candidates, journals and ad-hoc operator scripts are
    evidence, not state. A fresh exercise should not be able to read the previous exercise's
    hand-offs, which is exactly what happened when a 0.17.0 run reused the 0.45.0 notes.

    This script moves that evidence to a dated archive directory and leaves the live control
    files alone: policy.yml, state.json, locks/, scripts/ and .scripts-version stay in place.
    It refuses to run while a transaction is active or non-terminal (use -Force to override)
    and it never deletes anything.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$DshHome = $env:DSH_HOME,
    [string]$Destination,
    [string[]]$Keep = @(),
    [switch]$Force,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

. (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')

function Write-LedgerResult {
    param([System.Collections.IDictionary]$Result, [int]$Code)
    $json = $Result | ConvertTo-Json -Depth 8 -Compress
    if ($OutputPath) { Write-TextAtomic -Path $OutputPath -Text $json }
    Write-Output $json
    exit $Code
}

if ([string]::IsNullOrWhiteSpace($DshHome)) {
    Write-LedgerResult -Code 1 -Result ([ordered]@{ ok = $false; error = 'dsh home is required; pass -DshHome or set DSH_HOME' })
}
$homePath = [System.IO.Path]::GetFullPath($DshHome)
$dataDir = Join-Path $homePath 'auto-upgrade'
if (-not (Test-Path -LiteralPath $dataDir -PathType Container)) {
    Write-LedgerResult -Code 1 -Result ([ordered]@{ ok = $false; error = "auto-upgrade data directory not found: $dataDir" })
}

if ([string]::IsNullOrWhiteSpace($Destination)) {
    $Destination = Join-Path (Join-Path $homePath 'auto-upgrade-archive') (Get-Date -Format 'yyyyMMdd-HHmmss')
}
$destinationRoot = [System.IO.Path]::GetFullPath($Destination)
if ($destinationRoot.TrimEnd('\') -ieq $dataDir.TrimEnd('\') -or
    $destinationRoot.StartsWith($dataDir.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-LedgerResult -Code 1 -Result ([ordered]@{ ok = $false; error = 'destination must be outside the auto-upgrade data directory' })
}

# Refuse while a transaction can still be resumed: moving its record would strand it.
$statePath = Join-Path $dataDir 'state.json'
$state = $null
if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch { $state = $null }
}
$active = if ($state) { [string]$state.activeTransaction } else { '' }
$nonTerminal = @()
$txDir = Join-Path $dataDir 'tx'
if (Test-Path -LiteralPath $txDir -PathType Container) {
    foreach ($file in Get-ChildItem -LiteralPath $txDir -Filter '*.json' -File) {
        try { $record = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json } catch { continue }
        if ([string]$record.phase -notin @('committed', 'rolled-back', 'aborted', 'failed')) { $nonTerminal += $file.Name }
    }
}
if (($active -or $nonTerminal.Count -gt 0) -and -not $Force) {
    Write-LedgerResult -Code 3 -Result ([ordered]@{
            ok             = $false
            error          = 'the ledger still holds a resumable transaction; finish or abort it first (or pass -Force)'
            activeTransaction = $active
            nonTerminal    = $nonTerminal
        })
}

$ledgerDirectories = @(
    'artifacts', 'attestations', 'backups', 'baseline', 'candidates', 'desktop-prepare',
    'desktop-rehearsal', 'install-backups', 'quarantine', 'reports', 'sandbox', 'shadow',
    'snapshots', 'tx', 'web-acceptance', 'biliprep-home'
)
$ledgerFiles = @(
    'journal.jsonl', 'config.json.migrated-*', 'chain-*.ps1', 'probes-*.json', 'PROMOTE-*.md',
    'promote-*.log', 'promote-*.ps1', 'tool-ab-*.json', 'tool-plan-*.json', 'tool-probes.json',
    'web-test-*.ps1', 'restart-web-host.cmd'
)
$keepSet = @{}
foreach ($name in $Keep) { $keepSet[$name] = $true }

$moved = New-Object System.Collections.Generic.List[string]
$skipped = New-Object System.Collections.Generic.List[string]
$kept = New-Object System.Collections.Generic.List[string]

$plan = New-Object System.Collections.Generic.List[object]
foreach ($name in $ledgerDirectories) {
    if ($keepSet.ContainsKey($name)) { $kept.Add($name); continue }
    $path = Join-Path $dataDir $name
    if (Test-Path -LiteralPath $path -PathType Container) { $plan.Add([pscustomobject]@{ Name = $name; Path = $path }) }
}
foreach ($pattern in $ledgerFiles) {
    foreach ($file in Get-ChildItem -LiteralPath $dataDir -Filter $pattern -File -ErrorAction SilentlyContinue) {
        if ($keepSet.ContainsKey($file.Name)) { $kept.Add($file.Name); continue }
        if ($plan | Where-Object { $_.Path -eq $file.FullName }) { continue }
        $plan.Add([pscustomobject]@{ Name = $file.Name; Path = $file.FullName })
    }
}
foreach ($dir in Get-ChildItem -LiteralPath $dataDir -Directory -Filter 'probe-*' -ErrorAction SilentlyContinue) {
    if ($keepSet.ContainsKey($dir.Name)) { $kept.Add($dir.Name); continue }
    if (-not ($plan | Where-Object { $_.Path -eq $dir.FullName })) { $plan.Add([pscustomobject]@{ Name = $dir.Name; Path = $dir.FullName }) }
}
foreach ($dir in Get-ChildItem -LiteralPath $dataDir -Directory -Filter 'chain-*' -ErrorAction SilentlyContinue) {
    if ($keepSet.ContainsKey($dir.Name)) { $kept.Add($dir.Name); continue }
    if (-not ($plan | Where-Object { $_.Path -eq $dir.FullName })) { $plan.Add([pscustomobject]@{ Name = $dir.Name; Path = $dir.FullName }) }
}

foreach ($item in $plan) {
    if (-not $PSCmdlet.ShouldProcess($item.Path, "move to $destinationRoot")) { $skipped.Add($item.Name); continue }
    if (-not (Test-Path -LiteralPath $destinationRoot -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $destinationRoot | Out-Null
    }
    $target = Join-Path $destinationRoot $item.Name
    if (Test-Path -LiteralPath $target) { $target = "$target-" + (Get-Date -Format 'HHmmssfff') }
    try {
        if (Test-Path -LiteralPath $item.Path -PathType Container) {
            [System.IO.Directory]::Move($item.Path, $target)
        } else {
            [System.IO.File]::Move($item.Path, $target)
        }
        $moved.Add($item.Name)
    } catch {
        $skipped.Add("$($item.Name): $($_.Exception.Message)")
    }
}

Write-LedgerResult -Code 0 -Result ([ordered]@{
        ok          = $true
        status      = if ($skipped.Count -gt 0 -and $moved.Count -eq 0) { 'skipped' } else { 'archived' }
        dataRoot    = $dataDir
        destination = $destinationRoot
        moved       = @($moved)
        skipped     = @($skipped)
        kept        = @($kept)
    })
