# Boot isolation: candidate hosts must not reach production daemon state.
# Run: pwsh -File test/ps/BootIsolation.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Gates.psm1'
if (-not (Test-Path $modulePath)) { Write-Host 'FAIL: gates module not found' -ForegroundColor Red; exit 1 }
Import-Module $modulePath -Force

$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-bootiso-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'profiles\demo') | Out-Null
Set-Content -LiteralPath (Join-Path $tmp 'profiles\demo\package.json') -Encoding utf8 `
    -Value '{"name":"demo","dsh":{"profile":{"bundles":["billion-context"]}}}'

function With-Env {
    param([hashtable]$Set, [scriptblock]$Body)
    $saved = @{}
    foreach ($key in $Set.Keys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, [string]$Set[$key])
    }
    try { & $Body } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    }
}

function New-ProductionHome {
    param([string]$Root)
    $instances = Join-Path $Root '.local\state\billion-context\instances'
    New-Item -ItemType Directory -Force -Path $instances | Out-Null
    Set-Content -LiteralPath (Join-Path $instances 'seed.json') -Encoding utf8 -Value '{"pid":1}'
    return (Join-Path $instances 'seed.json')
}

try {
    # ------------------------------------------------------------ sandbox contains the daemon
    $sandboxRoot = Join-Path $tmp 'sandbox'
    $sandboxed = With-Env @{ FAKE_DAEMON_BUNDLE = 'billion-context' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 `
            -SandboxRoot $sandboxRoot -RequireDaemonIsolation
    }
    Assert-True $sandboxed.ok "sandbox: daemon bundle boots inside the sandbox ($($sandboxed.error))"
    Assert-True ($null -ne $sandboxed.sandbox) 'sandbox: descriptor is recorded'
    Assert-True ([bool]$sandboxed.daemonHealth.ok) 'sandbox: daemon health passes'
    $instanceFiles = @(Get-ChildItem -LiteralPath $sandboxRoot -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match 'billion-context.instances' })
    Assert-True ($instanceFiles.Count -ge 1) 'sandbox: the daemon wrote its instance registry under the sandbox'
    Assert-Match ((Get-Content -LiteralPath $instanceFiles[0].FullName -Raw)) '"pid"' 'sandbox: instance file records a pid'

    # ------------------------------------------------------------ refusal without a sandbox
    $refused = With-Env @{ FAKE_DAEMON_BUNDLE = 'billion-context' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 -RequireDaemonIsolation
    }
    Assert-True (-not $refused.ok) 'refusal: daemon bundle without a sandbox is not allowed'
    Assert-Equal 'DAEMON_ISOLATION_UNPROVEN' $refused.reasonCode 'refusal: reason code names the missing isolation'
    Assert-Match $refused.error 'daemon|sandbox|isolation' 'refusal: error explains the cause'

    # ------------------------------------------------------------ daemon must be alive
    $unhealthy = With-Env @{ FAKE_DAEMON_BUNDLE = 'billion-context'; FAKE_DAEMON_NO_INSTANCE = '1' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 `
            -SandboxRoot $sandboxRoot -RequireDaemonIsolation
    }
    Assert-True (-not $unhealthy.ok) 'health: a daemon that writes no instance registry fails the gate'
    Assert-Equal 'DAEMON_NOT_HEALTHY' $unhealthy.reasonCode 'health: reason code names the unhealthy daemon'

    # ------------------------------------------------------------ production state watch
    $productionHome = Join-Path $tmp 'production-home'
    $seed = New-ProductionHome -Root $productionHome
    $rogue = Join-Path $productionHome '.local\state\billion-context\instances\rogue.json'
    $touched = With-Env @{ USERPROFILE = $productionHome; FAKE_DAEMON_BUNDLE = 'billion-context'; FAKE_DAEMON_TOUCH = $rogue } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 `
            -SandboxRoot $sandboxRoot -RequireDaemonIsolation
    }
    Assert-True (-not $touched.ok) 'watch: a write to production daemon state fails the gate'
    Assert-Equal 'EXTERNAL_STATE_TOUCHED' $touched.reasonCode 'watch: reason code names the external write'
    Assert-True ([bool]$touched.externalState.changed) 'watch: comparison reports a change'
    Assert-File (Join-Path $productionHome '.local\state\billion-context\instances\seed.json') '{"pid":1}' 'watch: seeded production state is untouched'
    Assert-Match $touched.externalState.changes[0].path 'billion-context' 'watch: the changed root is named'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL boot-isolation: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS boot-isolation: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
