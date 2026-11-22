#Requires -Version 7.4
# N10 red-first: the production Registry -> Invoke-AutoUpgradeDistTagQuery path must honor
# a sub-second request budget instead of rounding it up to Invoke-RestMethod's one second.
# A synchronized loopback child supplies delayed responses; no query wall-clock assertion is used.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$scanPath = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Registry.psm1') -Force

$tokens = $null
$parseErrors = $null
$scanAst = [System.Management.Automation.Language.Parser]::ParseFile($scanPath, [ref]$tokens, [ref]$parseErrors)
Assert-Equal 0 @($parseErrors).Count 'N10 deadline: production Scan parses'
$queryAst = $scanAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Invoke-AutoUpgradeDistTagQuery'
    }, $true)
Assert-True ($null -ne $queryAst) 'N10 deadline: production dist-tag query function exists'
if ($null -ne $queryAst) {
    . ([scriptblock]::Create($queryAst.Extent.Text))
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-n10-registry-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$serverProcess = $null
try {
    $serverScript = Join-Path $tmp 'loopback-server.ps1'
    # The child answers every connection with the same delayed body. It keeps listening so the
    # fixture can prove the happy path (request really reaches loopback and is parsed) with a
    # generous budget, and still observe the sub-second budget case afterwards.
    @'
param([Parameter(Mandatory = $true)][string]$StateDir)
$ErrorActionPreference = 'Stop'
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$client = $null
$stopPath = Join-Path $StateDir 'stop.txt'
$served = 0
# Each response lags the request by 600 ms: far above the 1 ms budget under test, well under
# the defective whole-second floor that Invoke-RestMethod used to impose.
$delayMs = 600
try {
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    [System.IO.File]::WriteAllText((Join-Path $StateDir 'ready.txt'), [string]$port)
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(120)
    while (-not (Test-Path -LiteralPath $stopPath) -and [DateTimeOffset]::UtcNow -lt $deadline) {
        if (-not $listener.Pending()) {
            Start-Sleep -Milliseconds 10
            continue
        }
        $client = $listener.AcceptTcpClient()
        $served++
        [System.IO.File]::WriteAllText((Join-Path $StateDir 'request-received.txt'), [string]$served)
        # A budget that expires mid-flight aborts the connection; that is the behaviour under
        # test, not a fixture failure, so one aborted response must not stop the listener.
        $reader = $null
        try {
            $stream = $client.GetStream()
            $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
            while ($true) {
                $line = $reader.ReadLine()
                if ($null -eq $line -or $line.Length -eq 0) { break }
            }
            Start-Sleep -Milliseconds $delayMs
            $body = [System.Text.Encoding]::UTF8.GetBytes('{"latest":"1.2.3"}')
            $header = [System.Text.Encoding]::ASCII.GetBytes(
                "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n")
            $stream.Write($header, 0, $header.Length)
            $stream.Write($body, 0, $body.Length)
            $stream.Flush()
            [System.IO.File]::WriteAllText((Join-Path $StateDir 'response-sent.txt'), [string]$served)
        } catch {
            [System.IO.File]::WriteAllText((Join-Path $StateDir 'response-aborted.txt'), $_.Exception.Message)
        } finally {
            if ($null -ne $reader) { $reader.Dispose() }
            $client.Dispose()
            $client = $null
        }
    }
} finally {
    if ($null -ne $client) { $client.Dispose() }
    $listener.Stop()
}
'@ | Set-Content -LiteralPath $serverScript -Encoding utf8

    $serverArguments = @('-NoProfile', '-File', (ConvertTo-ProcessArgument $serverScript),
        '-StateDir', (ConvertTo-ProcessArgument $tmp)) -join ' '
    $serverProcess = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList $serverArguments `
        -PassThru -NoNewWindow
    $readyPath = Join-Path $tmp 'ready.txt'
    $readyDeadline = [DateTimeOffset]::UtcNow.AddSeconds(10)
    while (-not (Test-Path -LiteralPath $readyPath) -and -not $serverProcess.HasExited -and
        [DateTimeOffset]::UtcNow -lt $readyDeadline) {
        Start-Sleep -Milliseconds 20
    }
    Assert-True (Test-Path -LiteralPath $readyPath) 'N10 deadline: loopback child is ready before the query'
    if (-not (Test-Path -LiteralPath $readyPath)) { throw 'loopback child did not publish its listening port' }

    $port = [int](Get-Content -LiteralPath $readyPath -Raw).Trim()
    $loopbackUri = "http://127.0.0.1:$port/-/package/demo-plugin/dist-tags"

    # Happy path first: a generous budget must reach loopback, read the body and parse the tag.
    # This is what makes the budget case below about timing rather than about a dead endpoint.
    $probe = Invoke-AutoUpgradeDistTagQuery -Registry 'loopback' -Uri $loopbackUri -TimeoutMs 5000
    Assert-Equal '1.2.3' ([string]$probe.latest) 'N10 deadline: the production HTTP query reaches loopback and parses the tag'
    Assert-True ((Test-Path -LiteralPath (Join-Path $tmp 'request-received.txt')) -and
        (Test-Path -LiteralPath (Join-Path $tmp 'response-sent.txt'))) `
        'N10 deadline: the loopback child observed a complete request/response exchange'

    $script:N10LoopbackUri = $loopbackUri
    # Freeze the scheduler clock until the production HTTP query has actually started. Otherwise
    # PowerShell setup itself can consume the tiny budget before any request and vacuously pass.
    $script:N10RegistryNow = [DateTimeOffset]::Parse('2026-11-23T00:00:00Z')
    $querier = {
        param($RegistryName, $Uri, $TimeoutMs)
        try {
            # Registry supplies its production registry name and remaining millisecond budget;
            # only the destination is redirected to the hermetic loopback child.
            Invoke-AutoUpgradeDistTagQuery -Registry $RegistryName -Uri $script:N10LoopbackUri -TimeoutMs $TimeoutMs
        } finally {
            # After either timeout or success, the shared deadline is over and no mirror may start.
            $script:N10RegistryNow = $script:N10RegistryNow.AddMilliseconds(2)
        }
    }
    $result = @(Invoke-AutoUpgradeRegistryScan -Packages @('demo-plugin') -BudgetMs 1 `
            -NowUtc { $script:N10RegistryNow } -RegistryQuerier $querier)[0]
    $returnedBeforeResponse = -not (Test-Path -LiteralPath (Join-Path $tmp 'response-sent.txt') -PathType Leaf) -or
        [int](Get-Content -LiteralPath (Join-Path $tmp 'response-sent.txt') -Raw).Trim() -lt 2

    Assert-True $returnedBeforeResponse `
        'N10 deadline: a 1 ms budget returns before the delayed loopback response instead of waiting up to 1 s'
    Assert-Equal $null $result.selectedRegistry 'N10 deadline: a 600 ms response cannot satisfy a 1 ms budget'
    Assert-Equal 'REGISTRY_BUDGET_EXHAUSTED' ([string]$result.reasonCode) `
        'N10 deadline: Registry reports budget exhaustion after the real query times out'
    Assert-Equal 1 @($result.attempts).Count 'N10 deadline: expired total budget prevents a mirror attempt'
    Assert-True (-not [bool]$result.attempts[0].ok) 'N10 deadline: timed-out primary attempt is not recorded as success'
} catch {
    Assert-True $false "N10 deadline fixture/query threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)"
} finally {
    if (Test-Path -LiteralPath $tmp) {
        Set-Content -LiteralPath (Join-Path $tmp 'stop.txt') -Value '1' -Encoding utf8 -ErrorAction SilentlyContinue
        if ($null -ne $serverProcess -and -not $serverProcess.HasExited) {
            $null = $serverProcess.WaitForExit(5000)
            if (-not $serverProcess.HasExited) { $serverProcess.Kill() }
        }
        Get-ChildItem -LiteralPath $tmp -File -Recurse | Remove-Item -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmp -Force -Recurse -ErrorAction SilentlyContinue
    }
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL n10-registry-deadline: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS n10-registry-deadline: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
