# N9 M4 automation: fake scheduler only. No test may create a real scheduled task.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Automation.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host 'FAIL automation-bootstrap-next: AutoUpgrade.Automation.psm1 does not exist (expected N9 red)' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-automation-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$statePath = Join-Path $tmp 'state.json'
$policy = @{
    schedule = @{
        lightCron = '5 18 * * *'; deepCron = '5 3 * * 1'
        timezone = 'Asia/Shanghai'; dutySession = 'dedicated'
    }
    mode = @{ core = 'approve'; plugins = 'auto'; self = 'auto'; newInstall = 'explicit' }
}

function New-FakeScheduler {
    $tasks = @{}
    $calls = [System.Collections.Generic.List[object]]::new()
    $adapter = @{
        List = { @($tasks.Values) }.GetNewClosure()
        Create = {
            param($Task)
            $calls.Add([pscustomobject]@{ action = 'create'; id = $Task.id })
            $tasks[$Task.id] = $Task
        }.GetNewClosure()
        Update = {
            param($Task)
            $calls.Add([pscustomobject]@{ action = 'update'; id = $Task.id })
            $tasks[$Task.id] = $Task
        }.GetNewClosure()
        Delete = {
            param($Id)
            $calls.Add([pscustomobject]@{ action = 'delete'; id = $Id })
            $tasks.Remove($Id)
        }.GetNewClosure()
    }
    return @{ adapter = $adapter; tasks = $tasks; calls = $calls }
}

try {
    $fake = New-FakeScheduler
    $scheduler = $fake.adapter
    $dry = Invoke-AutoUpgradeAutomationBootstrap -Policy $policy -StatePath $statePath -Scheduler $scheduler
    Assert-True ([bool]$dry.ok) "automation-dry-run: desired plan is valid ($($dry.error))"
    Assert-Equal 2 @($dry.plan.tasks).Count 'automation-plan: light and deep tasks are planned'
    Assert-Equal 'new_once' ([string]$dry.plan.tasks[0].target) 'automation-plan: both prompts share one dedicated persistent session'
    Assert-Equal 0 $fake.calls.Count 'automation-dry-run: no scheduler side effect without Confirm'
    Assert-True (-not (Test-Path -LiteralPath $statePath)) 'automation-dry-run: no state write without Confirm'

    $first = Invoke-AutoUpgradeAutomationBootstrap -Policy $policy -StatePath $statePath -Scheduler $scheduler -Confirm
    Assert-True ([bool]$first.ok) "automation-create: initial bootstrap succeeds ($($first.error))"
    Assert-Equal 2 @($fake.calls | Where-Object action -eq 'create').Count 'automation-create: exactly two owned tasks'
    Assert-True (Test-Path -LiteralPath $statePath) 'automation-create: durable state exists'
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    Assert-Equal '5 18 * * *' ([string]$state.automation.policySnapshot.lightCron) 'automation-create: schedule parameters are persisted for rebuild comparison'

    $second = Invoke-AutoUpgradeAutomationBootstrap -Policy $policy -StatePath $statePath -Scheduler $scheduler -Confirm
    Assert-True ([bool]$second.ok) "automation-idempotent: repeated bootstrap succeeds ($($second.error))"
    Assert-Equal 2 @($fake.calls | Where-Object action -eq 'create').Count 'automation-idempotent: no duplicate tasks'
    Assert-Equal 2 $fake.tasks.Count 'automation-idempotent: scheduler still has only the two owned tasks'

    # Same window + same kind is a no-op; another kind or another day remains eligible.
    $claim1 = New-AutoUpgradeWindowClaim -State @{} -WindowKey '2026-11-17' -Kind 'plugins'
    Assert-True ([bool]$claim1.shouldRun) 'automation-window: first claim runs'
    $claim2 = New-AutoUpgradeWindowClaim -State $claim1.state -WindowKey '2026-11-17' -Kind 'plugins'
    Assert-True (-not [bool]$claim2.shouldRun) 'automation-window: same-window duplicate is suppressed'
    $claim3 = New-AutoUpgradeWindowClaim -State $claim2.state -WindowKey '2026-11-17' -Kind 'self'
    Assert-True ([bool]$claim3.shouldRun) 'automation-window: another target kind has an independent anchor'
    $claim4 = New-AutoUpgradeWindowClaim -State $claim3.state -WindowKey '2026-11-18' -Kind 'plugins'
    Assert-True ([bool]$claim4.shouldRun) 'automation-window: a new window is eligible'

    $failing = New-FakeScheduler
    $failing.adapter.Create = { param($Task) throw 'fake scheduler unavailable' }
    $failedState = Join-Path $tmp 'failed-state.json'
    $failed = Invoke-AutoUpgradeAutomationBootstrap -Policy $policy -StatePath $failedState -Scheduler $failing.adapter -Confirm
    Assert-True (-not [bool]$failed.ok) 'automation-failure: scheduler failure is not reported as success'
    Assert-Equal 'AUTOMATION_REBUILD_FAILED' ([string]$failed.reasonCode) 'automation-failure: stable rebuild failure reason'
    Assert-True (-not [bool]$failed.canSwitch) 'automation-failure: self-update cannot switch on an unmet rebuild hard gate'
    Assert-Match ([string]$failed.manualCommand) 'Invoke-AutoUpgradeAutomation|automation.*bootstrap' 'automation-failure: entry evidence includes a manual recovery command'
    Assert-Equal 0 $failing.tasks.Count 'automation-failure: no orphan scheduled task remains'

    # A state write failure happens after scheduler mutations. It is still a failed
    # bootstrap, so the tasks created by this invocation must be removed as well.
    $writeFail = New-FakeScheduler
    $blockingParent = Join-Path $tmp 'blocking-parent'
    Set-Content -LiteralPath $blockingParent -Value 'not a directory'
    $unwritableStatePath = Join-Path $blockingParent 'state.json'
    $writeFailed = Invoke-AutoUpgradeAutomationBootstrap -Policy $policy -StatePath $unwritableStatePath -Scheduler $writeFail.adapter -Confirm
    Assert-True (-not [bool]$writeFailed.ok) 'automation-state-failure: an unpersisted bootstrap is not success'
    Assert-Equal 'AUTOMATION_REBUILD_FAILED' ([string]$writeFailed.reasonCode) 'automation-state-failure: stable rebuild failure reason'
    Assert-True (-not [bool]$writeFailed.canSwitch) 'automation-state-failure: self-update cannot switch without persisted task ownership'
    Assert-Equal 0 $writeFail.tasks.Count 'automation-state-failure: tasks created by the failed bootstrap are removed'
    Assert-Match ([string]$writeFailed.manualCommand) 'Invoke-AutoUpgradeAutomation|automation.*bootstrap' 'automation-state-failure: manual recovery command is preserved'

    $source = Get-Content -LiteralPath $modulePath -Raw
    Assert-True ($source -notmatch '(schedule_create|schedule_edit)\s*\(') 'automation-test-boundary: module uses the injected scheduler port, never a hidden real scheduler call'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL automation-bootstrap-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS automation-bootstrap-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
