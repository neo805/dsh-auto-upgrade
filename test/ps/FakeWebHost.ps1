# Controlled local HTTP fixture for WebHostLifecycle.Tests.ps1.
# This is not dsh and performs no upgrade, plugin load, file mutation or Desktop access.
$ErrorActionPreference = 'Stop'
$fixtureHome = $env:DSH_HOME
$controlPath = Join-Path $fixtureHome 'fake-host-control.json'
$control = Get-Content -LiteralPath $controlPath -Raw | ConvertFrom-Json
$token = [string]$control.token
if ([string]::IsNullOrWhiteSpace($token)) { $token = 'controlled-web-token-sentinel' }

if ([bool]$control.stderrOnly) {
    [Console]::Error.WriteLine("boot failed token=$token Cookie: session=$token profile=$fixtureHome\profiles\$env:DSH_PROFILE")
    exit 2
}

$tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$tcp.Start()
$port = ([System.Net.IPEndPoint]$tcp.LocalEndpoint).Port
$tcp.Stop()
$http = [System.Net.HttpListener]::new()
$http.Prefixes.Add("http://127.0.0.1:$port/")
$http.Start()
$url = "http://127.0.0.1:$port/?token=$token"
$startRecord = @{
    pid = $PID
    version = [string]$env:FAKE_CORE_VERSION
    profile = [string]$env:DSH_PROFILE
    port = $port
}
$startLine = ($startRecord | ConvertTo-Json -Compress)
[System.IO.File]::AppendAllText((Join-Path $fixtureHome 'fake-host-starts.jsonl'), $startLine + [Environment]::NewLine)
[Console]::WriteLine($url)
[Console]::Out.Flush()

$deadline = [datetime]::UtcNow.AddSeconds(120)
try {
    while ([datetime]::UtcNow -lt $deadline) {
        if ([string]$control.stopAttemptFile -and (Test-Path -LiteralPath ([string]$control.stopAttemptFile))) { break }
        if ([string]$control.stopFile -and (Test-Path -LiteralPath ([string]$control.stopFile))) { break }
        $task = $http.GetContextAsync()
        while (-not $task.Wait(100)) {
            if ([string]$control.stopAttemptFile -and (Test-Path -LiteralPath ([string]$control.stopAttemptFile))) { break }
            if ([datetime]::UtcNow -ge $deadline) { break }
        }
        if ([string]$control.stopAttemptFile -and (Test-Path -LiteralPath ([string]$control.stopAttemptFile))) { break }
        if ([datetime]::UtcNow -ge $deadline) { break }
        $context = $task.Result
        $request = $context.Request
        $response = $context.Response
        try {
            if ($request.HttpMethod -eq 'POST' -and $request.Url.AbsolutePath -eq '/api/pluginInventory/list') {
                if ([bool]$control.failProbe) {
                    $response.StatusCode = 500
                    $body = [Text.Encoding]::UTF8.GetBytes("controlled RPC failure token=$token path=$fixtureHome")
                    $response.ContentType = 'text/plain'
                } else {
                    $reader = [System.IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
                    try { $requestText = $reader.ReadToEnd() } finally { $reader.Dispose() }
                    $rpcId = $null
                    try { $rpcId = ($requestText | ConvertFrom-Json).rpcId } catch { }
                    $entries = @($control.entries | ForEach-Object {
                        @{
                            entryId = [string]$_.entryId
                            moduleName = [string]$_.moduleName
                            enabled = [bool]$_.enabled
                            fiberPhase = [string]$_.fiberPhase
                        }
                    })
                    $document = @{ rpcId = $rpcId; result = @{ ok = $true; value = @{ entries = $entries } } }
                    $body = [Text.Encoding]::UTF8.GetBytes(($document | ConvertTo-Json -Compress -Depth 10))
                    $response.StatusCode = 200
                    $response.ContentType = 'application/json'
                    $response.Headers.Set('Set-Cookie', "dsh_boot=$token; HttpOnly")
                }
            } else {
                $response.StatusCode = 200
                $body = [Text.Encoding]::UTF8.GetBytes('controlled web fixture')
                $response.ContentType = 'text/plain'
            }
            $response.ContentLength64 = $body.Length
            $response.OutputStream.Write($body, 0, $body.Length)
        } finally {
            $response.OutputStream.Dispose()
            $response.Close()
        }
    }
} finally {
    $http.Stop()
    $http.Close()
}
exit 0
