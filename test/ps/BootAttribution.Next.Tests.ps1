#Requires -Version 7.4
# Boot-gate attribution: a bundle that refuses to load must survive the gate as a named,
# classified failure instead of collapsing into the bare phrase `did not activate`.
#
# The real incident: `dsh-effort-router` printed
#   effort-router (dsh-effort-router): Error: [effort-router] unsupported DSH runtime "0.2.2-rc.5": ...
#   Refusing to load.
# on stderr, and the gate reported only `fatal activation log: did not activate`, so the
# operator could not tell which plugin blocked the upgrade or why.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.Gates.psm1'
Import-Module $modulePath -Force
$gatesModule = Get-Module AutoUpgrade.Gates

$stub = Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-boot-attr-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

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

function Invoke-Attribution {
    param([string[]]$Lines)
    if (-not (Get-Command ConvertFrom-AutoUpgradeActivationLog -ErrorAction SilentlyContinue)) {
        throw 'ConvertFrom-AutoUpgradeActivationLog is not implemented yet'
    }
    return ConvertFrom-AutoUpgradeActivationLog -Lines $Lines
}

$refusalLines = @(
    'Starting dsh...'
    'dsh: warning: 1 entry did not activate'
    'effort-router (dsh-effort-router): Error: [effort-router] unsupported DSH runtime "0.2.2-rc.5": this build is contract-verified against 0.2.1-rc.2, 0.2.1-rc.5, 0.2.2-alpha.2, 0.2.2-rc.3. Mount your host build id or upgrade this plugin. Refusing to load.'
    'dsh web: http://127.0.0.1:3080/?token=redacted'
)

try {
    # ------------------------------------------------------------ runtime-contract refusal
    $parsed = Invoke-Attribution -Lines $refusalLines
    Assert-Equal 1 ([int]$parsed.entriesNotActivated) 'attribution: the "did not activate" count is read'
    Assert-Equal 1 (@($parsed.failures).Count) 'attribution: one failing entry is recovered'
    Assert-Equal 'effort-router' ([string]$parsed.failures[0].entry) 'attribution: the entry id is recovered'
    Assert-Equal 'dsh-effort-router' ([string]$parsed.failures[0].package) 'attribution: the package name is recovered'
    Assert-Equal 'runtime-contract' ([string]$parsed.failures[0].refusalClass) 'attribution: a self-declared contract whitelist is its own class'
    Assert-Equal 'BUNDLE_REFUSED_CONTRACT' ([string]$parsed.reasonCode) 'attribution: the reason code distinguishes a refusal'
    Assert-Match ([string]$parsed.failures[0].message) 'unsupported DSH runtime' 'attribution: the plugin own words survive'
    Assert-True (([string]$parsed.failures[0].message).Length -le 400) 'attribution: the message is clipped for evidence'

    # ------------------------------------------------------------ declaration-face refusal
    $declared = Invoke-Attribution -Lines @(
        'dsh: warning: 1 entry did not activate'
        'lit-search (dsh-lit-search): Error: dsh-lit-search is incompatible with dsh 0.2.2-rc.5: engines.dsh requires ^0.1.1-rc.1'
    )
    Assert-Equal 'declaration' ([string]$declared.failures[0].refusalClass) 'attribution: an engines/peer rejection is the declaration class'
    Assert-Equal 'BUNDLE_REFUSED_DECLARATION' ([string]$declared.reasonCode) 'attribution: declaration refusals get their own reason code'

    # ------------------------------------------------------------ ordinary runtime crash
    $crashed = Invoke-Attribution -Lines @(
        'dsh: warning: 1 entry did not activate'
        'excel-chat (dsh-excel-chat): Error: Cannot find module ''xlsx'''
    )
    Assert-Equal 'runtime-error' ([string]$crashed.failures[0].refusalClass) 'attribution: an ordinary throw stays a runtime error'
    Assert-Equal 'STARTUP_FAILED' ([string]$crashed.reasonCode) 'attribution: an ordinary throw keeps the generic reason code'

    # ------------------------------------------------------------ lookalikes invent nothing
    $lookalike = Invoke-Attribution -Lines @(
        'dsh: warning: 3 entries did not activate'
        'see effort-router (dsh-effort-router) which did not activate'
        'the plugin said: Error: refusing to load this build'
    )
    Assert-Equal 3 ([int]$lookalike.entriesNotActivated) 'attribution: a lookalike still reports the counted total'
    Assert-Equal 0 (@($lookalike.failures).Count) 'attribution: text without the host prefix shape is not an entry'
    Assert-Equal 'STARTUP_FAILED' ([string]$lookalike.reasonCode) 'attribution: unattributed failures stay generic'

    # ------------------------------------------------------------ ANSI and control bytes
    $ansi = Invoke-Attribution -Lines @(
        "$([char]27)[33mdsh: warning: 1 entry did not activate$([char]27)[0m"
        "$([char]27)[31meffort-router (dsh-effort-router): Error: unsupported DSH runtime `"0.2.2-rc.5`". Refusing to load.$([char]27)[0m"
    )
    Assert-Equal 1 (@($ansi.failures).Count) 'attribution: ANSI-wrapped lines are still attributed'
    Assert-True (([string]$ansi.failures[0].message) -notmatch [char]27) 'attribution: escape bytes never reach the evidence'

    # ------------------------------------------------------------ gate wiring
    $gate = With-Env @{
        FAKE_BOOT_REFUSE_ENTRY   = 'effort-router'
        FAKE_BOOT_REFUSE_PACKAGE = 'dsh-effort-router'
    } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0
    }
    Assert-True (-not $gate.ok) 'gate: a refusing bundle fails the boot gate'
    Assert-Equal 'BUNDLE_REFUSED_CONTRACT' ([string]$gate.reasonCode) 'gate: the refusal reason code is reported'
    Assert-Equal 1 (@($gate.failingEntries).Count) 'gate: the gate report carries the failing entries'
    Assert-Equal 'effort-router' ([string]$gate.failingEntries[0].entry) 'gate: the failing entry is named'
    Assert-Equal 'dsh-effort-router' ([string]$gate.failingEntries[0].package) 'gate: the failing package is named'
    Assert-Match ([string]$gate.error) 'effort-router' 'gate: the error text names the plugin instead of a bare phrase'
    Assert-Match ([string]$gate.error) 'runtime-contract|Refusing to load' 'gate: the error text carries the refusal class or the plugin words'
    Assert-True (@($gate.activationDiagnostics).Count -ge 2) 'gate: sanitized stderr diagnostics accompany the entries'

    $serialized = $gate.failingEntries | ConvertTo-Json -Depth 6 -Compress
    Assert-True ($serialized -notmatch 'token=') 'gate: failing entry evidence carries no startup token'

    $evidence = ConvertTo-GateEvidence -Gate $gate
    Assert-Equal 'BUNDLE_REFUSED_CONTRACT' ([string]$evidence['reasonCode']) 'evidence: the reason code is persisted'
    Assert-Equal 'effort-router' ([string]$evidence['failingEntries'][0]['entry']) 'evidence: failing entries are persisted'
    Assert-Equal 'runtime-contract' ([string]$evidence['refusalClass']) 'evidence: the refusal class is persisted'

    # ------------------------------------------------------------ a disabled overlay silences it
    $silenced = Join-Path $tmp 'silence-effort-router.yml'
    Set-Content -LiteralPath $silenced -Value "- id: effort-router`n  disabled: true" -Encoding utf8
    $silencedGate = With-Env @{
        FAKE_BOOT_REFUSE_ENTRY   = 'effort-router'
        FAKE_BOOT_REFUSE_PACKAGE = 'dsh-effort-router'
    } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 -PatchPaths @($silenced)
    }
    Assert-True $silencedGate.ok "gate: a disabled entry boots cleanly ($($silencedGate.error))"
    Assert-Equal 0 (@($silencedGate.failingEntries).Count) 'gate: a disabled entry produces no failing entry'

    # ------------------------------------------------------------ startup logs keep working
    $logGate = With-Env @{
        FAKE_BOOT_STARTUP_LOGS = (@([ordered]@{ name = 'startup.log'; lines = @('startup failed: candidate exploded') }) | ConvertTo-Json -Depth 5 -Compress)
    } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0
    }
    Assert-Equal 'STARTUP_FAILED' ([string]$logGate.reasonCode) 'logs: a log-recorded failure still fails as a startup failure'
} catch {
    # A missing production capability must be a red assertion, not a silent abort: an `exit`
    # inside `finally` would otherwise swallow the terminating error and report success.
    $script:Failures.Add("boot-attribution threw: $($_.Exception.Message)")
} finally {
    if (Test-Path -LiteralPath $tmp) {
        Get-ChildItem -LiteralPath $tmp -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::Delete($_.FullName) }
        $dirs = Get-ChildItem -LiteralPath $tmp -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending
        foreach ($dir in $dirs) { try { [System.IO.Directory]::Delete($dir.FullName, $false) } catch { } }
        try { [System.IO.Directory]::Delete($tmp, $false) } catch { }
    }
}

if ($script:Failures.Count -gt 0) {
    Write-Host ''
    foreach ($failure in $script:Failures) { Write-Host "✗ $failure" -ForegroundColor Red }
    Write-Host "FAIL boot-attribution: $($script:Failures.Count) of $($script:Assertions) assertions failed" -ForegroundColor Red
    exit 1
}
Write-Host "PASS boot-attribution: $($script:Assertions) assertions" -ForegroundColor Green
exit 0