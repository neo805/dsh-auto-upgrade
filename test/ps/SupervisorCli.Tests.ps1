# T6-R1: the supervisor must have an explicit external CLI, not only an in-process helper.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$scriptPath = Join-Path $PSScriptRoot '..\..\scripts\Invoke-AutoUpgradeSupervisor.ps1'
if (-not (Test-Path $scriptPath)) {
    Write-Host 'FAIL [T6-R1/contract] Invoke-AutoUpgradeSupervisor.ps1 is missing' -ForegroundColor Red
    exit 1
}
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $scriptPath), [ref]$tokens, [ref]$errors)
Assert-Equal 0 @($errors).Count 'T6-R1: supervisor CLI parses'
$parameters = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] }, $true) | ForEach-Object { $_.Name.VariablePath.UserPath })
foreach ($name in @('QueueRoot','TxnId','WorkerId','Start','Resume','Once','Confirm')) {
    Assert-True ($parameters -contains $name) "T6-R1: supervisor exposes -$name"
}
Assert-True ($parameters -notcontains 'Token' -and $parameters -notcontains 'Cookie') 'T6-R1: supervisor CLI never accepts web secrets'
$text = Get-Content -Raw $scriptPath
Assert-Match $text 'AutoUpgrade\.Supervisor\.psm1' 'T6-R1: CLI uses the durable supervisor module'
Assert-Match $text 'CONCURRENT_HOST_DETECTED|intervention' 'T6-R1: CLI persists intervention state'

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL supervisor-cli: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS supervisor-cli: $($script:Assertions) assertions"
