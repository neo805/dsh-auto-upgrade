#Requires -Version 7.4
# N10 architecture red-first contract: remove only the retired Switch overlay route,
# preserve live activation, and keep online Scan behind the bounded Registry adapter.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$switchPath = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$supervisorPath = Join-Path $root 'scripts\Invoke-AutoUpgradeSupervisor.ps1'
$liveActivationPath = Join-Path $root 'scripts\lib\AutoUpgrade.LiveActivation.psm1'
$scanPath = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'

function Read-PowerShellAst {
    param([Parameter(Mandatory = $true)][string]$Path)

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Path,
        [ref]$tokens,
        [ref]$parseErrors
    )
    Assert-Equal 0 @($parseErrors).Count "ast: parses without errors: $Path"
    return $ast
}

function Get-FunctionAst {
    param(
        [Parameter(Mandatory = $true)]$Ast,
        [Parameter(Mandatory = $true)][string]$Name
    )

    return $Ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq $Name
        }, $true)
}

function Get-CommandAst {
    param(
        [Parameter(Mandatory = $true)]$Ast,
        [Parameter(Mandatory = $true)][string]$Name
    )

    return @($Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq $Name
            }, $true))
}

function Get-DeclaredParameterName {
    param([Parameter(Mandatory = $true)]$Ast)

    if ($null -eq $Ast.ParamBlock) { return @() }
    return @($Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
}

function Get-CommandParameterName {
    param([Parameter(Mandatory = $true)]$Command)

    return @($Command.CommandElements |
        Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
        ForEach-Object { $_.ParameterName })
}

$switchAst = Read-PowerShellAst -Path $switchPath
$switchParameters = @(Get-DeclaredParameterName -Ast $switchAst)
Assert-True ('StagedActivation' -notin $switchParameters) `
    'switch: top-level param block no longer accepts -StagedActivation'

$stagedVariables = @($switchAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.VariableExpressionAst] -and
            $node.VariablePath.UserPath -eq 'StagedActivation'
        }, $true))
Assert-Equal 0 $stagedVariables.Count `
    'switch: no staged migration guard, forwarded variable, or legacy conditional remains'

Assert-True ($null -eq (Get-FunctionAst -Ast $switchAst -Name 'Invoke-SwitchStagedActivation')) `
    'switch: legacy Invoke-SwitchStagedActivation overlay helper is removed'
$legacyOverlayCalls = @(
    @(Get-CommandAst -Ast $switchAst -Name 'Invoke-SwitchStagedActivation') +
    @(Get-CommandAst -Ast $switchAst -Name 'Invoke-AutoUpgradeStagedActivation')
)
Assert-Equal 0 $legacyOverlayCalls.Count `
    'switch: no command calls the retired Switch/pure candidate-overlay helpers'

$postcheckAst = Get-FunctionAst -Ast $switchAst -Name 'Invoke-PostcheckEvidence'
Assert-True ($null -ne $postcheckAst) 'switch: ordinary Postcheck evidence function remains'
if ($null -ne $postcheckAst) {
    $postcheckParameters = @(Get-DeclaredParameterName -Ast $postcheckAst.Body)
    Assert-True ('StagedActivation' -notin $postcheckParameters) `
        'postcheck: StagedActivation parameter is removed'
    $postcheckStagedVariables = @($postcheckAst.Body.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $node.VariablePath.UserPath -eq 'StagedActivation'
            }, $true))
    Assert-Equal 0 $postcheckStagedVariables.Count `
        'postcheck: no staged overlay execution or failure-merging branch remains'
}

$liveActivationAst = Read-PowerShellAst -Path $liveActivationPath
Assert-True ($null -ne (Get-FunctionAst -Ast $liveActivationAst -Name 'Invoke-AutoUpgradeLiveStagedActivation')) `
    'live: Invoke-AutoUpgradeLiveStagedActivation production primitive is preserved'

$supervisorAst = Read-PowerShellAst -Path $supervisorPath
$liveCalls = @(Get-CommandAst -Ast $supervisorAst -Name 'Invoke-AutoUpgradeLiveStagedActivation')
Assert-True ($liveCalls.Count -gt 0) `
    'supervisor: default live path still invokes Invoke-AutoUpgradeLiveStagedActivation'
$requiredLiveParameters = @(
    'ConfigText', 'Bundles', 'BatchSize', 'CommitEnabledSet',
    'StopHost', 'StartHost', 'ProbeHost', 'RollbackCore', 'DetectConcurrentHost'
)
$wiredLiveCalls = @($liveCalls | Where-Object {
        $parameters = @(Get-CommandParameterName -Command $_)
        @($requiredLiveParameters | Where-Object { $_ -notin $parameters }).Count -eq 0
    })
Assert-True ($wiredLiveCalls.Count -gt 0) `
    'supervisor: live call retains baseline/batch/final host, rollback, and concurrency wiring'

$scanAst = Read-PowerShellAst -Path $scanPath
Assert-True ($null -eq (Get-FunctionAst -Ast $scanAst -Name 'Get-NpmDistTags')) `
    'scan: legacy Get-NpmDistTags function definition is removed'
Assert-Equal 0 @(Get-CommandAst -Ast $scanAst -Name 'Get-NpmDistTags').Count `
    'scan: no command invokes legacy Get-NpmDistTags'

$registryCalls = @(Get-CommandAst -Ast $scanAst -Name 'Invoke-AutoUpgradeRegistryScan')
Assert-True ($registryCalls.Count -gt 0) `
    'scan: online lookup still goes through Invoke-AutoUpgradeRegistryScan'
$requiredRegistryParameters = @('Packages', 'BudgetMs', 'NowUtc', 'RegistryQuerier')
$boundedRegistryCalls = @($registryCalls | Where-Object {
        $parameters = @(Get-CommandParameterName -Command $_)
        @($requiredRegistryParameters | Where-Object { $_ -notin $parameters }).Count -eq 0
    })
Assert-True ($boundedRegistryCalls.Count -gt 0) `
    'scan: Registry call retains packages, global budget, clock, and injected querier'

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL n10-architecture-contract: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS n10-architecture-contract: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
