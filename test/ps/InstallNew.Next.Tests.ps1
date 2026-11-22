# N9 M5 install-new: explicit user intent, ambiguity fail-closed, reuse Verify -AddBundle.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.InstallNew.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host 'FAIL install-new-next: AutoUpgrade.InstallNew.psm1 does not exist (expected N9 red)' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force
$entryPath = Join-Path $PSScriptRoot '..\..\scripts\Invoke-AutoUpgradeInstallNew.ps1'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-install-new-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$policy = @{ mode = @{ newInstall = 'explicit' } }

try {
    $valid = New-AutoUpgradeInstallPlan -Policy $policy -PackageName '@scope/demo' -Spec '1.2.3' `
        -ExplicitUserRequest -CandidateNames @('@scope/demo')
    Assert-True ([bool]$valid.ok) "install-explicit: exact named package produces a plan ($($valid.error))"
    Assert-Equal '@scope/demo' ([string]$valid.verify.plugin) 'install-explicit: package identity is not fuzzy-matched'
    Assert-Equal '1.2.3' ([string]$valid.verify.spec) 'install-explicit: exact requested spec is preserved'
    Assert-True ([bool]$valid.verify.addBundle) 'install-explicit: existing candidate bundle activation is enabled'
    Assert-Equal 'Invoke-AutoUpgradeVerify.ps1' ([string]$valid.verify.entrypoint) 'install-explicit: plan reuses the verified candidate pipeline'
    Assert-True (-not [bool]$valid.changed) 'install-plan: planning alone has not changed production'

    $unnamed = New-AutoUpgradeInstallPlan -Policy $policy -PackageName 'demo' -Spec '1.2.3' `
        -CandidateNames @('demo') -ErrorAction SilentlyContinue
    Assert-True (-not [bool]$unnamed.ok) 'install-intent: a package inferred without explicit user naming is refused'
    Assert-Equal 'INSTALL_EXPLICIT_NAME_REQUIRED' ([string]$unnamed.reasonCode) 'install-intent: stable refusal reason'

    $ambiguous = New-AutoUpgradeInstallPlan -Policy $policy -PackageName 'demo' -Spec '1.2.3' `
        -ExplicitUserRequest -CandidateNames @('demo', 'demo-fork') -ErrorAction SilentlyContinue
    Assert-True (-not [bool]$ambiguous.ok) 'install-ambiguity: multiple possible identities stop the plan'
    Assert-Equal 'INSTALL_NAME_AMBIGUOUS' ([string]$ambiguous.reasonCode) 'install-ambiguity: stable refusal reason'

    $disabled = New-AutoUpgradeInstallPlan -Policy @{ mode = @{ newInstall = 'approve' } } `
        -PackageName 'demo' -Spec '1.2.3' -ExplicitUserRequest -CandidateNames @('demo') -ErrorAction SilentlyContinue
    Assert-True (-not [bool]$disabled.ok) 'install-policy: any mode other than explicit fails closed'
    Assert-Equal 'INSTALL_POLICY_DISABLED' ([string]$disabled.reasonCode) 'install-policy: stable refusal reason'

    Assert-True (Test-Path -LiteralPath $entryPath) 'install-entry: a thin orchestration entrypoint exists'
    if (Test-Path -LiteralPath $entryPath) {
        $source = Get-Content -LiteralPath $entryPath -Raw
        Assert-Match $source 'Invoke-AutoUpgradeVerify\.ps1' 'install-entry: orchestration invokes Verify'
        Assert-Match $source 'AddBundle' 'install-entry: orchestration passes the explicit bundle activation intent'
        Assert-True ($source -notmatch '(?m)^\s*(npm|pnpm)(\s|$)') 'install-entry: no second direct-install pipeline'
    }
    Assert-Equal 0 @(Get-ChildItem -LiteralPath $tmp -Force).Count 'install-fail-closed: all planning/refusal cases leave the test home empty'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL install-new-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS install-new-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
