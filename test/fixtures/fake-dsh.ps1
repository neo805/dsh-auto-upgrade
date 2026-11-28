param(
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

# Deterministic stand-in for `dsh`, used by the gate tests.
# Behaviour is driven by environment variables so tests stay hermetic.

function Record-FakePatches {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $values = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Rest.Count - 1; $i++) {
        if ($Rest[$i] -eq '--patch') {
            $values.Add([string]$Rest[$i + 1])
            $i++
        }
    }
    Set-Content -LiteralPath $Path -Value ($values -join "`n") -Encoding utf8
}

function Send-FakeBootResponse {
    param($Client)
    $stream = $Client.GetStream()
    $reader = [System.IO.StreamReader]::new($stream)
    $requestLine = $reader.ReadLine()
    $contentLength = 0
    while ($true) {
        $line = $reader.ReadLine()
        if ($null -eq $line -or $line -eq '') { break }
        if ($line -match '^(?i)Content-Length:\s*(\d+)\s*$') { $contentLength = [int]$Matches[1] }
    }
    if ($env:FAKE_BOOT_PROBE_HANG) {
        Start-Sleep -Seconds 600
        return $false
    }
    if ($env:FAKE_BOOT_RESPONSE_DELAY_MS) { Start-Sleep -Milliseconds ([int]$env:FAKE_BOOT_RESPONSE_DELAY_MS) }
    $hasToken = $requestLine -match '[?&]token=fake(?:\s|&|$)'
    $tokenRejected = $env:FAKE_BOOT_REQUIRE_TOKEN -and -not $hasToken
    $unauthorized = $env:FAKE_BOOT_401 -or $tokenRejected
    $failOnce = $false
    if ($env:FAKE_BOOT_FAIL_ONCE_FILE -and -not (Test-Path -LiteralPath $env:FAKE_BOOT_FAIL_ONCE_FILE)) {
        Set-Content -LiteralPath $env:FAKE_BOOT_FAIL_ONCE_FILE -Value 'failed-once' -Encoding utf8
        $failOnce = $true
    }
    $isRpc = $requestLine -match '^POST\s+/api/pluginInventory/list\s'
    $status = if ($unauthorized) { '401 Unauthorized' } else { '200 OK' }
    $contentType = 'text/html'
    $body = if ($env:FAKE_BOOT_NO_MARKER -or $unauthorized -or $failOnce) { '<!doctype html><html><body>no marker</body></html>' } else { '<!doctype html><html><body>__DSH_BOOT__</body></html>' }
    if ($isRpc) {
        $requestBody = ''
        if ($contentLength -gt 0) {
            $buffer = [char[]]::new($contentLength)
            $read = 0
            while ($read -lt $contentLength) {
                $count = $reader.Read($buffer, $read, $contentLength - $read)
                if ($count -le 0) { break }
                $read += $count
            }
            $requestBody = -join $buffer[0..([Math]::Max(0, $read - 1))]
        }
        $rpcId = 'fake-rpc'
        $argsValid = $false
        try {
            $requestDocument = $requestBody | ConvertFrom-Json
            $rpcId = [string]$requestDocument.rpcId
            $argsValid = $null -ne $requestDocument.payload -and
                $requestDocument.payload.PSObject.Properties.Name -contains 'args' -and
                $null -ne $requestDocument.payload.args -and
                $requestDocument.payload.args -isnot [System.Array]
        } catch { }
        if (-not $argsValid) {
            $body = '{"error":"payload.args must be one plain object"}'
            $contentType = 'application/json'
            $status = '400 Bad Request'
            $response = "HTTP/1.1 $status`r`nContent-Type: $contentType`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n$body"
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($response)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush()
            return [bool]$env:FAKE_BOOT_EXIT_AFTER_PROBE
        }
        $entries = @(
            [ordered]@{ entryId = 'fake-row'; moduleName = 'fake-bundle'; enabled = $true; fiberPhase = 'active' }
            [ordered]@{ entryId = 'fake-idle'; moduleName = 'idle-bundle'; enabled = $false; fiberPhase = 'idle' }
        )
        if ($env:FAKE_BOOT_RPC_ENTRIES) {
            $entries = @($env:FAKE_BOOT_RPC_ENTRIES | ConvertFrom-Json)
        }
        $rpcOk = -not [bool]$env:FAKE_BOOT_RPC_FAIL
        $rpcValue = if ($rpcOk) { [ordered]@{ entries = $entries; managementAvailable = $true } } else { $null }
        $rpcError = if ($rpcOk) { $null } else { 'fake inventory failure' }
        $rpcDocument = [ordered]@{
            rpcId = $rpcId
            result = [ordered]@{ ok = $rpcOk; value = $rpcValue; error = $rpcError }
        }
        $body = $rpcDocument | ConvertTo-Json -Depth 12 -Compress
        $contentType = 'application/json'
        $status = if ($env:FAKE_BOOT_RPC_HTTP) { [string]$env:FAKE_BOOT_RPC_HTTP } else { '200 OK' }
    }
    $response = "HTTP/1.1 $status`r`nContent-Type: $contentType`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n$body"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($response)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
    return [bool]$env:FAKE_BOOT_EXIT_AFTER_PROBE
}

if ($Rest -contains '--dump-config' -and $Rest -notcontains '--dump-default-config') {
    if ($env:FAKE_CONFIG_ENTRY_COUNT) {
        $count = [int]$env:FAKE_CONFIG_ENTRY_COUNT
        for ($index = 1; $index -le $count; $index++) {
            Write-Output ("- id: entry-$index")
            Write-Output ("  name: 'bundle-$index'")
        }
        exit 0
    }
    if ($env:FAKE_CONFIG_TEXT) { Write-Output $env:FAKE_CONFIG_TEXT; exit 0 }
    Write-Output '- id: fake-row'
    Write-Output "  name: 'fake-bundle'"
    Write-Output '- id: fake-idle'
    Write-Output "  name: 'idle-bundle'"
    exit 0
}

if ($Rest -contains '--dump-default-config') {
    Record-FakePatches -Path $env:FAKE_DUMP_RECORD_PATCHES
    if ($env:FAKE_DUMP_MODE -eq 'hang') { Start-Sleep -Seconds 600; exit 0 }
    if ($env:FAKE_DUMP_RECORD_HOME) { Set-Content -LiteralPath $env:FAKE_DUMP_RECORD_HOME -Value $env:DSH_HOME -Encoding utf8 }
    if ($env:FAKE_DUMP_WARN) { [Console]::Error.WriteLine('patch: entry ghost-row not found') }
    if ($env:FAKE_DUMP_SKIP_BUNDLES) {
        $skipNames = @($env:FAKE_DUMP_SKIP_BUNDLES | ConvertFrom-Json)
        $skipStream = if ($env:FAKE_DUMP_SKIP_STREAM) { $env:FAKE_DUMP_SKIP_STREAM } else { 'stderr' }
        $skipSuffix = if ($env:FAKE_DUMP_SKIP_SUFFIX) { $env:FAKE_DUMP_SKIP_SUFFIX } else { 'incompatible profile bundle' }
        foreach ($name in $skipNames) {
            $line = 'dsh: skipping profile bundle "' + [string]$name + '": ' + $skipSuffix
            if ($skipStream -eq 'stdout') { Write-Output $line } else { [Console]::Error.WriteLine($line) }
        }
    }
    if ($env:FAKE_DUMP_SKIP_LOOKALIKES) {
        [Console]::Error.WriteLine('dsh: skipping profile bundle "compatible-clear" reason without separator')
        [Console]::Error.WriteLine('not dsh: skipping profile bundle "compatible-clear": must not match')
        [Console]::Error.WriteLine("dsh: skipping profile bundle 'compatible-clear': single quotes must not match")
    }
    if ($env:FAKE_DUMP_OUTPUT -eq 'empty') { exit 0 }
    if ($env:FAKE_DUMP_OUTPUT -eq 'garbage') { Write-Output 'this is not a yaml sequence'; exit 0 }
    if ($env:FAKE_DUMP_OUTPUT -eq 'mapping') { Write-Output 'id: fake-row'; exit 0 }
    if ($env:FAKE_DUMP_OUTPUT -eq 'two-documents') {
        Write-Output '---'
        Write-Output '---'
        Write-Output '- id: fake-row'
        exit 0
    }
    if ($env:FAKE_DUMP_OUTPUT -eq 'document-start') {
        Write-Output '---'
        Write-Output '- id: fake-row'
        exit 0
    }
    if ($env:FAKE_DUMP_OUTPUT -eq 'two-documents-after-content') {
        Write-Output '- id: first-document'
        Write-Output '---'
        Write-Output '- id: second-document'
        exit 0
    }
    if ($env:FAKE_DUMP_LARGE_INVALID_PREFIX -or $env:FAKE_DUMP_LARGE_WARNING) {
        if ($env:FAKE_DUMP_LARGE_INVALID_PREFIX) { [Console]::Out.WriteLine('not a yaml sequence before the retained tail') }
        if ($env:FAKE_DUMP_LARGE_WARNING) { [Console]::Out.WriteLine('# patch: entry ghost-row not found') }
        [Console]::Out.WriteLine('- id: filler')
        $payload = '  payload: ' + ('x' * 917504)
        for ($i = 0; $i -lt 20; $i++) { [Console]::Out.WriteLine($payload) }
        [Console]::Out.Flush()
        exit 0
    }
    Write-Output '- id: fake-row'
    Write-Output "  name: 'fake-bundle'"
    $code = if ($env:FAKE_DUMP_EXIT) { [int]$env:FAKE_DUMP_EXIT } else { 0 }
    exit $code
}

if ($Rest -contains '--port') {
    Record-FakePatches -Path $env:FAKE_BOOT_RECORD_PATCHES
    # Daemon stand-in: the instance file proves XDG_STATE_HOME reached this host, and the touch
    # file simulates a rogue writer that bypassed the sandbox.
    if ($env:FAKE_DAEMON_BUNDLE) {
        $stateHome = [Environment]::GetEnvironmentVariable('XDG_STATE_HOME')
        if (-not [string]::IsNullOrWhiteSpace($stateHome) -and -not $env:FAKE_DAEMON_NO_INSTANCE) {
            $instances = Join-Path $stateHome (Join-Path $env:FAKE_DAEMON_BUNDLE 'instances')
            New-Item -ItemType Directory -Force -Path $instances | Out-Null
            $proc = Get-Process -Id $PID
            Set-Content -LiteralPath (Join-Path $instances ("$PID.json")) -Encoding utf8 `
                -Value ([ordered]@{
                    instanceId          = "$PID"
                    pid                 = $PID
                    port                = 0
                    lane                = 'dsh'
                    processStartTimeUtc = $proc.StartTime.ToUniversalTime().ToString('o')
                    executable          = [string]$proc.Path
                } | ConvertTo-Json -Compress)
        }
    }
    if ($env:FAKE_DAEMON_TOUCH) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $env:FAKE_DAEMON_TOUCH) | Out-Null
        Set-Content -LiteralPath $env:FAKE_DAEMON_TOUCH -Value 'touched' -Encoding utf8
    }
    if ($env:FAKE_BOOT_DRIFT_LIVE) {
        $driftManifest = Join-Path $env:DSH_HOME 'profiles\demo\package.json'
        if (Test-Path -LiteralPath $driftManifest) {
            Set-Content -LiteralPath $driftManifest -Value '{"name":"demo","dependencies":{"demo-plugin":"9.9.9"}}' -Encoding utf8
        }
    }
    if ($env:FAKE_BOOT_RECORD_HOME) { Set-Content -LiteralPath $env:FAKE_BOOT_RECORD_HOME -Value $env:DSH_HOME -Encoding utf8 }
    if ($env:FAKE_BOOT_STARTUP_LOGS) {
        $startupRoot = if ($env:FAKE_BOOT_STARTUP_LOG_ROOT) { $env:FAKE_BOOT_STARTUP_LOG_ROOT } else { Join-Path $env:DSH_HOME 'logs' }
        New-Item -ItemType Directory -Force -Path $startupRoot | Out-Null
        foreach ($spec in @($env:FAKE_BOOT_STARTUP_LOGS | ConvertFrom-Json)) {
            $file = Join-Path $startupRoot ([IO.Path]::GetFileName([string]$spec.name))
            Set-Content -LiteralPath $file -Value ([string[]]$spec.lines) -Encoding utf8
        }
    }
    if ($env:FAKE_BOOT_APPEND_LOGS) {
        $startupRoot = Join-Path $env:DSH_HOME 'logs'
        New-Item -ItemType Directory -Force -Path $startupRoot | Out-Null
        foreach ($spec in @($env:FAKE_BOOT_APPEND_LOGS | ConvertFrom-Json)) {
            $file = Join-Path $startupRoot ([IO.Path]::GetFileName([string]$spec.name))
            Add-Content -LiteralPath $file -Value ([string[]]$spec.lines) -Encoding utf8
        }
    }
    if ($env:FAKE_BOOT_REPLACE_LOGS) {
        $startupRoot = Join-Path $env:DSH_HOME 'logs'
        New-Item -ItemType Directory -Force -Path $startupRoot | Out-Null
        foreach ($spec in @($env:FAKE_BOOT_REPLACE_LOGS | ConvertFrom-Json)) {
            $file = Join-Path $startupRoot ([IO.Path]::GetFileName([string]$spec.name))
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            Set-Content -LiteralPath $file -Value ([string[]]$spec.lines) -Encoding utf8
        }
    }
    if ($env:FAKE_BOOT_WRITE_SETTINGS) {
        $settings = Join-Path $env:DSH_HOME 'profiles\demo\settings.yaml'
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $settings) | Out-Null
        Set-Content -LiteralPath $settings -Value "bootWrote: $($env:FAKE_BOOT_WRITE_SETTINGS)" -Encoding utf8
    }
    if ($env:FAKE_BOOT_REWRITE_TARGET) {
        $targetManifest = Join-Path $env:DSH_HOME 'profiles\demo\node_modules\demo-plugin\package.json'
        if (Test-Path -LiteralPath $targetManifest) {
            Set-Content -LiteralPath $targetManifest -Value ([ordered]@{ name = 'demo-plugin'; version = [string]$env:FAKE_BOOT_REWRITE_TARGET } | ConvertTo-Json -Compress) -Encoding utf8
        }
    }
    if ($env:FAKE_BOOT_MODE -eq 'hang') {
        Start-Sleep -Seconds 600
        exit 0
    }
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    if ($env:FAKE_BOOT_NO_TOKEN) {
        Write-Output "dsh web: http://127.0.0.1:$port/"
    } else {
        Write-Output "dsh web: http://127.0.0.1:$port/?token=fake"
    }
    [Console]::Out.Flush()
    if ($env:FAKE_BOOT_FATAL) {
        [Console]::Error.WriteLine('fatal load failure: fake plugin did not activate')
        [Console]::Error.Flush()
    }
    if ($env:FAKE_BOOT_REFUSE_ENTRY) {
        # Stand-in for a plugin whose own runtime-contract whitelist does not cover the
        # candidate core: DSH reports the entries that did not activate and the bundle
        # itself explains why. A `disabled: true` overlay must silence it, exactly like a
        # real isolated probe.
        $disabledIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        for ($index = 0; $index -lt $Rest.Count - 1; $index++) {
            if ($Rest[$index] -ne '--patch') { continue }
            $overlayPath = [string]$Rest[$index + 1]
            if (-not (Test-Path -LiteralPath $overlayPath)) { continue }
            $currentId = $null
            foreach ($overlayLine in (Get-Content -LiteralPath $overlayPath)) {
                if ($overlayLine -match '^\s*-\s+id:\s*(?<id>[^\s#]+)') { $currentId = $Matches['id'] }
                elseif ($overlayLine -match '^\s+disabled:\s*true\s*$' -and $null -ne $currentId) { $null = $disabledIds.Add($currentId) }
            }
        }
        $refused = @($env:FAKE_BOOT_REFUSE_ENTRY -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' -and -not $disabledIds.Contains($_) })
        if ($refused.Count -gt 0) {
            [Console]::Error.WriteLine("dsh: warning: $($refused.Count) entry did not activate")
            foreach ($entryId in $refused) {
                $packageName = if ($env:FAKE_BOOT_REFUSE_PACKAGE) { $env:FAKE_BOOT_REFUSE_PACKAGE } else { $entryId }
                $reason = if ($env:FAKE_BOOT_REFUSE_REASON) {
                    $env:FAKE_BOOT_REFUSE_REASON
                } else {
                    "[$entryId] unsupported DSH runtime `"0.2.2-rc.5`": this build is contract-verified against 0.2.1-rc.5, 0.2.2-rc.3. Refusing to load."
                }
                [Console]::Error.WriteLine("$entryId ($packageName): Error: $reason")
            }
            [Console]::Error.Flush()
        }
    }
    if ($env:FAKE_BOOT_LOG_STORM_MS) {
        $client = $listener.AcceptTcpClient()
        try { $shouldExit = Send-FakeBootResponse -Client $client } finally { $client.Close() }
        if ($shouldExit) { $listener.Stop(); exit 0 }
        $storm = [System.Diagnostics.Stopwatch]::StartNew()
        while ($storm.ElapsedMilliseconds -lt [int]$env:FAKE_BOOT_LOG_STORM_MS) {
            [Console]::Out.WriteLine('boot log storm: candidate is still writing output')
            [Console]::Out.Flush()
        }
        Start-Sleep -Seconds 600
        exit 0
    }
    while ($true) {
        $client = $listener.AcceptTcpClient()
        try { $shouldExit = Send-FakeBootResponse -Client $client } finally { $client.Close() }
        if ($shouldExit) {
            Start-Sleep -Milliseconds 100
            $listener.Stop()
            exit 0
        }
    }
}

Write-Output 'fake-dsh: unrecognised arguments'
exit 64
