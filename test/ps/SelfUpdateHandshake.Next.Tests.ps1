# N9 M4 FR-9.2: N talks to N+1 only through a bounded CLI/JSON contract.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$entry = Join-Path $PSScriptRoot '..\..\scripts\Invoke-AutoUpgradeContract.ps1'
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.SelfUpdate.psm1'
$fixture = Join-Path $PSScriptRoot '..\fixtures\fake-contract-child.ps1'

function With-Env {
    param([hashtable]$Set, [scriptblock]$Body)
    $saved = @{}
    foreach ($key in $Set.Keys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, [string]$Set[$key])
    }
    try { & $Body } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    }
}

Assert-True (Test-Path -LiteralPath $entry) 'contract-entry: versioned child entrypoint exists'
if (Test-Path -LiteralPath $entry) {
    $valid = Invoke-Script -Arguments @($entry, '--contract-version', '1', '--action', 'handshake')
    Assert-Equal 0 $valid.code "contract-entry: literal GNU-style flags are accepted ($($valid.text))"
    if ($valid.json) {
        $body = $valid.json | ConvertFrom-Json
        Assert-True ([bool]$body.ok) 'contract-entry: handshake succeeds'
        Assert-Equal '1' ([string]$body.contractVersion) 'contract-entry: negotiated version'
        Assert-Equal 'handshake' ([string]$body.action) 'contract-entry: action echo'
        Assert-True (@($body.capabilities) -contains 'automation-rebuild') 'contract-entry: rebuild capability is declared'
    } else {
        Assert-True $false 'contract-entry: one JSON document is emitted'
    }
    $badArg = Invoke-Script -Arguments @($entry, '--contract-version')
    Assert-Equal 3 $badArg.code 'contract-entry: missing value is an argument conflict'
    Assert-Match ([string]$badArg.json) 'CONTRACT_ARGUMENT_INVALID' 'contract-entry: argument failure is structured'
}

Assert-True (Test-Path -LiteralPath $modulePath) 'contract-caller: self-update child adapter module exists'
if (Test-Path -LiteralPath $modulePath) {
    Import-Module $modulePath -Force
    $handshake = Invoke-AutoUpgradeChildContract -CandidateScript $fixture -ContractVersion '1' -Action 'handshake' -TimeoutMs 3000
    Assert-True ([bool]$handshake.ok) "contract-caller: valid N+1 handshake passes ($($handshake.error))"
    Assert-True ([bool]$handshake.canSwitch) 'contract-caller: only a compatible successful handshake can permit switching'

    $mismatch = With-Env @{ FAKE_CONTRACT_VERSION = '2' } {
        Invoke-AutoUpgradeChildContract -CandidateScript $fixture -ContractVersion '1' -Action 'handshake' -TimeoutMs 3000
    }
    Assert-True (-not [bool]$mismatch.ok) 'contract-caller: version mismatch fails'
    Assert-Equal 'CONTRACT_VERSION_MISMATCH' ([string]$mismatch.reasonCode) 'contract-caller: mismatch reason'
    Assert-True (-not [bool]$mismatch.canSwitch) 'contract-caller: mismatch cannot switch'

    $invalid = With-Env @{ FAKE_CONTRACT_MODE = 'invalid' } {
        Invoke-AutoUpgradeChildContract -CandidateScript $fixture -ContractVersion '1' -Action 'handshake' -TimeoutMs 3000
    }
    Assert-True (-not [bool]$invalid.ok) 'contract-caller: malformed JSON fails'
    Assert-Equal 'CONTRACT_OUTPUT_INVALID' ([string]$invalid.reasonCode) 'contract-caller: malformed output reason'
    Assert-True (-not [bool]$invalid.canSwitch) 'contract-caller: malformed output cannot switch'

    $crash = With-Env @{ FAKE_CONTRACT_MODE = 'crash' } {
        Invoke-AutoUpgradeChildContract -CandidateScript $fixture -ContractVersion '1' -Action 'handshake' -TimeoutMs 3000
    }
    Assert-True (-not [bool]$crash.ok) 'contract-caller: candidate crash fails'
    Assert-Equal 'CONTRACT_CHILD_FAILED' ([string]$crash.reasonCode) 'contract-caller: crash reason'
    Assert-True (-not [bool]$crash.canSwitch) 'contract-caller: crash cannot switch'

    $timeout = With-Env @{ FAKE_CONTRACT_MODE = 'slow' } {
        Invoke-AutoUpgradeChildContract -CandidateScript $fixture -ContractVersion '1' -Action 'handshake' -TimeoutMs 200
    }
    Assert-True (-not [bool]$timeout.ok) 'contract-caller: unresponsive candidate fails'
    Assert-Equal 'CONTRACT_TIMEOUT' ([string]$timeout.reasonCode) 'contract-caller: timeout reason'
    Assert-True (-not [bool]$timeout.canSwitch) 'contract-caller: timeout cannot switch'

    $overflow = With-Env @{ FAKE_CONTRACT_MODE = 'capture-overflow' } {
        Invoke-AutoUpgradeChildContract -CandidateScript $fixture -ContractVersion '1' -Action 'handshake' -TimeoutMs 5000
    }
    Assert-True (-not [bool]$overflow.canSwitch) 'N10: valid JSON after an over-budget capture cannot authorize switching'
    Assert-Match ([string]$overflow.error) 'CONFIG_CAPTURE_TRUNCATED' 'N10: capture overflow is reported before JSON success is considered'

    $realContract = $entry
    $versionMismatch = Invoke-AutoUpgradeChildContract -CandidateScript $realContract -ContractVersion '999' -Action 'handshake' -TimeoutMs 5000
    Assert-True (-not [bool]$versionMismatch.canSwitch) 'N10: real Contract version mismatch blocks switching'
    Assert-Equal 'CONTRACT_VERSION_MISMATCH' ([string]$versionMismatch.reasonCode) 'N10: preserve structured version mismatch instead of flattening it to CHILD_FAILED'
    $invalidAction = Invoke-AutoUpgradeChildContract -CandidateScript $realContract -ContractVersion '1' -Action 'invalid-action' -TimeoutMs 5000
    Assert-True (-not [bool]$invalidAction.canSwitch) 'N10: real Contract invalid action blocks switching'
    Assert-Equal 'CONTRACT_ACTION_INVALID' ([string]$invalidAction.reasonCode) 'N10: preserve structured action error instead of flattening it to CHILD_FAILED'

    $source = Get-Content -LiteralPath $modulePath -Raw
    Assert-True ($source -notmatch 'Import-Module\s+.*Candidate') 'contract-caller: N never imports N+1 business modules'
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL self-update-handshake-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS self-update-handshake-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
