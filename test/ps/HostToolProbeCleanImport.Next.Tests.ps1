#requires -Version 7.0
<#
.SYNOPSIS
    The host probe module must work when it is the only module a session imports.
.DESCRIPTION
    DSH imports exactly one module per script. `AutoUpgrade.ToolProbe.psm1` imports
    `AutoUpgrade.Core.psm1` inside its own module scope, and that import does not propagate
    to a sibling module: a real 0.17.0 upgrade run failed with
    `术语 'Resolve-AutoUpgradeExecutableShim' 不会被识别` before any probe host started.
    So this test spawns a clean pwsh, imports only HostToolProbe.psm1, and resolves a .cmd shim.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$module = Join-Path $root 'scripts\lib\AutoUpgrade.HostToolProbe.psm1'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-clean-import-' + [guid]::NewGuid().ToString('n'))

try {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $shim = Join-Path $tmp 'dsh.cmd'
    Set-Content -LiteralPath $shim -Value '@echo off' -Encoding ascii

    $probe = @'
param([string]$Module, [string]$Shim)
$ErrorActionPreference = 'Stop'
Import-Module $Module
# Deliberately no other imports: this mirrors how a DSH script loads one module.
# Run inside the module scope, where a session that imported only this module must still see
# Core's shim resolver (the exact call that failed in the real run).
$moduleObject = Get-Module AutoUpgrade.HostToolProbe
$resolved = & $moduleObject { param($shimPath) Resolve-AutoUpgradeHostProbeExecutable -DshCommand $shimPath } $Shim
Write-Output ("RESOLVED=" + $resolved)
'@
    $probePath = Join-Path $tmp 'probe.ps1'
    Set-Content -LiteralPath $probePath -Value $probe -Encoding utf8

    $run = Invoke-Script -Arguments @($probePath, $module, $shim)
    Assert-Equal 0 $run.code "clean session import completes ($($run.text))"
    Assert-Match ([string]$run.text) 'RESOLVED=.*dsh\.cmd' 'the shim is resolved from a clean session'

    # A second assertion on the module source, so a future refactor cannot drop the sibling
    # import again while the resolver happens to stay reachable through another path.
    $source = Get-Content -LiteralPath $module -Raw
    Assert-True ($source -match "Import-Module[^\r\n]*AutoUpgrade\.Core\.psm1") 'HostToolProbe imports Core in its own scope'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    if (Test-Path -LiteralPath $tmp) { try { [System.IO.Directory]::Delete($tmp, $true) } catch { } }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL host-tool-probe-clean-import: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS host-tool-probe-clean-import: $($script:Assertions) assertions"
exit 0
