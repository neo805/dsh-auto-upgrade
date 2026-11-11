# AutoUpgradeReady: closed envelope and action-specific routing tests.
# Run: pwsh -File test/ps/Readiness.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$readinessModule = Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1'
if (-not (Test-Path -LiteralPath $readinessModule -PathType Leaf)) {
    Assert-True $false 'readiness: AutoUpgrade.Readiness.psm1 exists with the frozen action contract'
    Write-Host 'FAIL readiness: 1/1 assertions failed (feature is not implemented)' -ForegroundColor Red
    exit 1
}

Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module $readinessModule -Force
if (-not (Get-Command Get-AutoUpgradeReadiness -ErrorAction SilentlyContinue)) {
    Assert-True $false 'readiness: Get-AutoUpgradeReadiness is exported'
    Write-Host 'FAIL readiness: 1/1 assertions failed (function is not implemented)' -ForegroundColor Red
    exit 1
}

$actions = @(
    'SCAN', 'VERIFY', 'REVERT_CREATE', 'PROMOTE', 'POSTCHECK_LIVE_CANDIDATE',
    'COMMIT', 'RECOVER', 'CLOSE_FAILED', 'POSTCHECK_LIVE_BASE'
)
$classes = @{
    SCAN = 'SCAN_READY'; VERIFY = 'VERIFY_READY'; REVERT_CREATE = 'VERIFY_READY'
    PROMOTE = 'PROMOTE_READY'; POSTCHECK_LIVE_CANDIDATE = 'POSTCHECK_READY'
    COMMIT = 'COMMIT_READY'; RECOVER = 'RECOVERABLE_READY'
    CLOSE_FAILED = 'RECOVERABLE_READY'; POSTCHECK_LIVE_BASE = 'RECOVERABLE_READY'
}
$reasonCodes = @(
    'OK', 'ALREADY_TERMINAL', 'INVALID_ACTION', 'INVALID_CONTEXT', 'LOCKED',
    'SCHEMA_UNSUPPORTED', 'PHASE_CONFLICT', 'OWNER_CONFLICT', 'APPLY_AUTHORIZATION_MISSING',
    'EVIDENCE_MISSING', 'EVIDENCE_INVALID', 'POSTCHECK_REQUIRED', 'IDENTITY_MISMATCH',
    'FOREIGN_DRIFT', 'RECOVERY_AMBIGUOUS', 'HOST_BINDING_INVALID', 'PROBE_PLAN_INVALID',
    'CLOSE_FAILED_NOT_APPLICABLE', 'LIVE_BASE_HEALTH_FAILED', 'EVALUATION_UNKNOWN'
)
$envelopeKeys = @(
    'schemaVersion', 'action', 'readyClass', 'preview', 'decision', 'reasonCode',
    'facts', 'lastDurableStep', 'missingEvidence', 'allowedNextActions'
)
$factKeys = @('txnId', 'phase', 'activeOwner', 'liveIdentity', 'candidateIdentity', 'hostBinding', 'evidenceStatus')
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-readiness-' + [guid]::NewGuid().ToString('n'))
$script:CurrentHome = $null
$script:HostDescriptor = [pscustomobject]@{
    executable = 'C:\fixture\dsh.cmd'; version = '0.2.1-rc.2'; source = 'test'
    packageJson = 'C:\fixture\dsh\package.json'; packageRoot = 'C:\fixture\dsh'
    nodeModulesRoot = 'C:\fixture'; node = 'C:\fixture\node.exe'; pnpm = 'C:\fixture\pnpm.mjs'
}

function New-ReadinessFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('verified', 'promoted', 'committed', 'rolled-back', 'failed')][string]$Phase = 'verified',
        [switch]$ForeignLive
    )
    $base = Join-Path $tmp $Name
    $homeDir = Join-Path $base 'home'
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $data "shadow\$Name\home\profiles\demo"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-27T00:00:00.000+00:00' -TxnId $Name
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    if ($Phase -in @('promoted', 'committed')) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $record.quarantinePath) | Out-Null
        [System.IO.Directory]::Move($live, $record.quarantinePath)
        [System.IO.Directory]::Move($candidate, $live)
    } elseif ($Phase -in @('rolled-back', 'failed')) {
        Remove-Item -LiteralPath $candidate -Recurse -Force
        New-Item -ItemType Directory -Force -Path $record.discardedPath | Out-Null
        Set-Content -LiteralPath (Join-Path $record.discardedPath 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    }
    if ($ForeignLive) {
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"9.9.9"}' -Encoding utf8
    }
    $record.phase = $Phase
    Write-TextAtomic -Path $record.recordPath -Text ((ConvertTo-CanonicalJson -Value $record) + "`n")
    $script:CurrentHome = $homeDir
    return [pscustomobject]@{ Base = $base; Home = $homeDir; Data = $data; Live = $live; Candidate = $candidate; Record = $record }
}

function Save-ReadinessRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Get-Ready {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        $Record,
        [bool]$Preview = $false,
        [bool]$Apply = $false
    )
    $parameters = @{
        Action = $Action; DshHome = $script:CurrentHome; Preview = $Preview
        HostDescriptor = $script:HostDescriptor
    }
    if ($null -ne $Record) { $parameters.Record = $Record }
    if ($Apply) { $parameters.ApplyAuthorized = $true }
    return Get-AutoUpgradeReadiness @parameters
}

function Assert-ReadinessEnvelope {
    param($Result, [string]$Action, [string]$Name)
    foreach ($key in $envelopeKeys) {
        Assert-True ($Result.PSObject.Properties.Name -contains $key) "$Name/$Action`: envelope has $key"
    }
    Assert-Equal 1 ([int]$Result.schemaVersion) "$Name/$Action`: schemaVersion is fixed"
    Assert-Equal $Action ([string]$Result.action) "$Name/$Action`: action is echoed"
    Assert-Equal $classes[$Action] ([string]$Result.readyClass) "$Name/$Action`: family mapping is stable"
    Assert-True ($Result.preview -is [bool]) "$Name/$Action`: preview is boolean"
    Assert-True ([string]$Result.decision -in @('ready', 'deny', 'model-required')) "$Name/$Action`: decision is closed"
    Assert-True ([string]$Result.reasonCode -in $reasonCodes) "$Name/$Action`: reasonCode is closed"
    foreach ($key in $factKeys) {
        Assert-True ($Result.facts.PSObject.Properties.Name -contains $key) "$Name/$Action`: facts has $key"
    }
    Assert-Equal $factKeys.Count @($Result.facts.PSObject.Properties).Count "$Name/$Action`: facts has no arbitrary control keys"
    Assert-True ($null -eq $Result.lastDurableStep -or [string]$Result.lastDurableStep -match '^[a-z0-9][a-z0-9-]*$') "$Name/$Action`: durable step is a controlled token"
    Assert-True ($Result.allowedNextActions -is [System.Collections.IEnumerable]) "$Name/$Action`: next actions are an array"
    foreach ($next in @($Result.allowedNextActions)) {
        Assert-True ([string]$next.action -in $actions) "$Name/$Action`: next action stays in the closed set"
        Assert-True ($next.preview -is [bool]) "$Name/$Action`: next preview is boolean"
        Assert-Equal 2 @($next.PSObject.Properties).Count "$Name/$Action`: next has only action and preview"
    }
    if ($Result.decision -eq 'ready') {
        Assert-True ([string]$Result.reasonCode -in @('OK', 'ALREADY_TERMINAL')) "$Name/$Action`: ready reason is constrained"
        Assert-Equal 0 @($Result.missingEvidence).Count "$Name/$Action`: ready has no missing evidence"
    }
}

try {
    # Every declared action returns the closed envelope, even when its facts deny execution.
    foreach ($action in $actions) {
        $fixture = New-ReadinessFixture -Name "envelope-$action" -Phase verified
        $result = Get-Ready -Action $action -Record $fixture.Record -Preview $true
        Assert-ReadinessEnvelope -Result $result -Action $action -Name 'envelope'
    }

    $unknownAction = Get-Ready -Action 'NOT_AN_ACTION' -Preview $true
    Assert-Equal 'deny' ([string]$unknownAction.decision) 'invalid-action: unknown action is denied'
    Assert-Equal 'INVALID_ACTION' ([string]$unknownAction.reasonCode) 'invalid-action: reason is structured'
    Assert-Equal 0 @($unknownAction.allowedNextActions).Count 'invalid-action: empty next set is legal'

    # An explicit blank home is invalid input, not the default home and not an empty
    # profile that can produce a false SCAN/VERIFY ready decision.
    $blankHomeFixture = New-ReadinessFixture -Name 'blank-home-context' -Phase verified
    $blankHomeRecordBefore = Get-Content -LiteralPath $blankHomeFixture.Record.recordPath -Raw
    # The empty string is already rejected by mandatory parameter binding and is
    # covered at every CLI boundary; whitespace reaches the evaluator itself.
    foreach ($blankHome in @(' ', "`t")) {
        $script:CurrentHome = $blankHome
        foreach ($action in @('SCAN', 'VERIFY')) {
            $blankResult = Get-Ready -Action $action -Record $blankHomeFixture.Record -Preview $true
            $blankName = "blank-home/$([int][char]$blankHome[0])/$action"
            Assert-ReadinessEnvelope -Result $blankResult -Action $action -Name $blankName
            Assert-Equal 'deny' ([string]$blankResult.decision) "$blankName`: blank home is denied"
            Assert-Equal 'INVALID_CONTEXT' ([string]$blankResult.reasonCode) "$blankName`: invalid context is structured"
            Assert-Equal 0 @($blankResult.allowedNextActions).Count "$blankName`: no mutation is offered"
        }
    }
    Assert-Equal $blankHomeRecordBefore (Get-Content -LiteralPath $blankHomeFixture.Record.recordPath -Raw) 'blank-home: evaluation never writes the record'

    # A candidate that cannot be explained by durable restore-original intent is
    # not a legal retained candidate and not an automatic recovery plan.
    $unexpectedCandidate = New-ReadinessFixture -Name 'unexpected-candidate' -Phase rolled-back
    New-Item -ItemType Directory -Force -Path $unexpectedCandidate.Candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $unexpectedCandidate.Candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $unexpectedCandidate.Candidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    foreach ($action in @('RECOVER', 'POSTCHECK_LIVE_BASE')) {
        $ambiguous = Get-Ready -Action $action -Record $unexpectedCandidate.Record -Preview $true
        Assert-Equal 'model-required' ([string]$ambiguous.decision) "unexpected-candidate/$action`: ambiguity requires the model"
        Assert-Equal 'RECOVERY_AMBIGUOUS' ([string]$ambiguous.reasonCode) "unexpected-candidate/$action`: reason is stable"
        Assert-Equal 0 @($ambiguous.allowedNextActions).Count "unexpected-candidate/$action`: no standard mutation is offered"
    }

    # A failed, foreign live site is exactly where CLOSE_FAILED is meaningful; it must not require base identity.
    $close = New-ReadinessFixture -Name 'close-foreign' -Phase failed -ForeignLive
    $before = Get-Content -LiteralPath $close.Record.recordPath -Raw
    $missingApply = Get-Ready -Action CLOSE_FAILED -Record $close.Record
    Assert-Equal 'deny' ([string]$missingApply.decision) 'close-failed: missing apply is denied'
    Assert-Equal 'APPLY_AUTHORIZATION_MISSING' ([string]$missingApply.reasonCode) 'close-failed: missing apply has a specific reason'
    $closeReady = Get-Ready -Action CLOSE_FAILED -Record $close.Record -Apply $true
    Assert-ReadinessEnvelope -Result $closeReady -Action CLOSE_FAILED -Name 'close-failed'
    Assert-Equal 'ready' ([string]$closeReady.decision) 'close-failed: explicit apply permits the terminal close evaluation'
    Assert-Equal 'OK' ([string]$closeReady.reasonCode) 'close-failed: ready reason is OK'
    Assert-True ([string]$closeReady.facts.liveIdentity -in @('foreign', 'unknown')) 'close-failed: foreign/unknown live is allowed'
    Assert-Equal $before (Get-Content -LiteralPath $close.Record.recordPath -Raw) 'close-failed: readiness itself has zero record writes'

    # Manual recovery must route to the independent close decision, not pretend live is proven.
    $recover = Get-Ready -Action RECOVER -Record $close.Record
    Assert-Equal 'model-required' ([string]$recover.decision) 'recover: ambiguous failed site requires model judgment'
    Assert-Equal 'RECOVERY_AMBIGUOUS' ([string]$recover.reasonCode) 'recover: ambiguity has a stable reason'
    Assert-True (@($recover.allowedNextActions.action) -contains 'CLOSE_FAILED') 'recover: CLOSE_FAILED is offered only as a re-evaluation candidate'

    # A terminal committed retry deliberately does not revalidate old live or demand fresh Postcheck.
    $retry = New-ReadinessFixture -Name 'committed-retry' -Phase committed -ForeignLive
    $retryResult = Get-Ready -Action COMMIT -Record $retry.Record -Apply $true
    Assert-ReadinessEnvelope -Result $retryResult -Action COMMIT -Name 'committed-retry'
    Assert-Equal 'ready' ([string]$retryResult.decision) 'committed-retry: terminal repair is independently allowed'
    Assert-Equal 'ALREADY_TERMINAL' ([string]$retryResult.reasonCode) 'committed-retry: terminal reason is explicit'
    Assert-Equal 'not-required' ([string]$retryResult.facts.evidenceStatus) 'committed-retry: no fresh evidence is required'

    # First Commit is different: missing live-candidate health blocks and points to a fresh Postcheck.
    $first = New-ReadinessFixture -Name 'first-commit' -Phase promoted
    $firstResult = Get-Ready -Action COMMIT -Record $first.Record -Apply $true
    Assert-Equal 'deny' ([string]$firstResult.decision) 'first-commit: missing health is denied'
    Assert-Equal 'POSTCHECK_REQUIRED' ([string]$firstResult.reasonCode) 'first-commit: reason is POSTCHECK_REQUIRED'
    Assert-True (@($firstResult.allowedNextActions.action) -contains 'POSTCHECK_LIVE_CANDIDATE') 'first-commit: next offers live-candidate Postcheck'

    # Health repair is valid after active was naturally cleared, provided no newer owner and live is still base.
    $health = New-ReadinessFixture -Name 'health-repair' -Phase rolled-back
    $healthReady = Get-Ready -Action POSTCHECK_LIVE_BASE -Record $health.Record -Apply $true
    Assert-ReadinessEnvelope -Result $healthReady -Action POSTCHECK_LIVE_BASE -Name 'health-repair'
    Assert-Equal 'ready' ([string]$healthReady.decision) 'health-repair: active=null does not force a fake noop'
    Assert-Equal 'base' ([string]$healthReady.facts.liveIdentity) 'health-repair: live is mechanically proven base'
    Assert-Equal $null $healthReady.facts.activeOwner 'health-repair: no artificial active pointer is required'

    # Unsupported schema has deterministic priority over other failures and never grants execution.
    $future = New-ReadinessFixture -Name 'future-schema' -Phase promoted
    $future.Record.schemaVersion = 6
    Save-ReadinessRecord -Record $future.Record
    $futureA = Get-Ready -Action POSTCHECK_LIVE_CANDIDATE -Record $future.Record -Apply $true
    $futureB = Get-Ready -Action POSTCHECK_LIVE_CANDIDATE -Record $future.Record -Apply $true
    Assert-True ([string]$futureA.decision -ne 'ready') 'future-schema: Postcheck is not ready'
    Assert-Equal 'SCHEMA_UNSUPPORTED' ([string]$futureA.reasonCode) 'future-schema: primary reason is schema'
    Assert-Equal ([string]$futureA.reasonCode) ([string]$futureB.reasonCode) 'future-schema: primary reason is deterministic'

    # Missing physical facts stop evaluation without inventing a successor or granting recovery.
    $missing = New-ReadinessFixture -Name 'missing-live' -Phase rolled-back
    Remove-Item -LiteralPath $missing.Live -Recurse -Force
    $missingResult = Get-Ready -Action POSTCHECK_LIVE_BASE -Record $missing.Record -Apply $true
    Assert-True ([string]$missingResult.decision -ne 'ready') 'missing-live: health repair cannot be ready'
    Assert-True ($missingResult.allowedNextActions -is [System.Collections.IEnumerable]) 'missing-live: next remains a valid array, including when empty'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL readiness: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS readiness: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
