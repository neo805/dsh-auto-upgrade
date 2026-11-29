#requires -Version 7.0
<#
.SYNOPSIS
    A tool A/B plan must survive host writes and carry a launchable dsh command.

.DESCRIPTION
    Two defects surfaced in a real successful upgrade:
      * scene A was bound to candidate-content-v2, which hashes every byte of the live
        profile. Hosts rewrite runtime state (.effort-router/state.json, logs, settings) on
        every turn, so a plan went stale between the plan and the probe.
      * the plan recorded the bare name `dsh`; Start-Process cannot launch dsh.ps1, so every
        probe died with "%1 is not a valid Win32 application" until the operator found the
        .cmd shim by hand.
    Scene A now binds to the install graph (declared ranges + resolved versions + bundles),
    and both the plan generator and the scene runner resolve the executable shim.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$toolProbeModule = Join-Path $root 'scripts\lib\AutoUpgrade.ToolProbe.psm1'
$hostProbeModule = Join-Path $root 'scripts\lib\AutoUpgrade.HostToolProbe.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
Import-Module $coreModule -Force
Import-Module $toolProbeModule -Force
$hostModule = Import-Module $hostProbeModule -Force -PassThru

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-toolstable-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$txnId = 'web-20261129165852-725a06'
$liveProfile = Join-Path $fixtureHome 'profiles\web'
$candidateProfile = Join-Path $fixtureHome "auto-upgrade\shadow\$txnId\home\profiles\web"
$shimDir = Join-Path $tmp 'shim'

function New-Profile {
    param([string]$Path, [string]$InstalledVersion)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Value (ConvertTo-Json -Compress -Depth 5 -InputObject ([ordered]@{
                name         = 'web'
                version      = '0.0.0'
                dependencies = [ordered]@{ 'dsh-excel-chat' = '^0.45.0' }
                dsh          = [ordered]@{ profile = [ordered]@{ bundles = @('@deepseek-ai/dsh-base', 'dsh-excel-chat') } }
            })) -Encoding utf8
    $pkgDir = Join-Path $Path 'node_modules\dsh-excel-chat'
    New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
    Set-Content -LiteralPath (Join-Path $pkgDir 'package.json') -Value (ConvertTo-Json -Compress -InputObject ([ordered]@{
                name = 'dsh-excel-chat'; version = $InstalledVersion
            })) -Encoding utf8
}

try {
    New-Profile -Path $liveProfile -InstalledVersion '0.43.0'
    New-Profile -Path $candidateProfile -InstalledVersion '0.45.0'

    $graphBefore = (Get-ProfileInstallGraphFingerprint -ProfilePath $liveProfile).hash
    Assert-Match $graphBefore '^[0-9a-f]{64}$' 'install-graph: hash is a 64-char digest'

    # The host continuously rewrites runtime state under the profile.
    $runtimeDir = Join-Path $liveProfile '.effort-router'
    New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null
    Set-Content -LiteralPath (Join-Path $runtimeDir 'state.json') -Value '{"turn":1}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $liveProfile 'settings.yaml') -Value 'turn: 1' -Encoding utf8
    Assert-Equal $graphBefore (Get-ProfileInstallGraphFingerprint -ProfilePath $liveProfile).hash 'install-graph: runtime state does not move the fingerprint'

    Set-Content -LiteralPath (Join-Path $runtimeDir 'state.json') -Value '{"turn":2}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $liveProfile 'cordis.yml') -Value "- insert: []`n" -Encoding utf8
    Assert-Equal $graphBefore (Get-ProfileInstallGraphFingerprint -ProfilePath $liveProfile).hash 'install-graph: rewriting runtime files does not move the fingerprint'

    # A real install change must move it.
    $pkgPath = Join-Path $liveProfile 'node_modules\dsh-excel-chat\package.json'
    Set-Content -LiteralPath $pkgPath -Value (ConvertTo-Json -Compress -InputObject ([ordered]@{ name = 'dsh-excel-chat'; version = '0.44.0' })) -Encoding utf8
    $graphChanged = (Get-ProfileInstallGraphFingerprint -ProfilePath $liveProfile).hash
    Assert-True ($graphChanged -cne $graphBefore) 'install-graph: a resolved version change moves the fingerprint'
    Set-Content -LiteralPath $pkgPath -Value (ConvertTo-Json -Compress -InputObject ([ordered]@{ name = 'dsh-excel-chat'; version = '0.43.0' })) -Encoding utf8

    $record = [ordered]@{
        txnId                        = $txnId
        schemaVersion                = 4
        kind                         = 'upgrade'
        phase                        = 'rehearsed'
        profile                      = 'web'
        livePath                     = $liveProfile
        candidatePath                = $candidateProfile
        candidateContentFingerprint  = (Get-ProfileContentFingerprint -ProfilePath $candidateProfile).hash
        candidateManifestFingerprint = 'manifest-fingerprint'
        baseManifestFingerprint      = 'base-fingerprint'
        verificationLevel            = 'rehearsed'
        readyToPromote               = $false
        evidenceComplete             = $true
        target                       = [ordered]@{ plugin = 'dsh-excel-chat'; requestedSpec = '0.45.0'; sourceKind = 'npm' }
    }

    $probes = @([ordered]@{ id = 'status'; tool = 'excel_status'; request = [ordered]@{ action = 'status' } })
    $plan = New-AutoUpgradeToolProbePlan -Record $record -DshCommand 'dsh' -Probes $probes
    Assert-Equal (Get-ProfileInstallGraphFingerprint -ProfilePath $liveProfile).hash $plan.sceneA.candidateHash 'plan: scene A hash is the live install graph'
    Assert-Equal $record.candidateContentFingerprint $plan.sceneB.candidateHash 'plan: scene B hash is the frozen candidate content'
    Assert-Equal 0 @(Test-AutoUpgradeToolProbePlan -Plan $plan -Record $record).Count 'plan: a freshly built plan validates'

    # A host turn after the plan must not invalidate it any more.
    Set-Content -LiteralPath (Join-Path $runtimeDir 'state.json') -Value '{"turn":3}' -Encoding utf8
    Assert-Equal 0 @(Test-AutoUpgradeToolProbePlan -Plan $plan -Record $record).Count 'plan: a later host write does not invalidate the plan'

    # ...but a changed candidate still does.
    Set-Content -LiteralPath (Join-Path $candidateProfile 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $stale = @(Test-AutoUpgradeToolProbePlan -Plan $plan -Record $record)
    Assert-True ($stale.Count -gt 0) 'plan: a changed candidate is still reported stale'
    Remove-Item -LiteralPath (Join-Path $candidateProfile 'cordis.patch.yml') -ErrorAction SilentlyContinue

    # The recorded command must be launchable, not a .ps1 the host cannot start.
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
    Set-Content -LiteralPath (Join-Path $shimDir 'dsh.ps1') -Value 'exit 0' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $shimDir 'dsh.cmd') -Value '@echo off' -Encoding utf8
    $previousPath = $env:PATH
    try {
        $env:PATH = "$shimDir;$previousPath"
        $resolvedPlan = New-AutoUpgradeToolProbePlan -Record $record -DshCommand 'dsh' -Probes $probes
        Assert-Match ([string]$resolvedPlan.sceneA.dshCommand) '(?i)\.cmd$' 'plan: a bare dsh resolves to the .cmd shim'
        $resolvedScene = & $hostModule { param($command) Resolve-AutoUpgradeHostProbeExecutable -DshCommand $command } 'dsh'
        Assert-Match ([string]$resolvedScene) '(?i)\.cmd$' 'scene: the runner resolves a bare dsh to the .cmd shim'
        $resolvedPs1 = & $hostModule { param($command) Resolve-AutoUpgradeHostProbeExecutable -DshCommand $command } (Join-Path $shimDir 'dsh.ps1')
        Assert-Match ([string]$resolvedPs1) '(?i)\.cmd$' 'scene: a .ps1 shim resolves to its .cmd sibling'
    } finally {
        $env:PATH = $previousPath
    }

    $verifyText = Get-Content -LiteralPath $verifyScript -Raw
    Assert-True ($verifyText.Contains('Get-ProfileInstallGraphFingerprint')) 'verify: the live scene check uses the install graph'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    if (Test-Path -LiteralPath $tmp) {
        [System.IO.Directory]::Delete($tmp, $true)
    }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL tool-probe-stability: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS tool-probe-stability: $($script:Assertions) assertions"
exit 0
