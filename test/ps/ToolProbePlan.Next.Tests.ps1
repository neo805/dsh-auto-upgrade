#requires -Version 7.0
<#
.SYNOPSIS
    The tool A/B matrix needs an official plan generator bound to a real transaction.

.DESCRIPTION
    A plugin upgrade stops at `rehearsed` because the tool-level A/B matrix is a hard gate,
    and nothing in the shipped scripts produced a plan: only the host probe runner existed.
    These assertions cover the generator that computes both scene descriptors from the
    transaction record (live profile + shadow candidate), the validation that refuses
    changed bytes or a plan pointing elsewhere, the CLI contract, and the operator-facing
    next actions that turn a rehearsed plugin transaction into a verified one.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$toolProbeModule = Join-Path $root 'scripts\lib\AutoUpgrade.ToolProbe.psm1'
$isolationModule = Join-Path $root 'scripts\lib\AutoUpgrade.Isolation.psm1'
$planScript = Join-Path $root 'scripts\New-AutoUpgradeToolProbePlan.ps1'
Import-Module $coreModule -Force
Import-Module $toolProbeModule -Force
Import-Module $isolationModule -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-toolplan-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'
$txnId = 'web-20261129043240-711d98'
$liveProfile = Join-Path $fixtureHome 'profiles\web'
$candidateProfile = Join-Path $fixtureHome "auto-upgrade\shadow\$txnId\home\profiles\web"
$recordPath = Join-Path $fixtureHome "auto-upgrade\tx\$txnId.json"

function New-Profile {
    param([string]$Path, [string]$Marker)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Value (ConvertTo-Json -Compress -Depth 5 -InputObject ([ordered]@{
                name         = 'web'
                version      = '0.0.0'
                dependencies = [ordered]@{ 'dsh-excel-chat' = $Marker }
            })) -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Path 'cordis.patch.yml') -Value "- insert: []`n# $Marker`n" -Encoding utf8
}

function New-Record {
    param([string]$HomeRoot, [string]$Live, [string]$Candidate, [string]$Id)
    $fingerprint = (Get-ProfileContentFingerprint -ProfilePath $Candidate).hash
    return [ordered]@{
        txnId                      = $Id
        schemaVersion              = 4
        kind                       = 'upgrade'
        phase                      = 'rehearsed'
        profile                    = 'web'
        livePath                   = $Live
        candidatePath              = $Candidate
        candidateContentFingerprint = $fingerprint
        candidateManifestFingerprint = 'manifest-fingerprint'
        baseManifestFingerprint    = 'base-fingerprint'
        verificationLevel          = 'rehearsed'
        readyToPromote             = $false
        evidenceComplete           = $true
        recordPath                 = (Join-Path $HomeRoot "auto-upgrade\tx\$Id.json")
        target                     = [ordered]@{
            plugin        = 'dsh-excel-chat'
            requestedSpec = '0.45.0'
            sourceKind    = 'npm'
        }
    }
}

function Get-PlanProblems {
    param([object]$Plan, [object]$Record)
    try {
        return @(Test-AutoUpgradeToolProbePlan -Plan $Plan -Record $Record)
    } catch {
        return @($_.Exception.Message)
    }
}

try {
    New-Profile -Path $liveProfile -Marker 'live-043'
    New-Profile -Path $candidateProfile -Marker 'candidate-045'
    $record = New-Record -HomeRoot $fixtureHome -Live $liveProfile -Candidate $candidateProfile -Id $txnId
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $recordPath) | Out-Null
    Set-Content -LiteralPath $recordPath -Value (ConvertTo-Json -Depth 10 -InputObject $record) -Encoding utf8
    $probes = @(
        [ordered]@{ id = 'excel-profile'; tool = 'excel_profile'; request = [ordered]@{ operation = 'profile'; path = 'fixture.xlsx' } }
        [ordered]@{ id = 'excel-read'; tool = 'excel_read'; request = [ordered]@{ operation = 'read'; path = 'fixture.xlsx'; range = 'A1:B2' } }
    )

    # --- generated plan binds both scenes to the transaction --------------------------
    $plan = New-AutoUpgradeToolProbePlan -Record $record -DshCommand (Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd') -Probes $probes
    Assert-Equal 1 $plan.schemaVersion 'plan: schema version'
    Assert-Equal $txnId $plan.txnId 'plan: transaction id'
    Assert-Equal 'web' $plan.profile 'plan: profile'
    Assert-Equal (Get-Item -LiteralPath $liveProfile).FullName $plan.sceneA.profilePath 'plan: scene A profile is the live profile'
    Assert-Equal (Get-Item -LiteralPath $candidateProfile).FullName $plan.sceneB.profilePath 'plan: scene B profile is the candidate'
    Assert-Equal (Get-Item -LiteralPath $fixtureHome).FullName $plan.sceneA.dshHome 'plan: scene A home is the live home'
    Assert-Equal (Get-Item -LiteralPath (Split-Path -Parent (Split-Path -Parent $candidateProfile))).FullName $plan.sceneB.dshHome 'plan: scene B home is the shadow home'
    Assert-Equal (Get-ProfileInstallGraphFingerprint -ProfilePath $liveProfile).hash $plan.sceneA.candidateHash 'plan: scene A hash is the live install graph'
    Assert-Equal $record.candidateContentFingerprint $plan.sceneB.candidateHash 'plan: scene B hash is the frozen candidate content'
    Assert-True ($plan.sceneA.hostIdentity -cne $plan.sceneB.hostIdentity) 'plan: scene identities are distinct'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$plan.sceneA.hostIdentity)) 'plan: scene A identity is present'
    Assert-Equal 2 @($plan.probes).Count 'plan: probes are preserved'
    Assert-Equal 'excel_profile' $plan.probes[0].tool 'plan: first probe tool'
    Assert-Equal 'fixture.xlsx' $plan.probes[0].request.path 'plan: probe request is preserved'
    Assert-Equal 0 (Get-PlanProblems -Plan $plan -Record $record).Count 'plan: generated plan validates'

    # --- changed candidate bytes are refused ----------------------------------------
    Add-Content -LiteralPath (Join-Path $candidateProfile 'cordis.patch.yml') -Value '# drift' -Encoding utf8
    $driftThrew = $false
    try { $null = New-AutoUpgradeToolProbePlan -Record $record -DshCommand 'dsh.cmd' -Probes $probes } catch { $driftThrew = $true; $driftMessage = $_.Exception.Message }
    Assert-True $driftThrew 'plan: changed candidate bytes are refused'
    Assert-Match ([string]$driftMessage) 'candidate' 'plan: refusal names the candidate'
    $drifted = Get-PlanProblems -Plan $plan -Record $record
    Assert-True ($drifted.Count -gt 0) 'plan: validation reports drifted candidate bytes'
    Set-Content -LiteralPath (Join-Path $candidateProfile 'cordis.patch.yml') -Value "- insert: []`n# candidate-045`n" -Encoding utf8

    # --- incomplete input is refused ------------------------------------------------
    $noProbesThrew = $false
    try { $null = New-AutoUpgradeToolProbePlan -Record $record -DshCommand 'dsh.cmd' -Probes @() } catch { $noProbesThrew = $true }
    Assert-True $noProbesThrew 'plan: empty probe list is refused'
    $duplicateThrew = $false
    try {
        $null = New-AutoUpgradeToolProbePlan -Record $record -DshCommand 'dsh.cmd' -Probes @(
            @{ id = 'same'; tool = 'excel_profile'; request = @{} }
            @{ id = 'same'; tool = 'excel_read'; request = @{} }
        )
    } catch { $duplicateThrew = $true }
    Assert-True $duplicateThrew 'plan: duplicate probe ids are refused'
    $missingToolThrew = $false
    try { $null = New-AutoUpgradeToolProbePlan -Record $record -DshCommand 'dsh.cmd' -Probes @(@{ id = 'x'; request = @{} }) } catch { $missingToolThrew = $true }
    Assert-True $missingToolThrew 'plan: a probe without a tool is refused'

    # --- a plan pointing at another profile is refused ------------------------------
    $tampered = $plan.PSObject.Copy()
    $tampered.sceneA = [ordered]@{ dshCommand = 'dsh.cmd'; dshHome = $fixtureHome; profilePath = (Join-Path $fixtureHome 'profiles\other'); hostIdentity = 'live:other'; candidateHash = $plan.sceneA.candidateHash }
    $tamperedProblems = Get-PlanProblems -Plan $tampered -Record $record
    Assert-True ($tamperedProblems.Count -gt 0) 'plan: scene A must be the transaction live profile'
    $hashMismatch = $plan.PSObject.Copy()
    $hashMismatch.sceneB = [ordered]@{ dshCommand = 'dsh.cmd'; dshHome = $plan.sceneB.dshHome; profilePath = $plan.sceneB.profilePath; hostIdentity = $plan.sceneB.hostIdentity; candidateHash = 'not-the-frozen-hash' }
    Assert-True ((Get-PlanProblems -Plan $hashMismatch -Record $record).Count -gt 0) 'plan: scene B hash must equal the frozen candidate hash'

    # --- CLI contract --------------------------------------------------------------
    $planPath = Join-Path $tmp 'plan.json'
    $probePath = Join-Path $tmp 'probes.json'
    Set-Content -LiteralPath $probePath -Value (ConvertTo-Json -Depth 8 -InputObject $probes) -Encoding utf8
    $cli = Invoke-Script -Arguments @($planScript, '-DshHome', $fixtureHome, '-TxnId', $txnId, '-ProbesPath', $probePath, '-OutPath', $planPath, '-DshCommand', (Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd'))
    Assert-Equal 0 $cli.code 'cli: generating a plan exits zero'
    Assert-True (Test-Path -LiteralPath $planPath) 'cli: plan file is written'
    $written = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
    Assert-Equal $txnId $written.txnId 'cli: written plan carries the transaction id'
    Assert-Equal 2 @($written.probes).Count 'cli: written plan carries the probes'
    Assert-Match ([string]$cli.text) '-DshHome' 'cli: the follow-up command names the home explicitly'

    # the documented probes file uses a schemaVersion wrapper; both shapes must work
    $wrappedPath = Join-Path $tmp 'probes-wrapped.json'
    Set-Content -LiteralPath $wrappedPath -Value (ConvertTo-Json -Depth 8 -InputObject ([ordered]@{ schemaVersion = 1; probes = $probes })) -Encoding utf8
    $wrappedPlan = Join-Path $tmp 'plan-wrapped.json'
    $wrapped = Invoke-Script -Arguments @($planScript, '-DshHome', $fixtureHome, '-TxnId', $txnId, '-ProbesPath', $wrappedPath, '-OutPath', $wrappedPlan, '-DshCommand', (Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd'))
    Assert-Equal 0 $wrapped.code 'cli: a wrapped probes file is accepted'
    $wrappedDoc = Get-Content -LiteralPath $wrappedPlan -Raw | ConvertFrom-Json
    Assert-Equal 2 @($wrappedDoc.probes).Count 'cli: the wrapped file contributes the same probes'

    $overwrite = Invoke-Script -Arguments @($planScript, '-DshHome', $fixtureHome, '-TxnId', $txnId, '-ProbesPath', $probePath, '-OutPath', $planPath)
    Assert-True ($overwrite.code -ne 0) 'cli: an existing plan is not overwritten silently'

    $checkOk = Invoke-Script -Arguments @($planScript, '-DshHome', $fixtureHome, '-TxnId', $txnId, '-PlanPath', $planPath, '-Check')
    Assert-Equal 0 $checkOk.code 'cli: -Check accepts a matching plan'
    $badPlanPath = Join-Path $tmp 'plan-bad.json'
    Set-Content -LiteralPath $badPlanPath -Value (ConvertTo-Json -Depth 8 -InputObject $tampered) -Encoding utf8
    $checkBad = Invoke-Script -Arguments @($planScript, '-DshHome', $fixtureHome, '-TxnId', $txnId, '-PlanPath', $badPlanPath, '-Check')
    Assert-True ($checkBad.code -ne 0) 'cli: -Check refuses a plan that points elsewhere'

    # --- verify wires the chain into its report -------------------------------------
    $verifyPath = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
    $verifyAst = [System.Management.Automation.Language.Parser]::ParseFile($verifyPath, [ref]$null, [ref]$null)
    $commands = @($verifyAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
    Assert-True ($commands -contains 'Get-AutoUpgradeToolProbeNextActions') 'wiring: verify asks for the tool-probe chain'
    $verifyText = Get-Content -LiteralPath $verifyPath -Raw
    Assert-Match $verifyText 'ProfileInUse' 'wiring: verify passes the profile-in-use precondition'
    # --- operator next actions ------------------------------------------------------
    $actions = @(Get-AutoUpgradeToolProbeNextActions -TxnId $txnId -Profile 'web' -Plugin 'dsh-excel-chat' -Spec '0.45.0' `
            -CandidatePath $candidateProfile -ScriptRoot 'S' -DshHome '$env:DSH_HOME' -ProfileInUse $true)
    Assert-Equal 4 @($actions).Count 'actions: four ordered choices'
    Assert-Equal 'generate-tool-probe-plan' $actions[0].action 'actions: plan generation comes first'
    Assert-Match ([string]$actions[0].command) 'New-AutoUpgradeToolProbePlan\.ps1' 'actions: plan generation is runnable'
    Assert-Match ([string]$actions[0].command) ([regex]::Escape($txnId)) 'actions: plan generation names the transaction'
    Assert-Equal 'run-tool-probe' $actions[1].action 'actions: probe run second'
    Assert-Match ([string]$actions[1].command) 'Invoke-AutoUpgradeHostToolProbe\.ps1' 'actions: probe run is runnable'
    Assert-Match ([string]$actions[1].command) '-DshHome' 'actions: the probe run names the home explicitly'
    Assert-Equal 'reverify-with-matrix' $actions[2].action 'actions: matrix binding re-verify third'
    Assert-Match ([string]$actions[2].command) '-SkipInstall' 'actions: re-verify stages the existing candidate'
    Assert-Match ([string]$actions[2].command) '-ToolProbePath' 'actions: re-verify consumes the matrix'
    Assert-Equal 'stop-host-before-promote' $actions[3].action 'actions: the promotion precondition is last'
    $notInUse = @(Get-AutoUpgradeToolProbeNextActions -TxnId $txnId -Profile 'web' -Plugin 'dsh-excel-chat' -Spec '0.45.0' `
            -CandidatePath $candidateProfile -ScriptRoot 'S' -DshHome '$env:DSH_HOME')
    Assert-Equal 3 @($notInUse).Count 'actions: the stop-host step appears only when the profile is in use'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)")
} finally {
    if (Test-Path -LiteralPath $tmp) { [System.IO.Directory]::Delete($tmp, $true) }
}

if ($script:Failures.Count -gt 0) {
    Write-Host ("FAIL tool-probe-plan: {0} failure(s), {1} assertion(s)" -f $script:Failures.Count, $script:Assertions) -ForegroundColor Red
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS tool-probe-plan: $($script:Assertions) assertions"
exit 0



