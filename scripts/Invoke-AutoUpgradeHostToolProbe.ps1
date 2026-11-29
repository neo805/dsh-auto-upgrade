#requires -Version 7.4
<#
.SYNOPSIS
Run the same deterministic tool plan against two real DSH hosts and emit the
tool-ab-v1 report.

.DESCRIPTION
The plan names two isolated hosts (sceneA and sceneB), each with its own
DshCommand, DshHome and ProfilePath. A temporary patch inserts the host-probe
plugin into each process; the plugin calls ctx.tools.execute in-process. The two
reports are joined by the same matrix used by the fixture transport.

This command boots real hosts. It does not touch Desktop, stop a foreign host or
change the live profile. Use it only against a transaction candidate or an
isolated test profile.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$PlanPath,
    [Parameter(Mandatory = $true)][string]$OutPath,
    [ValidateRange(30, 600)][int]$TimeoutSeconds = 180,
    [switch]$FailOnVeto
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$moduleRoot = Join-Path $PSScriptRoot 'lib'
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.HostToolProbe.psm1') -Force

function Get-Optional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

try {
    $plan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
    if ([int](Get-Optional -Object $plan -Name 'schemaVersion') -ne 1) { throw 'host A/B plan has an unsupported schemaVersion' }
    $sceneA = Get-Optional -Object $plan -Name 'sceneA'
    $sceneB = Get-Optional -Object $plan -Name 'sceneB'
    $probes = @(Get-Optional -Object $plan -Name 'probes')
    if ($null -eq $sceneA -or $null -eq $sceneB -or $probes.Count -eq 0) { throw 'host A/B plan requires sceneA, sceneB and probes' }

    $runner = {
        param($scene, $spec, $reportPath)
        $command = [string](Get-Optional -Object $spec -Name 'dshCommand')
        $dshHome = [string](Get-Optional -Object $spec -Name 'dshHome')
        $profilePath = [string](Get-Optional -Object $spec -Name 'profilePath')
        $profileName = [string](Get-Optional -Object $spec -Name 'profile')
        $hostIdentity = [string](Get-Optional -Object $spec -Name 'hostIdentity')
        $candidateHash = [string](Get-Optional -Object $spec -Name 'candidateHash')
        if ([string]::IsNullOrWhiteSpace($command) -or [string]::IsNullOrWhiteSpace($dshHome) -or
            [string]::IsNullOrWhiteSpace($profilePath) -or [string]::IsNullOrWhiteSpace($hostIdentity) -or
            [string]::IsNullOrWhiteSpace($candidateHash)) {
            throw "host A/B scene $scene is incomplete"
        }
        Invoke-AutoUpgradeHostProbeScene -DshCommand $command -DshHome $dshHome -ProfilePath $profilePath `
            -ProfileName $profileName -Scene $scene -HostIdentity $hostIdentity -CandidateHash $candidateHash -Probes $probes `
            -OutPath $reportPath -TimeoutSeconds $TimeoutSeconds
    }
    $result = Invoke-AutoUpgradeHostToolAb -Plan $plan -SceneRunner $runner -OutPath $OutPath
    $summary = Get-Optional -Object $result -Name 'summary'
    $veto = [bool](Get-Optional -Object $summary -Name 'veto')
    if ($veto -and $FailOnVeto) { exit 2 }
    exit 0
} catch {
    $message = $_.Exception.Message -replace '[\r\n]+', ' '
    [Console]::Error.WriteLine("host tool A/B probe failed: $message")
    exit 1
}
