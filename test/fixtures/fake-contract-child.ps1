param([Parameter(ValueFromRemainingArguments = $true)][string[]]$ContractArgs)

$parsed = @{}
for ($index = 0; $index -lt $ContractArgs.Count; $index += 2) {
    if ($index + 1 -ge $ContractArgs.Count) { exit 3 }
    $parsed[$ContractArgs[$index]] = $ContractArgs[$index + 1]
}
if ($env:FAKE_CONTRACT_MODE -eq 'crash') { exit 7 }
if ($env:FAKE_CONTRACT_MODE -eq 'invalid') { Write-Output 'not-json'; exit 0 }
if ($env:FAKE_CONTRACT_MODE -eq 'slow') { Start-Sleep -Seconds 10 }
if ($env:FAKE_CONTRACT_MODE -eq 'capture-overflow') { Write-Output (' ' * 1100000) }
$version = if ($env:FAKE_CONTRACT_VERSION) { $env:FAKE_CONTRACT_VERSION } else { $parsed['--contract-version'] }
[ordered]@{
    schemaVersion = 1
    ok = $true
    contractVersion = $version
    action = $parsed['--action']
    capabilities = @('handshake', 'verify', 'promote', 'resume', 'automation-rebuild')
} | ConvertTo-Json -Depth 6 -Compress
exit 0
