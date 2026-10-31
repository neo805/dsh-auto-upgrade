# R14: Restore DryRun must share executable planning and reject undefined CloseFailed previews.
# Run: pwsh -File test/ps/RestoreDryRun.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-restore-dry-run-' + [guid]::NewGuid().ToString('n'))

function New-DryRunFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('failed', 'committed', 'rolled-back', 'staged')][string]$Phase,
        [switch]$ForeignLive,
        [switch]$RemoveCandidate,
        [switch]$SetActive
    )
    $homeDir = Join-Path $tmp $Name
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data "shadow\$Name\home\profiles\demo"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-31T00:00:00.000+00:00' -TxnId $Name
    $record.phase = $Phase
    Write-TextAtomic -Path $record.recordPath -Text ((ConvertTo-CanonicalJson -Value $record) + "`n")
    if ($RemoveCandidate) { Remove-Item -LiteralPath $candidate -Recurse -Force }
    if ($ForeignLive) { Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"foreign"}' -Encoding utf8 }
    if ($SetActive) { $null = Set-AutoUpgradeActiveTransaction -DshHome $homeDir -TxnId $Name }
    return [pscustomobject]@{ Home = $homeDir; Data = $data; Live = $live; Candidate = $candidate; Record = $record }
}

function Get-TextOrNull {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return [System.IO.File]::ReadAllText($Path)
}

function Get-DryRunSiteBytes {
    param($Fixture)
    $statePath = Join-Path $Fixture.Data 'state.json'
    $journalPath = Join-Path $Fixture.Data 'journal.jsonl'
    $entryPath = Join-Path $Fixture.Home 'AUTO-UPGRADE-START-HERE.md'
    return [ordered]@{
        record  = Get-TextOrNull -Path $Fixture.Record.recordPath
        state   = Get-TextOrNull -Path $statePath
        journal = Get-TextOrNull -Path $journalPath
        entry   = Get-TextOrNull -Path $entryPath
    }
}

function Assert-DryRunSiteUnchanged {
    param($Before, $Fixture, [string]$Name)
    $after = Get-DryRunSiteBytes -Fixture $Fixture
    foreach ($key in @('record', 'state', 'journal', 'entry')) {
        Assert-Equal ([string]$Before[$key]) ([string]$after[$key]) "$Name`: $key bytes are unchanged"
    }
}

try {
    $manual = New-DryRunFixture -Name 'manual' -Phase failed -ForeignLive -RemoveCandidate -SetActive
    $manualBefore = Get-DryRunSiteBytes -Fixture $manual
    $manualRun = Invoke-Script @($restoreScript, '-DshHome', $manual.Home, '-DshCommand', $stub, '-TxnId', 'manual', '-DryRun')
    $manualJson = $manualRun.json | ConvertFrom-Json
    Assert-Equal 2 $manualRun.code 'restore-dry-run/manual: an unexecutable manual plan is not success'
    Assert-Equal $false ([bool]$manualJson.ok) 'restore-dry-run/manual: ok=false'
    Assert-Equal $false ([bool]$manualJson.canExecute) 'restore-dry-run/manual: canExecute=false'
    Assert-Equal 'manual' ([string]$manualJson.action) 'restore-dry-run/manual: planner action is preserved'
    Assert-DryRunSiteUnchanged -Before $manualBefore -Fixture $manual -Name 'restore-dry-run/manual'
    $manualReal = Invoke-Script @($restoreScript, '-DshHome', $manual.Home, '-DshCommand', $stub, '-TxnId', 'manual')
    Assert-Equal 2 $manualReal.code 'restore-dry-run/manual: real executor uses the same refusal'
    Assert-DryRunSiteUnchanged -Before $manualBefore -Fixture $manual -Name 'restore-dry-run/manual-real'

    $committed = New-DryRunFixture -Name 'committed' -Phase committed -RemoveCandidate
    $committedBefore = Get-DryRunSiteBytes -Fixture $committed
    $committedRun = Invoke-Script @($restoreScript, '-DshHome', $committed.Home, '-DshCommand', $stub, '-TxnId', 'committed', '-DryRun')
    $committedJson = $committedRun.json | ConvertFrom-Json
    Assert-Equal 2 $committedRun.code 'restore-dry-run/committed: a committed record is not rollback-ready'
    Assert-Equal $false ([bool]$committedJson.ok) 'restore-dry-run/committed: ok=false'
    Assert-Equal $false ([bool]$committedJson.canExecute) 'restore-dry-run/committed: canExecute=false'
    Assert-Equal 'committed' ([string]$committedJson.action) 'restore-dry-run/committed: planner action is preserved'
    Assert-Match ([string]$committedJson.next) 'Invoke-AutoUpgradeRevert\.ps1' 'restore-dry-run/committed: next points to independent revert'
    Assert-DryRunSiteUnchanged -Before $committedBefore -Fixture $committed -Name 'restore-dry-run/committed'

    $closePreview = Invoke-Script @($restoreScript, '-DshHome', $manual.Home, '-DshCommand', $stub, '-TxnId', 'manual', '-DryRun', '-CloseFailed')
    $closeJson = $closePreview.json | ConvertFrom-Json
    Assert-Equal 3 $closePreview.code 'restore-dry-run/close-failed: undefined preview combination is an argument conflict'
    Assert-Equal $false ([bool]$closeJson.ok) 'restore-dry-run/close-failed: conflict is not success'
    Assert-Equal 'conflicting-actions' ([string]$closeJson.status) 'restore-dry-run/close-failed: conflict is structured'
    Assert-DryRunSiteUnchanged -Before $manualBefore -Fixture $manual -Name 'restore-dry-run/close-failed'

    $noop = New-DryRunFixture -Name 'noop' -Phase rolled-back -RemoveCandidate
    $noopBefore = Get-DryRunSiteBytes -Fixture $noop
    $noopRun = Invoke-Script @($restoreScript, '-DshHome', $noop.Home, '-DshCommand', $stub, '-TxnId', 'noop', '-DryRun')
    $noopJson = $noopRun.json | ConvertFrom-Json
    Assert-Equal 0 $noopRun.code 'restore-dry-run/noop: terminal no-op remains a successful preview'
    Assert-Equal $true ([bool]$noopJson.ok) 'restore-dry-run/noop: ok=true'
    Assert-Equal $true ([bool]$noopJson.canExecute) 'restore-dry-run/noop: canExecute=true'
    Assert-Equal 'noop' ([string]$noopJson.action) 'restore-dry-run/noop: planner action is preserved'
    Assert-DryRunSiteUnchanged -Before $noopBefore -Fixture $noop -Name 'restore-dry-run/noop'

    $abort = New-DryRunFixture -Name 'abort' -Phase staged -SetActive
    $abortBefore = Get-DryRunSiteBytes -Fixture $abort
    $abortRun = Invoke-Script @($restoreScript, '-DshHome', $abort.Home, '-DshCommand', $stub, '-TxnId', 'abort', '-DryRun')
    $abortJson = $abortRun.json | ConvertFrom-Json
    Assert-Equal 0 $abortRun.code 'restore-dry-run/abort: an isolated candidate abort is previewable'
    Assert-Equal $true ([bool]$abortJson.ok) 'restore-dry-run/abort: ok=true'
    Assert-Equal $true ([bool]$abortJson.canExecute) 'restore-dry-run/abort: canExecute=true'
    Assert-Equal 'abort' ([string]$abortJson.action) 'restore-dry-run/abort: planner action is preserved'
    Assert-DryRunSiteUnchanged -Before $abortBefore -Fixture $abort -Name 'restore-dry-run/abort'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL restore-dry-run: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS restore-dry-run: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
