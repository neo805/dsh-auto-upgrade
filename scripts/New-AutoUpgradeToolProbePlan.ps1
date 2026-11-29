#requires -Version 7.4
<#
.SYNOPSIS
Generate the host A/B (tool-ab-v2) plan for an existing transaction.

.DESCRIPTION
A plugin upgrade stops at `rehearsed` until a tool-level A/B matrix is attached, and the
matrix needs a plan that names both hosts precisely: scene A is the live profile, scene B
is the transaction's frozen shadow candidate. This command computes both scenes from the
transaction record, validates operator-authored probes, and writes the plan consumed by
`Invoke-AutoUpgradeHostToolProbe.ps1`.

The probe requests are authored by the operator on purpose: a probe must exercise a
read-only tool path with a real fixture, which cannot be invented from the package name.

.PARAMETER TxnId
Transaction to bind. The record must exist under `<DshHome>/auto-upgrade/tx`.

.PARAMETER ProbesPath
JSON file with an array of `{ id, tool, request }` probes.

.PARAMETER OutPath
Plan destination. An existing file is refused unless `-Force` is passed.

.PARAMETER PlanPath
Existing plan to validate with `-Check`.

.PARAMETER Check
Read-only validation of `-PlanPath` against the transaction. Exit 0 when usable, 3 when
the plan is stale or points elsewhere, 1 for an invalid invocation.

.PARAMETER DshCommand
Host command both scenes start, normally `dsh`. Defaults to `dsh`.

.PARAMETER DurationWarningMs
Per-probe duration warning threshold recorded in the plan.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$TxnId,
    [string]$ProbesPath,
    [string]$OutPath,
    [string]$PlanPath,
    [switch]$Check,
    [string]$DshCommand = 'dsh',
    [ValidateRange(0, 600000)][int]$DurationWarningMs = 1000,
    [switch]$Force,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$moduleRoot = Join-Path $PSScriptRoot 'lib'
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.ToolProbe.psm1') -Force

function Write-PlanResult {
    param([System.Collections.IDictionary]$Result, [int]$Code)
    $json = ConvertTo-Json -InputObject $Result -Compress -Depth 8
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        Write-TextAtomic -Path $OutputPath -Text ($json + "`n")
    } else {
        Write-Output $json
    }
    exit $Code
}

try {
    $homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
    if (-not $homeResolution.ok) {
        Write-PlanResult ([ordered]@{ ok = $false; status = 'invalid-home'; error = $homeResolution.error }) 1
    }
    $resolvedHome = [string]$homeResolution.path
    if ([string]::IsNullOrWhiteSpace($TxnId)) {
        Write-PlanResult ([ordered]@{ ok = $false; status = 'invalid-arguments'; error = '-TxnId is required' }) 1
    }
    $recordFile = Join-Path $resolvedHome "auto-upgrade\tx\$TxnId.json"
    if (-not (Test-Path -LiteralPath $recordFile)) {
        Write-PlanResult ([ordered]@{ ok = $false; status = 'transaction-not-found'; txnId = $TxnId; error = "no transaction record at $recordFile" }) 1
    }
    $record = Read-TransactionRecord -Path $recordFile
    $phase = [string]$record['phase']
    if ($phase -notin @('rehearsed', 'verified')) {
        Write-PlanResult ([ordered]@{ ok = $false; status = 'not-ready'; txnId = $TxnId; phase = $phase; error = "transaction is '$phase'; build a tool A/B plan only after verify has rehearsed the candidate" }) 1
    }

    if ($Check) {
        if ([string]::IsNullOrWhiteSpace($PlanPath) -or -not (Test-Path -LiteralPath $PlanPath)) {
            Write-PlanResult ([ordered]@{ ok = $false; status = 'invalid-arguments'; error = '-Check requires an existing -PlanPath' }) 1
        }
        $plan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
        $problems = @(Test-AutoUpgradeToolProbePlan -Plan $plan -Record $record)
        if ($problems.Count -gt 0) {
            Write-PlanResult ([ordered]@{ ok = $false; status = 'plan-stale'; txnId = $TxnId; problems = $problems }) 3
        }
        Write-PlanResult ([ordered]@{ ok = $true; status = 'plan-current'; txnId = $TxnId; planPath = (Get-Item -LiteralPath $PlanPath).FullName }) 0
    }

    if ([string]::IsNullOrWhiteSpace($OutPath)) {
        Write-PlanResult ([ordered]@{ ok = $false; status = 'invalid-arguments'; error = '-OutPath is required' }) 1
    }
    if ((Test-Path -LiteralPath $OutPath) -and -not $Force) {
        Write-PlanResult ([ordered]@{ ok = $false; status = 'plan-exists'; txnId = $TxnId; outPath = $OutPath; error = 'refusing to overwrite an existing plan; pass -Force to replace it' }) 1
    }
    if ([string]::IsNullOrWhiteSpace($ProbesPath) -or -not (Test-Path -LiteralPath $ProbesPath)) {
        Write-PlanResult ([ordered]@{ ok = $false; status = 'invalid-arguments'; error = '-ProbesPath must name an existing JSON file with an array of probes' }) 1
    }
    $document = Get-Content -LiteralPath $ProbesPath -Raw | ConvertFrom-Json
    # Accept both a bare array and the documented `{ schemaVersion, probes }` wrapper.
    $probes = @($document)
    if ($null -ne $document.PSObject.Properties['probes']) {
        $version = [string]$document.PSObject.Properties['schemaVersion'].Value
        if (-not [string]::IsNullOrWhiteSpace($version) -and $version -ne '1') {
            Write-PlanResult ([ordered]@{ ok = $false; status = 'invalid-arguments'; error = "probes file schemaVersion '$version' is not supported" }) 1
        }
        $probes = @($document.probes)
    }
    $plan = New-AutoUpgradeToolProbePlan -Record $record -DshCommand $DshCommand -Probes $probes -DurationWarningMs $DurationWarningMs
    $outDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($OutPath))
    if (-not [string]::IsNullOrWhiteSpace($outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
    Write-TextAtomic -Path $OutPath -Text ((ConvertTo-Json -InputObject $plan -Depth 10) + "`n")
    Write-PlanResult ([ordered]@{
            ok        = $true
            status    = 'plan-written'
            txnId     = $TxnId
            planPath  = (Get-Item -LiteralPath $OutPath).FullName
            sceneA    = $plan.sceneA
            sceneB    = $plan.sceneB
            probeCount = @($plan.probes).Count
            nextCommand = "pwsh -File $PSScriptRoot/Invoke-AutoUpgradeHostToolProbe.ps1 -DshHome '$resolvedHome' -PlanPath '$OutPath' -OutPath <tool-ab.json>"
        }) 0
} catch {
    $message = $_.Exception.Message -replace '[\r\n]+', ' '
    Write-PlanResult ([ordered]@{ ok = $false; status = 'failed'; txnId = $TxnId; error = $message }) 1
}

