#requires -Version 7.0
<#
.SYNOPSIS
    Materialize (or check) the deployed script copy under `$DSH_HOME/auto-upgrade/scripts`.

.DESCRIPTION
    Every operator-facing command in the reports, the skills and the runbooks points at
    `$DSH_HOME/auto-upgrade/scripts`. Nothing used to create that copy: the plugin installer
    does not run package scripts, so the copy was either missing or an old hand-made one.
    A stale copy judges candidates with old gates and reports old reasons — in practice a
    `0.1.5-rc.1` copy was used to verify a `0.2.2-rc.5` candidate while `0.1.5-agent.6` was
    installed.

    This script refreshes the copy from the installed plugin and records the version in
    `.scripts-version`. `-Check` never writes: it reports whether the copy is in sync and
    exits 3 when it is not.

.PARAMETER DshHome
    Target DSH home. Defaults to `-DshHome`, then `$env:DSH_HOME`, then `~/.dsh`.

.PARAMETER SourceRoot
    Plugin `scripts` directory to copy from. Defaults to this script's own directory.

.PARAMETER Force
    Overwrite an existing copy whose recorded version differs from the source version.

.PARAMETER Check
    Report drift only. Exit 0 when in sync, 3 when the copy is missing or stale.

.EXAMPLE
    pwsh -File scripts/Install-AutoUpgradeRuntime.ps1 -Check
.EXAMPLE
    pwsh -File scripts/Install-AutoUpgradeRuntime.ps1 -Force
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$SourceRoot,
    [switch]$Force,
    [switch]$Check,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')

function Write-RuntimeResult {
    param([System.Collections.IDictionary]$Result, [int]$Code)
    $json = ConvertTo-CanonicalJson -Value $Result
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        Write-TextAtomic -Path $OutputPath -Text ($json + "`n")
    }
    Write-Output $json
    exit $Code
}

try {
    $homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
    if (-not $homeResolution.ok) {
        Write-RuntimeResult ([ordered]@{ ok = $false; phase = 'RUNTIME'; status = 'invalid-home'; error = $homeResolution.error }) 1
    }
    $resolvedHome = $homeResolution.path

    $source = if ([string]::IsNullOrWhiteSpace($SourceRoot)) { $PSScriptRoot } else { (Resolve-Path -LiteralPath $SourceRoot -ErrorAction Stop).Path }
    if (-not (Test-Path -LiteralPath (Join-Path $source 'Invoke-AutoUpgradeScan.ps1') -PathType Leaf)) {
        Write-RuntimeResult ([ordered]@{ ok = $false; phase = 'RUNTIME'; status = 'invalid-source'; error = 'source root does not contain the auto-upgrade scripts' }) 1
    }

    # A deployed copy cannot copy over itself. Drift reports tell the operator to rerun the
    # deployed installer with -Force, so take the bytes from the newest installed plugin
    # package instead of failing with "cannot overwrite itself".
    $preState = Get-AutoUpgradeDeploymentState -ScriptRoot $source -DshHome $resolvedHome -ScriptsSourceRoot $source
    if ([string]::Equals($source, [string]$preState.deployedScriptsRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $installed = @(Get-ChildItem -LiteralPath (Join-Path $resolvedHome 'profiles') -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'node_modules\dsh-auto-upgrade\scripts' } |
            Where-Object { Test-Path -LiteralPath (Join-Path $_ 'Invoke-AutoUpgradeScan.ps1') -PathType Leaf })
        if ($installed.Count -gt 0) {
            $source = $installed | Sort-Object {
                $manifestPath = Join-Path (Split-Path -Parent $_) 'package.json'
                if (Test-Path -LiteralPath $manifestPath -PathType Leaf) { (Get-Item -LiteralPath $manifestPath).LastWriteTimeUtc } else { [datetime]::MinValue }
            } -Descending | Select-Object -First 1
        } elseif (-not $Check) {
            Write-RuntimeResult ([ordered]@{
                    ok    = $false
                    phase = 'RUNTIME'
                    status = 'invalid-source'
                    error = "the deployed copy cannot refresh itself and no installed plugin package was found under '$resolvedHome\profiles\*\node_modules\dsh-auto-upgrade'"
                }) 1
        }
    }

    $sourceVersion = $null
    $sourcePackageJson = Join-Path (Split-Path -Parent $source) 'package.json'
    if (Test-Path -LiteralPath $sourcePackageJson -PathType Leaf) {
        $manifest = Get-JsonFile -Path $sourcePackageJson
        if ($null -ne $manifest -and [string]$manifest['name'] -eq 'dsh-auto-upgrade') { $sourceVersion = [string]$manifest['version'] }
    }
    if ([string]::IsNullOrWhiteSpace($sourceVersion)) { $sourceVersion = 'unknown' }

    $state = Get-AutoUpgradeDeploymentState -ScriptRoot $source -DshHome $resolvedHome -ScriptsSourceRoot $source
    # deployedScriptsRoot already names the scripts directory; joining 'scripts' again used to
    # bury the copy one level deeper than the runbooks look.
    $target = $state.deployedScriptsRoot
    $deployRoot = Split-Path -Parent $target
    $markerPath = $state.markerPath

    if ($Check) {
        # -Check answers "is this deployed copy usable as it stands", so a drift is never
        # cancelled by running the check from the package that produced the drift.
        $inSync = -not $state.drifted
        Write-RuntimeResult ([ordered]@{
                ok             = $inSync
                phase          = 'RUNTIME'
                mode           = 'check'
                inSync         = [bool]$inSync
                sourceVersion  = $sourceVersion
                markerVersion  = $state.markerVersion
                installedVersion = $state.installedVersion
                installedVersions = @($state.installedVersions)
                deployedRoot   = $state.deployedScriptsRoot
                driftReason    = $state.driftReason
                remedy         = if ($inSync) { $null } else { "pwsh -File '$($source)/Install-AutoUpgradeRuntime.ps1' -DshHome '$resolvedHome' -Force" }
            }) $(if ($inSync) { 0 } else { 3 })
    }

    if ($state.drifted -and -not $Force -and $state.driftReason -ne 'not-deployed') {
        Write-RuntimeResult ([ordered]@{
                ok           = $false
                phase        = 'RUNTIME'
                status       = 'drift'
                driftReason  = $state.driftReason
                markerVersion = $state.markerVersion
                sourceVersion = $sourceVersion
                error        = 'deployed scripts differ from the source plugin; rerun with -Force after reviewing'
                remedy       = "pwsh -File '$($source)/Install-AutoUpgradeRuntime.ps1' -DshHome '$resolvedHome' -Force"
            }) 2
    }

    New-Item -ItemType Directory -Force -Path (Join-Path $target 'lib') | Out-Null

    $sourceFiles = @(Get-ChildItem -LiteralPath $source -File -Filter '*.ps1') +
        @(Get-ChildItem -LiteralPath (Join-Path $source 'lib') -File -Filter '*.psm1')
    $copied = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $sourceFiles) {
        $relative = [System.IO.Path]::GetRelativePath($source, $file.FullName)
        $destination = Join-Path $target $relative
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
        Copy-Item -LiteralPath $file.FullName -Destination $destination -Force
        $copied.Add($relative)
    }

    # Files that no longer exist in the source are leftovers from an older copy; they are
    # pruned when allowed, and merely reported when the sandbox refuses the delete.
    $leftovers = [System.Collections.Generic.List[string]]::new()
    $pruneError = $null
    foreach ($existing in @(Get-ChildItem -LiteralPath $target -Recurse -File -Include '*.ps1', '*.psm1')) {
        $relative = [System.IO.Path]::GetRelativePath($target, $existing.FullName)
        if ($copied.Contains($relative)) { continue }
        try {
            [System.IO.File]::Delete($existing.FullName)
        } catch {
            $pruneError = $_.Exception.Message
            $leftovers.Add($relative)
        }
    }

    Write-TextAtomic -Path $markerPath -Text ("$sourceVersion $source`n")

    Write-RuntimeResult ([ordered]@{
            ok            = $true
            phase         = 'RUNTIME'
            mode          = 'deploy'
            sourceVersion = $sourceVersion
            deployedRoot  = $target
            files         = @($copied)
            fileCount     = $copied.Count
            leftovers     = @($leftovers)
            pruneError    = $pruneError
            replacesPrevious = [bool]($state.driftReason -and $state.driftReason -ne 'not-deployed')
        }) 0
} catch {
    Write-RuntimeResult ([ordered]@{ ok = $false; phase = 'RUNTIME'; status = 'error'; error = $_.Exception.Message }) 2
}
