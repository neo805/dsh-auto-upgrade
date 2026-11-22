#requires -Version 7.0
<#
.SYNOPSIS
    NEXT-STAGE red tests for live activation terminal-state evidence.
.DESCRIPTION
    Uses the real live-activation writer and validator. Fixtures construct durable core
    identity and a hashed parent attestation; no production code or production profile is
    modified. A degraded rollout must stay degraded in both main evidence and its reference.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

function Invoke-Behavior {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { Assert-True $false "$Name threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)" }
}

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force

function New-NextActivationCore {
    param([Parameter(Mandatory = $true)][string]$Path)
    New-Item -ItemType Directory -Force -Path $Path, (Join-Path $Path 'lib'), (Join-Path $Path 'node_modules') | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Encoding utf8 -Value '{"name":"fixture-core","version":"2.0.0"}'
    Set-Content -LiteralPath (Join-Path $Path 'lib\bin.js') -Encoding utf8 -Value '// promoted core fixture'
    Set-Content -LiteralPath (Join-Path $Path 'node_modules\.package-lock.json') -Encoding utf8 -Value '{"lockfileVersion":3}'
}

function New-NextActivationFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$TempRoot
    )
    $homeDir = Join-Path $TempRoot "$Name-home"
    $live = Join-Path $TempRoot "$Name-live"
    $candidate = Join-Path $TempRoot "$Name-candidate"
    New-NextActivationCore -Path $live
    New-NextActivationCore -Path $candidate
    New-Item -ItemType Directory -Force -Path $homeDir | Out-Null
    $dataDir = Join-Path $homeDir 'auto-upgrade'
    $journal = Join-Path $dataDir 'journal.jsonl'
    $descriptor = [ordered]@{
        executable = 'C:\fixture\promotion\dsh.cmd'
        version = '2.0.0'
        source = 'core-package'
        packageJson = Join-Path $live 'package.json'
        packageRoot = $live
        nodeModulesRoot = Join-Path $live 'node_modules'
        node = 'C:\fixture\node\node.exe'
        pnpm = 'C:\fixture\pnpm\pnpm.cmd'
    }
    $safeDescriptor = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $descriptor) -DshHome $homeDir
    $digest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeDescriptor
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile 'web' -LivePath $live -CandidatePath $candidate `
        -Now '2026-11-16T00:00:00Z' -TxnId $Name -TargetKind core -TargetPackageRoot $live
    Set-AutoUpgradeActiveTransaction -DshHome $homeDir -TxnId ([string]$record.txnId) | Out-Null
    $record = Set-AutoUpgradePhase -Record $record -Phase staged -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $record.promotionHostIdentityDigest = $digest

    # The live validator requires one existing, hash-bound postcheck parent. Its semantic
    # postcheck suite is intentionally outside this focused terminal-state test.
    $txDir = Join-Path (Get-AutoUpgradeAttestationRoot -DshHome $homeDir) ([string]$record.txnId)
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null
    $parentPath = Join-Path $txDir 'parent-postcheck.json'
    Write-TextAtomic -Path $parentPath -Text ((ConvertTo-CanonicalJson -Value ([ordered]@{
                    schemaVersion = 1; type = 'postcheck'; kind = 'postcheck-v1'; txnId = [string]$record.txnId
                })) + "`n")
    $parent = [ordered]@{
        type = 'postcheck'; kind = 'postcheck-v1'; path = $parentPath
        sha256 = Get-FileHashHex -Path $parentPath
        status = 'passed'; terminal = 'promoted'; createdAt = '2026-11-16T00:10:00Z'
    }
    $record = Add-AutoUpgradeAttestationReference -Record $record -Reference $parent -JournalPath $journal
    return [pscustomobject]@{
        Home = $homeDir; DataDir = $dataDir; Journal = $journal
        Live = $live; Candidate = $candidate; Descriptor = $descriptor; Digest = $digest; Record = $record
    }
}

function New-NextDegradedActivation {
    param([Parameter(Mandatory = $true)]$Fixture)
    return [pscustomobject]@{
        enabledBundles = @('alpha-plugin')
        failedBundles = @('beta-plugin')
        finalHost = [pscustomobject]@{
            pid = 4242
            startedAt = '2026-11-16T00:11:00Z'
            executable = [string]$Fixture.Descriptor.executable
            hostIdentityDigest = [string]$Fixture.Digest
        }
        liveRpc = [pscustomobject]@{
            ok = $true
            status = 'passed'
            entries = @(
                [pscustomobject]@{
                    entryId = 'alpha-entry'; moduleName = 'alpha-plugin'; enabled = $true; fiberPhase = 'active'
                },
                [pscustomobject]@{
                    entryId = 'beta-entry'; moduleName = 'beta-plugin'; enabled = $false; fiberPhase = 'failed'
                }
            )
        }
    }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-activation-evidence-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    Invoke-Behavior 'NEXT-STAGE real writer and validator preserve committed-degraded in main and reference' {
        $fixture = New-NextActivationFixture -Name 'N81-DEGRADED-TERMINAL' -TempRoot $tmp
        $reference = Write-AutoUpgradeLiveActivationAttestation -Record $fixture.Record -DshHome $fixture.Home `
            -HostDescriptor $fixture.Descriptor -Activation (New-NextDegradedActivation -Fixture $fixture) `
            -Now '2026-11-16T00:12:00Z'
        $main = Get-JsonFile -Path ([string]$reference.path)

        Assert-Equal 'committed-degraded' ([string]$main.result.terminal) `
            'main live-activation evidence must not relabel a rollout with failedBundles as fully committed'
        Assert-Equal 'committed-degraded' ([string]$reference.terminal) `
            'transaction attestation reference must preserve the same degraded terminal as main evidence'
        Assert-Equal ([string]$main.result.terminal) ([string]$reference.terminal) `
            'main evidence and reference terminal values are consistent'
        $record = Add-AutoUpgradeAttestationReference -Record $fixture.Record -Reference $reference -JournalPath $fixture.Journal
        $validation = Test-AutoUpgradeLiveActivationEvidence -Record $record -HostDescriptor $fixture.Descriptor
        Assert-True ([bool]$validation.ok) `
            "real validator accepts a well-formed committed-degraded receipt (problems: $(@($validation.problems) -join '; '))"
    }

    Invoke-Behavior 'NEXT-STAGE real validator rejects committed with non-empty failedBundles' {
        $fixture = New-NextActivationFixture -Name 'N81-COMMITTED-WITH-FAILED' -TempRoot $tmp
        $reference = Write-AutoUpgradeLiveActivationAttestation -Record $fixture.Record -DshHome $fixture.Home `
            -HostDescriptor $fixture.Descriptor -Activation (New-NextDegradedActivation -Fixture $fixture) `
            -Now '2026-11-16T00:12:00Z'

        # Build a semantically inconsistent but hash-valid receipt. This isolates terminal
        # policy from raw-file corruption and from the writer's current terminal hardcoding.
        $main = Get-JsonFile -Path ([string]$reference.path)
        $main.result.terminal = 'committed'
        Write-TextAtomic -Path ([string]$reference.path) -Text ((ConvertTo-CanonicalJson -Value $main) + "`n")
        $reference.terminal = 'committed'
        $reference.sha256 = Get-FileHashHex -Path ([string]$reference.path)
        $record = $fixture.Record
        $record.attestations[$record.attestations.Count - 1] = $reference

        $validation = Test-AutoUpgradeLiveActivationEvidence -Record $record -HostDescriptor $fixture.Descriptor
        $problems = @($validation.problems) -join '; '
        Assert-True (-not [bool]$validation.ok) `
            'committed plus non-empty failedBundles is contradictory evidence and must be rejected'
        Assert-Match $problems '(?i)terminal|committed-degraded|failedBundles' `
            "validator explains the terminal/failedBundles inconsistency (actual problems: $problems)"
    }

    Invoke-Behavior 'N10 liveRpc failure writes zero live-activation attestation files' {
        $fixture = New-NextActivationFixture -Name 'N10-LIVE-RPC-FAILED' -TempRoot $tmp
        $activation = New-NextDegradedActivation -Fixture $fixture
        $activation.liveRpc.ok = $false
        $activation.liveRpc.status = 'failed'
        $attestationDir = Join-Path (Get-AutoUpgradeAttestationRoot -DshHome $fixture.Home) ([string]$fixture.Record.txnId)
        $writeError = $null
        try {
            $null = Write-AutoUpgradeLiveActivationAttestation -Record $fixture.Record -DshHome $fixture.Home `
                -HostDescriptor $fixture.Descriptor -Activation $activation -Now '2026-11-23T00:12:00Z'
        } catch { $writeError = $_.Exception.Message }
        Assert-Match ([string]$writeError) '(?i)liveRpc|rpc.*(pass|fail)|failed.*rpc' `
            "liveRpc.ok=false must fail before evidence is written (actual: $writeError)"
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $attestationDir -Filter '*live-activation*' -File -ErrorAction SilentlyContinue).Count `
            'liveRpc.ok=false writes neither a raw nor a main live-activation attestation'
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL activation-evidence-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS activation-evidence-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
