#requires -Version 7.0
<#
.SYNOPSIS
    NEXT-STAGE red tests for rollback identity rechecks and persistence classification.
.DESCRIPTION
    Test-only fault injection. Production files are never edited. The first case wraps
    Move-Directory inside the loaded transaction module; the second runs the unmodified
    Restore CLI in a child process whose Import-Module interceptor wraps Save-Record.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

function Invoke-Behavior {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { Assert-True $false "$Name threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)" }
}

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force

function New-NextCoreFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Version
    )
    New-Item -ItemType Directory -Force -Path $Path, (Join-Path $Path 'lib'), (Join-Path $Path 'node_modules') | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Encoding utf8 -Value (
        '{"name":"fixture-core","version":"' + $Version + '"}')
    Set-Content -LiteralPath (Join-Path $Path 'lib\bin.js') -Encoding utf8 -Value "// fixture $Version`n"
    Set-Content -LiteralPath (Join-Path $Path 'node_modules\.package-lock.json') -Encoding utf8 -Value '{"lockfileVersion":3}'
}

function New-NextRecoveryFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$TempRoot,
        [Parameter(Mandatory = $true)][ValidateSet('promoting', 'promoted')][string]$Phase
    )
    $homeDir = Join-Path $TempRoot "$Name-home"
    $dataDir = Join-Path $homeDir 'auto-upgrade'
    $base = Join-Path $TempRoot "$Name-base"
    $candidate = Join-Path $dataDir "shadow\$Name\core\packageRoot"
    New-NextCoreFixture -Path $base -Version '1.0.0'
    New-NextCoreFixture -Path $candidate -Version '1.1.0'
    New-Item -ItemType Directory -Force -Path $homeDir | Out-Null
    $journal = Join-Path $dataDir 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile 'web' -LivePath $base -CandidatePath $candidate `
        -Now '2026-11-16T00:00:00Z' -TxnId $Name -TargetKind core -TargetPackageRoot $base
    Set-AutoUpgradeActiveTransaction -DshHome $homeDir -TxnId ([string]$record.txnId) | Out-Null
    $record = Set-AutoUpgradePhase -Record $record -Phase staged -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([string]$record.quarantinePath)) | Out-Null
    Move-Item -LiteralPath ([string]$record.livePath) -Destination ([string]$record.quarantinePath)
    if ($Phase -eq 'promoted') {
        Move-Item -LiteralPath ([string]$record.candidatePath) -Destination ([string]$record.livePath)
    }
    # Recovery-only phases are arranged directly, matching RecoveryMatrix's fixture
    # approach; Set-AutoUpgradePhase intentionally accepts only pre-promotion phases.
    $record.phase = $Phase
    & (Get-Module AutoUpgrade.Transaction) { param($Record) Save-Record -Record $Record } $record
    return [pscustomobject]@{
        Home = $homeDir; DataDir = $dataDir; Journal = $journal; Record = $record
        Base = $base; Candidate = $candidate
    }
}

function Get-NextCoreVersion {
    param([Parameter(Mandatory = $true)][string]$Path)
    $manifest = Join-Path $Path 'package.json'
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { return $null }
    return [string](Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json).version
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-transaction-recovery-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    Invoke-Behavior 'NEXT-STAGE rollback rechecks quarantine identity before the second rename' {
        $fixture = New-NextRecoveryFixture -Name 'N9A-QUARANTINE-REPLACED' -TempRoot $tmp -Phase promoted
        $record = $fixture.Record
        Assert-Equal 'rollback-activated' ([string](Get-AutoUpgradeRecoveryPlan -Record $record).action) `
            'fixture: promoted core with quarantined base selects ordinary rollback-activated recovery'

        $module = Get-Module AutoUpgrade.Transaction
        $originalMove = & $module { (Get-Command Move-Directory).ScriptBlock }
        $fault = @{
            Count = 0; Injected = $false; Record = $record
        }
        & $module {
            param($Original, $Fault)
            $script:NextOriginalMoveDirectory = $Original
            $script:NextRecoveryFault = $Fault
            function script:Move-Directory {
                param([string]$From, [string]$To)
                $script:NextRecoveryFault.Count++
                & $script:NextOriginalMoveDirectory -From $From -To $To
                if ($script:NextRecoveryFault.Count -eq 1) {
                    # Exact fault window: live has become discarded, but quarantine has not
                    # yet been renamed back to live. Replace the planned base with foreign content.
                    $record = $script:NextRecoveryFault.Record
                    Remove-Item -LiteralPath ([string]$record.quarantinePath) -Recurse -Force
                    New-Item -ItemType Directory -Force -Path ([string]$record.quarantinePath), `
                        (Join-Path ([string]$record.quarantinePath) 'lib'), `
                        (Join-Path ([string]$record.quarantinePath) 'node_modules') | Out-Null
                    Set-Content -LiteralPath (Join-Path ([string]$record.quarantinePath) 'package.json') `
                        -Encoding utf8 -Value '{"name":"foreign-core","version":"9.9.9"}'
                    Set-Content -LiteralPath (Join-Path ([string]$record.quarantinePath) 'lib\bin.js') `
                        -Encoding utf8 -Value '// foreign content must never become live'
                    Set-Content -LiteralPath (Join-Path ([string]$record.quarantinePath) 'node_modules\.package-lock.json') `
                        -Encoding utf8 -Value '{"lockfileVersion":3}'
                    $script:NextRecoveryFault.Injected = $true
                }
            }
        } $originalMove $fault

        $rollbackError = $null
        try {
            $null = Invoke-RollbackTransaction -Record $record -JournalPath $fixture.Journal
        } catch {
            $rollbackError = $_.Exception.Message
        } finally {
            & $module {
                param($Original)
                Set-Item -Path function:script:Move-Directory -Value $Original
                Remove-Variable -Name NextOriginalMoveDirectory, NextRecoveryFault -Scope Script -ErrorAction SilentlyContinue
            } $originalMove
        }

        Assert-True ([bool]$fault.Injected) 'fault injection actually ran between live->discarded and quarantine->live'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$rollbackError)) `
            "rollback must refuse replaced quarantine before the second rename (actual error: $rollbackError)"
        Assert-True ((Get-NextCoreVersion -Path ([string]$record.livePath)) -ne '9.9.9') `
            "foreign quarantine content must never be promoted to live (actual live version: $(Get-NextCoreVersion -Path ([string]$record.livePath)))"
        Assert-Equal '9.9.9' (Get-NextCoreVersion -Path ([string]$record.quarantinePath)) `
            'refusal preserves the foreign quarantine as evidence instead of silently installing or deleting it'
    }

    Invoke-Behavior 'NEXT-STAGE ordinary rollback persistence exception is PERSISTENCE_FAILED with exit 1' {
        $fixture = New-NextRecoveryFixture -Name 'N9A-ROLLBACK-PERSISTENCE' -TempRoot $tmp -Phase promoting
        Assert-Equal 'restore-original' ([string](Get-AutoUpgradeRecoveryPlan -Record $fixture.Record).action) `
            'fixture: base is quarantined and candidate is still separate, so ordinary restore-original is selected'

        $wrapper = Join-Path $tmp 'restore-persistence-fault-wrapper.ps1'
        @'
param(
    [Parameter(Mandatory = $true)][string]$RestoreScript,
    [Parameter(Mandatory = $true)][string]$HomeDir,
    [Parameter(Mandatory = $true)][string]$Id
)
function global:Import-Module {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string]$Name,
        [switch]$Force
    )
    Microsoft.PowerShell.Core\Import-Module -Name $Name -Force:$Force
    if ([string]$Name -like '*AutoUpgrade.Transaction.psm1') {
        $transactionModule = Get-Module AutoUpgrade.Transaction
        $alreadyInjected = & $transactionModule {
            [bool](Get-Variable -Name NextOriginalSaveRecord -Scope Script -ErrorAction SilentlyContinue)
        }
        if (-not $alreadyInjected) {
            $originalSave = & $transactionModule { (Get-Command Save-Record).ScriptBlock }
            & $transactionModule {
                param($Original)
                $script:NextOriginalSaveRecord = $Original
                function script:Save-Record {
                    param($Record)
                    if ([string]$Record.phase -eq 'rolled-back') {
                        throw 'injected ordinary rollback persistence failure'
                    }
                    & $script:NextOriginalSaveRecord $Record
                }
            } $originalSave
        }
    }
}
& $RestoreScript -DshHome $HomeDir -TxnId $Id
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $wrapper -Encoding utf8

        $result = Invoke-Script @(
            $wrapper,
            '-RestoreScript', $restoreScript,
            '-HomeDir', ([string]$fixture.Home),
            '-Id', ([string]$fixture.Record.txnId)
        )
        Assert-Match $result.Text 'injected ordinary rollback persistence failure' `
            'the child Restore process reached the injected terminal Save-Record failure'
        Assert-Equal 1 $result.Code "persistence failure must use infrastructure exit 1, not domain rollback exit 2 (actual=$($result.Code); output=$($result.Text))"
        $json = if (-not [string]::IsNullOrWhiteSpace([string]$result.Json)) {
            try { $result.Json | ConvertFrom-Json } catch { $null }
        } else {
            $null
        }
        $reasonCode = if ($null -ne $json -and $null -ne $json.PSObject.Properties['reasonCode']) {
            [string]$json.reasonCode
        } else {
            $null
        }
        Assert-Equal 'PERSISTENCE_FAILED' $reasonCode 'Restore emits a structured persistence failure reason, not only mutable position-based exit 2'
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL transaction-recovery-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS transaction-recovery-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
