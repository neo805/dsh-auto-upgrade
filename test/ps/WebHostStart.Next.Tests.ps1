#requires -Version 7.0
<#
.SYNOPSIS
    Restarting a web host must be windowless and independent of the caller's console.

.DESCRIPTION
    A real upgrade stopped the host, then restarted it with `cmd.exe /c`. That created a
    console window; closing it delivered CTRL_CLOSE_EVENT to the whole process tree and the
    DSH web host died with the window. The launcher must create the host with
    CREATE_NO_WINDOW (one hidden console for cmd -> pwsh -> dsh), capture its URL from a log, prove the port is
    listening, and return a pid the supervisor can stop later.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$script = Join-Path $root 'scripts\Start-AutoUpgradeWebHost.ps1'
$fakeDsh = Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-hoststart-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'profiles\web') | Out-Null
$hostPid = $null

try {
    $run = Invoke-Script -Arguments @(
        $script, '-DshHome', $tmp, '-Profile', 'web',
        '-DshCommand', $fakeDsh, '-TimeoutSeconds', '45'
    ) -TimeoutMs 120000
    $line = (@($run.text -split "`r?`n") | Where-Object { $_ -match '^\{' } | Select-Object -Last 1)
    $payload = if ($line) { $line | ConvertFrom-Json } else { $null }
    Assert-True ($null -ne $payload) 'launcher: prints a JSON result'
    Assert-Equal 0 $run.code 'launcher: exits 0 when the host becomes ready'
    Assert-True ([bool]$payload.ok) 'launcher: ok=true only after the URL is observed'
    Assert-True ([int]$payload.pid -gt 0) 'launcher: returns the host pid'
    Assert-Match ([string]$payload.url) '^http://127\.0\.0\.1:\d+/\?token=<redacted>$' 'launcher: reports a redacted url'
    Assert-True ([int]$payload.port -gt 0) 'launcher: reports the bound port'
    Assert-True (Test-Path -LiteralPath ([string]$payload.log) -PathType Leaf) 'launcher: writes the host log'
    Assert-Match ((Get-Content -LiteralPath ([string]$payload.log) -Raw)) 'dsh web: http://127\.0\.0\.1' 'launcher: the host log carries the announced url'
    $hostPid = [int]$payload.pid
    Assert-True ($null -ne (Get-Process -Id $hostPid -ErrorAction SilentlyContinue)) 'launcher: the host outlives the launcher process'
    $launcherText = Get-Content -LiteralPath (Join-Path $root 'scripts\Start-AutoUpgradeWebHost.ps1') -Raw
    Assert-Match $launcherText 'Register-WebHostAdapterStartedHost' 'launcher: registers the host it started as rollout-owned'
    $wrapper = Get-Process -Id ([int]$payload.pid) -ErrorAction SilentlyContinue
    Assert-True ($null -ne $wrapper) 'launcher: the wrapper process runs'
    if ($null -ne $wrapper) { Assert-Equal 0 ([int]$wrapper.MainWindowHandle) 'launcher: the wrapper console window is hidden' }

    $alive = $false
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $connect = $client.ConnectAsync('127.0.0.1', [int]$payload.port)
        if ($connect.Wait(5000)) { $alive = $client.Connected }
    } catch { $alive = $false } finally { $client.Dispose() }
    Assert-True $alive 'launcher: the detached host actually listens'

    $nowait = Invoke-Script -Arguments @(
        $script, '-DshHome', $tmp, '-Profile', 'web',
        '-DshCommand', $fakeDsh, '-NoWait'
    ) -TimeoutMs 60000
    $nowaitLine = (@($nowait.text -split "`r?`n") | Where-Object { $_ -match '^\{' } | Select-Object -Last 1)
    $nowaitPayload = if ($nowaitLine) { $nowaitLine | ConvertFrom-Json } else { $null }
    Assert-True ($null -ne $nowaitPayload) 'launcher: -NoWait still prints JSON'
    Assert-True ([int]$nowaitPayload.pid -gt 0) 'launcher: -NoWait returns before readiness'
    if ($null -ne $nowaitPayload -and [int]$nowaitPayload.pid -gt 0) {
        $nowaitPid = [int]$nowaitPayload.pid
        & taskkill.exe /PID $nowaitPid /T /F 2>&1 | Out-Null
    }

    $text = Get-Content -LiteralPath $script -Raw
    $starter = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.SelfPromote.psm1') -Raw
    Assert-Match $text 'Start-AutoUpgradeDetachedProcess' 'launcher: reuses the shared detached starter'
    Assert-True ($starter.Contains('CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP')) 'starter: one hidden console for the whole tree'
    Assert-True (-not ($starter -match 'DETACHED_PROCESS\s*\|')) 'starter: not detached (a console-less tree makes pwsh open a visible console)'
    Assert-True ($text.Contains('CREATE_NO_WINDOW')) 'launcher: asks for no console window'
    # AST, not text: the help block legitimately names Start-Process while explaining why it
    # is not used, and a regex would fail on the comment instead of on the code.
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$errors)
    $startProcessCalls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process' }, $true))
    Assert-Equal 0 $startProcessCalls.Count 'launcher: never starts through Start-Process (console inheritance)'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    # The launcher reports the wrapper pid; the fake host is its child, so kill the tree.
    foreach ($candidatePid in @($hostPid, $nowaitPid)) {
        if ($null -ne $candidatePid -and [int]$candidatePid -gt 0) {
            & taskkill.exe /PID ([int]$candidatePid) /T /F 2>&1 | Out-Null
        }
    }
    Start-Sleep -Milliseconds 300
    if (Test-Path -LiteralPath $tmp) {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL web-host-start: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS web-host-start: $($script:Assertions) assertions"
exit 0
