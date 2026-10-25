param(
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

# Deterministic stand-in for `dsh`, used by the gate tests.
# Behaviour is driven by environment variables so tests stay hermetic.

if ($Rest -contains '--dump-default-config') {
    if ($env:FAKE_DUMP_MODE -eq 'hang') { Start-Sleep -Seconds 600; exit 0 }
    if ($env:FAKE_DUMP_RECORD_HOME) { Set-Content -LiteralPath $env:FAKE_DUMP_RECORD_HOME -Value $env:DSH_HOME -Encoding utf8 }
    if ($env:FAKE_DUMP_WARN) { [Console]::Error.WriteLine('patch: entry ghost-row not found') }
    if ($env:FAKE_DUMP_OUTPUT -eq 'empty') { exit 0 }
    if ($env:FAKE_DUMP_OUTPUT -eq 'garbage') { Write-Output 'this is not a yaml sequence'; exit 0 }
    if ($env:FAKE_DUMP_OUTPUT -eq 'mapping') { Write-Output 'id: fake-row'; exit 0 }
    Write-Output '- id: fake-row'
    Write-Output "  name: 'fake-bundle'"
    $code = if ($env:FAKE_DUMP_EXIT) { [int]$env:FAKE_DUMP_EXIT } else { 0 }
    exit $code
}

if ($Rest -contains '--port') {
    if ($env:FAKE_BOOT_WRITE_SETTINGS) {
        $settings = Join-Path $env:DSH_HOME 'profiles\demo\settings.yaml'
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $settings) | Out-Null
        Set-Content -LiteralPath $settings -Value "bootWrote: $($env:FAKE_BOOT_WRITE_SETTINGS)" -Encoding utf8
    }
    if ($env:FAKE_BOOT_MODE -eq 'hang') {
        Start-Sleep -Seconds 600
        exit 0
    }
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    Write-Output "dsh web: http://127.0.0.1:$port/?token=fake"
    [Console]::Out.Flush()
    if ($env:FAKE_BOOT_FATAL) {
        [Console]::Error.WriteLine('fatal load failure: fake plugin did not activate')
        [Console]::Error.Flush()
    }
    while ($true) {
        $client = $listener.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $reader = [System.IO.StreamReader]::new($stream)
            $null = $reader.ReadLine()
            while ($true) {
                $line = $reader.ReadLine()
                if ($null -eq $line -or $line -eq '') { break }
            }
            if ($env:FAKE_BOOT_PROBE_HANG) {
                Start-Sleep -Seconds 600
                continue
            }
            $status = if ($env:FAKE_BOOT_401) { '401 Unauthorized' } else { '200 OK' }
            $body = if ($env:FAKE_BOOT_NO_MARKER -or $env:FAKE_BOOT_401) { '<!doctype html><html><body>no marker</body></html>' } else { '<!doctype html><html><body>__DSH_BOOT__</body></html>' }
            $response = "HTTP/1.1 $status`r`nContent-Type: text/html`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n$body"
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($response)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush()
            if ($env:FAKE_BOOT_EXIT_AFTER_PROBE) {
                Start-Sleep -Milliseconds 100
                $listener.Stop()
                exit 0
            }
        } finally {
            $client.Close()
        }
    }
}

Write-Output 'fake-dsh: unrecognised arguments'
exit 64
