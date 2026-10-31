# R14: CloseFailed must not describe an unverified foreign live as healthy or untouched.
# Run: pwsh -File test/ps/CloseFailedOutcome.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-close-outcome-' + [guid]::NewGuid().ToString('n'))

function New-CloseOutcomeFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('failed', 'staged')][string]$Phase = 'failed',
        [switch]$ForeignLive
    )
    $homeDir = Join-Path $tmp $Name
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data "shadow\$Name\home\profiles\demo"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-31T00:00:00.000+00:00' -TxnId $Name
    $record.phase = $Phase
    Write-TextAtomic -Path $record.recordPath -Text ((ConvertTo-CanonicalJson -Value $record) + "`n")
    $null = Set-AutoUpgradeActiveTransaction -DshHome $homeDir -TxnId $Name
    if ($Phase -eq 'failed') {
        Remove-Item -LiteralPath $candidate -Recurse -Force
    }
    if ($ForeignLive) {
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"externally-replaced"}}' -Encoding utf8
    }
    return [pscustomobject]@{ Home = $homeDir; Data = $data; Live = $live; Candidate = $candidate; Record = $record }
}

try {
    $foreign = New-CloseOutcomeFixture -Name 'foreign-close' -Phase failed -ForeignLive
    $foreignBefore = Get-FileHashHex -Path (Join-Path $foreign.Live 'package.json')
    $closeRun = Invoke-Script @($restoreScript, '-DshHome', $foreign.Home, '-DshCommand', $stub, '-TxnId', 'foreign-close', '-CloseFailed')
    $closeJson = $closeRun.json | ConvertFrom-Json
    Assert-Equal 0 $closeRun.code ('close-failed/outcome: the explicit close action itself succeeds :: ' + $closeRun.text)
    Assert-Equal 'aborted' ([string]$closeJson.phase) 'close-failed/outcome: terminal record phase remains aborted'
    Assert-Equal $true ([bool]$closeJson.ok) 'close-failed/outcome: ok describes the requested close, not live health'
    Assert-Equal $null $closeJson.rollback 'close-failed/outcome: no rollback health claim is invented'
    Assert-Equal 'closed-unverified' ([string]$closeJson.status) 'close-failed/outcome: JSON distinguishes an unverified manual close'
    Assert-Equal 'unknown' ([string]$closeJson.liveHealth) 'close-failed/outcome: JSON reports live health as unknown'
    $persisted = Read-TransactionRecord -Path $foreign.Record.recordPath
    Assert-Equal 'aborted' ([string]$persisted.phase) 'close-failed/outcome: aborted is durable'
    Assert-Equal $foreignBefore (Get-FileHashHex -Path (Join-Path $foreign.Live 'package.json')) 'close-failed/outcome: foreign live bytes are untouched'
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $foreign.Home).activeTransaction 'close-failed/outcome: active owner is cleared'
    $foreignState = Get-AutoUpgradeState -DshHome $foreign.Home
    Assert-Equal 'ATTENTION' ([string]$foreignState.phase) 'close-failed/outcome: state does not return to IDLE with unverified live'
    Assert-Equal 'close-failed-unverified' ([string]$foreignState.attention) 'close-failed/outcome: state records why attention is required'

    $entryPath = Join-Path $foreign.Home 'AUTO-UPGRADE-START-HERE.md'
    $entry = Get-Content -LiteralPath $entryPath -Raw
    Assert-Match $entry 'ATTENTION|人工|未核验|无法证明' 'close-failed/outcome: entry requires human/live verification'
    Assert-True ($entry -notmatch 'IDLE（已终止') 'close-failed/outcome: entry is not a routine IDLE abort'
    Assert-True ($entry -notmatch '生产面可用') 'close-failed/outcome: entry does not call unverified foreign live usable'
    Assert-True ($entry -notmatch '生产未动') 'close-failed/outcome: entry does not claim production was never changed'
    Assert-Match $entry '未验证|未核验|未修改.*live|live.*未修改' 'close-failed/outcome: entry states exactly what CloseFailed did not prove or modify'

    # A normal candidate abort is different: production was never displaced, so its existing
    # IDLE / production-untouched wording must remain unchanged by the CloseFailed fix.
    $normal = New-CloseOutcomeFixture -Name 'normal-abort' -Phase staged
    $normalRun = Invoke-Script @($restoreScript, '-DshHome', $normal.Home, '-DshCommand', $stub, '-TxnId', 'normal-abort')
    $normalJson = $normalRun.json | ConvertFrom-Json
    Assert-Equal 0 $normalRun.code ('close-failed/control: ordinary candidate abort succeeds :: ' + $normalRun.text)
    Assert-Equal 'aborted' ([string]$normalJson.phase) 'close-failed/control: ordinary abort phase is unchanged'
    $normalEntry = Get-Content -LiteralPath (Join-Path $normal.Home 'AUTO-UPGRADE-START-HERE.md') -Raw
    Assert-Match $normalEntry 'IDLE（已终止' 'close-failed/control: ordinary abort remains a routine IDLE outcome'
    Assert-Match $normalEntry '生产未动' 'close-failed/control: ordinary abort still truthfully says production was untouched'
    Assert-Equal 'IDLE' ([string](Get-AutoUpgradeState -DshHome $normal.Home).phase) 'close-failed/control: ordinary abort returns state to IDLE'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL close-failed-outcome: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS close-failed-outcome: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
