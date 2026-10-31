# R14: readiness must fail closed on stale/unreadable facts and share preview/apply rules.
# Run: pwsh -File test/ps/ReadinessContract.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1') -Force
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-readiness-contract-' + [guid]::NewGuid().ToString('n'))
$hostDescriptor = [pscustomobject]@{
    executable = 'C:\fixture\dsh.cmd'; version = '0.2.1-rc.2'; source = 'fixture'
    packageJson = 'C:\fixture\dsh\package.json'; packageRoot = 'C:\fixture\dsh'
    nodeModulesRoot = 'C:\fixture'; node = 'C:\fixture\node.exe'; pnpm = 'C:\fixture\pnpm.mjs'
}

function New-ContractFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('verified', 'failed', 'committed', 'rolled-back')][string]$Phase,
        [switch]$ForeignLive,
        [switch]$RemoveCandidate
    )
    $homeDir = Join-Path $tmp $Name
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data "shadow\$Name\home\profiles\demo"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-31T00:00:00.000+00:00' -TxnId $Name
    $record.phase = $Phase
    Write-TextAtomic -Path $record.recordPath -Text ((ConvertTo-CanonicalJson -Value $record) + "`n")
    if ($RemoveCandidate) { Remove-Item -LiteralPath $candidate -Recurse -Force }
    if ($ForeignLive) { Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"foreign"}' -Encoding utf8 }
    return [pscustomobject]@{ Home = $homeDir; Data = $data; Live = $live; Candidate = $candidate; Record = $record }
}

function Invoke-ContractReadiness {
    param($Fixture, [string]$Action, [bool]$Preview = $false, [bool]$Apply = $false)
    $result = $null
    $error = $null
    try {
        $result = Get-AutoUpgradeReadiness -Action $Action -DshHome $Fixture.Home -Record $Fixture.Record `
            -HostDescriptor $hostDescriptor -Preview $Preview -ApplyAuthorized $Apply
    } catch {
        $error = $_.Exception.Message
    }
    return [pscustomobject]@{ Result = $result; Error = $error }
}

function Assert-ContractDecision {
    param($Call, [string]$Decision, [string]$Reason, [string]$Name)
    Assert-Equal $null $Call.Error "$Name`: evaluation returns an envelope instead of throwing"
    Assert-Equal $Decision ([string]$Call.Result.decision) "$Name`: decision"
    Assert-Equal $Reason ([string]$Call.Result.reasonCode) "$Name`: reasonCode"
    Assert-True ($null -ne $Call.Result.facts) "$Name`: closed facts are present"
    Assert-True ($Call.Result.allowedNextActions -is [System.Collections.IEnumerable]) "$Name`: next actions remain an array"
}

try {
    # A persisted record that cannot be re-read is an unreadable fact, never permission to
    # authorize from the caller's stale in-memory object.
    $stale = New-ContractFixture -Name 'stale-committed' -Phase committed -RemoveCandidate
    Set-Content -LiteralPath $stale.Record.recordPath -Value '{"broken":' -Encoding utf8
    $staleBytes = [System.IO.File]::ReadAllText($stale.Record.recordPath)
    $staleCall = Invoke-ContractReadiness -Fixture $stale -Action COMMIT -Apply $true
    Assert-ContractDecision -Call $staleCall -Decision deny -Reason EVALUATION_UNKNOWN -Name 'readiness/stale-record'
    Assert-Equal $staleBytes ([System.IO.File]::ReadAllText($stale.Record.recordPath)) 'readiness/stale-record: malformed record is not rewritten'

    # Preview is the same action with preview=true; apply is required only for execution.
    $committed = New-ContractFixture -Name 'committed-preview' -Phase committed -RemoveCandidate
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $committed -Action COMMIT -Preview $true) -Decision ready -Reason ALREADY_TERMINAL -Name 'readiness/committed-preview'
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $committed -Action COMMIT) -Decision deny -Reason APPLY_AUTHORIZATION_MISSING -Name 'readiness/committed-execute-without-apply'
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $committed -Action COMMIT -Apply $true) -Decision ready -Reason ALREADY_TERMINAL -Name 'readiness/committed-execute-authorized'

    $recover = New-ContractFixture -Name 'recover-preview' -Phase verified
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $recover -Action RECOVER -Preview $true) -Decision ready -Reason OK -Name 'readiness/recover-preview'
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $recover -Action RECOVER) -Decision deny -Reason APPLY_AUTHORIZATION_MISSING -Name 'readiness/recover-execute-without-apply'
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $recover -Action RECOVER -Apply $true) -Decision ready -Reason OK -Name 'readiness/recover-execute-authorized'

    $close = New-ContractFixture -Name 'close-preview' -Phase failed -ForeignLive -RemoveCandidate
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $close -Action CLOSE_FAILED -Preview $true) -Decision ready -Reason OK -Name 'readiness/close-preview'
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $close -Action CLOSE_FAILED) -Decision deny -Reason APPLY_AUTHORIZATION_MISSING -Name 'readiness/close-execute-without-apply'
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $close -Action CLOSE_FAILED -Apply $true) -Decision ready -Reason OK -Name 'readiness/close-execute-authorized'

    # Malformed state/inventory input must also stay inside the finite readiness contract.
    $revertIo = New-ContractFixture -Name 'revert-io' -Phase committed -RemoveCandidate
    $revertStatePath = Join-Path $revertIo.Data 'state.json'
    Set-Content -LiteralPath $revertStatePath -Value '{"broken":' -Encoding utf8
    $revertRecordBefore = [System.IO.File]::ReadAllText($revertIo.Record.recordPath)
    $revertStateBefore = [System.IO.File]::ReadAllText($revertStatePath)
    Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $revertIo -Action REVERT_CREATE -Preview $true) -Decision deny -Reason EVALUATION_UNKNOWN -Name 'readiness/revert-state-io'
    Assert-Equal $revertRecordBefore ([System.IO.File]::ReadAllText($revertIo.Record.recordPath)) 'readiness/revert-state-io: record is unchanged'
    Assert-Equal $revertStateBefore ([System.IO.File]::ReadAllText($revertStatePath)) 'readiness/revert-state-io: malformed state is unchanged'

    foreach ($action in @('RECOVER', 'POSTCHECK_LIVE_BASE')) {
        $fixture = New-ContractFixture -Name "owner-io-$action" -Phase rolled-back -RemoveCandidate
        $statePath = Join-Path $fixture.Data 'state.json'
        Set-Content -LiteralPath $statePath -Value '{"broken":' -Encoding utf8
        $recordBefore = [System.IO.File]::ReadAllText($fixture.Record.recordPath)
        $stateBefore = [System.IO.File]::ReadAllText($statePath)
        Assert-ContractDecision -Call (Invoke-ContractReadiness -Fixture $fixture -Action $action -Preview $true) -Decision deny -Reason EVALUATION_UNKNOWN -Name "readiness/owner-io-$action"
        Assert-Equal $recordBefore ([System.IO.File]::ReadAllText($fixture.Record.recordPath)) "readiness/owner-io-$action`: record is unchanged"
        Assert-Equal $stateBefore ([System.IO.File]::ReadAllText($statePath)) "readiness/owner-io-$action`: state is unchanged"
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL readiness-contract: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS readiness-contract: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
