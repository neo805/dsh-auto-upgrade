#requires -Version 7.0
<#
.SYNOPSIS
    Starting the Web host must never hand a .ps1 shim to ShellExecute.
.DESCRIPTION
    `Get-Command dsh` prefers `dsh.ps1` on this machine. Passing that path to Start-Process
    makes PowerShell use ShellExecute, which raises the Windows "choose an app" dialog when
    .ps1 has no association. The adapter must normalise to the sibling .cmd/.exe first, exactly
    like the Gates and the host probe already do.
#>

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.WebHostAdapter.psm1'
Import-Module $modulePath -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-whcmd-' + [guid]::NewGuid().ToString('n'))
try {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $ps1 = Join-Path $tmp 'dsh.ps1'
    $cmd = Join-Path $tmp 'dsh.cmd'
    Set-Content -LiteralPath $ps1 -Value '# shim' -Encoding utf8
    Set-Content -LiteralPath $cmd -Value '@echo off' -Encoding ascii

    $resolved = Resolve-AutoUpgradeWebHostCommand -DshCommand $ps1
    Assert-True ($resolved.EndsWith('dsh.cmd', [System.StringComparison]::OrdinalIgnoreCase)) "a .ps1 shim resolves to its .cmd sibling (got $resolved)"
    Assert-True (-not $resolved.EndsWith('.ps1', [System.StringComparison]::OrdinalIgnoreCase)) 'the .ps1 path is never returned'

    $exe = Join-Path $tmp 'dsh.exe'
    Set-Content -LiteralPath $exe -Value '' -Encoding ascii
    Assert-Equal $exe (Resolve-AutoUpgradeWebHostCommand -DshCommand $exe) 'an executable path stays unchanged'

    # A bare command name is resolved through the command table first.
    $resolvedName = Resolve-AutoUpgradeWebHostCommand -DshCommand 'dsh.cmd'
    Assert-True ($resolvedName.EndsWith('dsh.cmd', [System.StringComparison]::OrdinalIgnoreCase)) "a bare name resolves to the shim (got $resolvedName)"

    $source = Get-Content -LiteralPath $modulePath -Raw
    Assert-Match $source 'Start-Process -FilePath \(Resolve-AutoUpgradeWebHostCommand -DshCommand \$DshCommand\)' 'StartHost normalises the command before starting it'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($modulePath, [ref]$null, [ref]$null)
    $startCalls = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process'
            }, $true))
    Assert-True ($startCalls.Count -ge 1) 'the module still starts the host through Start-Process internally'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    if (Test-Path -LiteralPath $tmp) { try { [System.IO.Directory]::Delete($tmp, $true) } catch { } }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL web-host-command: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS web-host-command: $($script:Assertions) assertions"
exit 0
