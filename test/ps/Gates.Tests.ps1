# Gate tests (dump-default + boot) against a deterministic stub dsh.
# Run: pwsh -File test/ps/Gates.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Gates.psm1'
if (-not (Test-Path $modulePath)) { Write-Host "FAIL: gates module not found" -ForegroundColor Red; exit 1 }
Import-Module $modulePath -Force
$gatesModule = Get-Module AutoUpgrade.Gates

$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-gate-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

function New-CaptureState {
    $yamlState = & $gatesModule { New-YamlSequenceState }
    return [ordered]@{
        Mode = 'dump'; YamlState = $yamlState; StdoutTail = ''; StderrTail = ''
        StdoutLineCarry = ''; StderrLineCarry = ''
        StdoutWarningCarry = ''; StderrWarningCarry = ''
        Warnings = 0; CaptureError = $null
    }
}

function Add-CaptureText {
    param($State, [string]$Text)
    return (& $gatesModule {
            param($CaptureState, $Chunk)
            Add-ManagedText -Managed ([pscustomobject]@{ State = $CaptureState }) -Name 'Stdout' -Text $Chunk
            return $CaptureState
        } $State $Text)
}

function With-Env {
    param([hashtable]$Set, [scriptblock]$Body)
    $saved = @{}
    foreach ($k in $Set.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, [string]$Set[$k]) }
    try { & $Body } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    }
}

try {
    # ------------------------------------------------------------ dump gate
    $ok = Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp
    Assert-True $ok.ok 'dump: ok on exit 0'
    Assert-Equal 0 $ok.exitCode 'dump: exit recorded'
    Assert-Equal 0 $ok.warnings 'dump: no warnings'

    $warn = With-Env @{ FAKE_DUMP_WARN = '1' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-Equal 1 $warn.warnings 'dump: warning counted'
    Assert-True $warn.ok 'dump: warnings do not fail the gate'

    $bad = With-Env @{ FAKE_DUMP_EXIT = '3' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-True (-not $bad.ok) 'dump: exit 3 fails'
    Assert-Match $bad.error 'exited with 3' 'dump: error names the code'

    $slow = With-Env @{ FAKE_DUMP_MODE = 'hang' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 1500 }
    Assert-True (-not $slow.ok) 'dump: hang fails'
    Assert-True $slow.timedOut 'dump: timeout flag recorded'
    Assert-Match $slow.error 'timed out' 'dump: timeout reported'

    $missing = Invoke-DumpGate -DshCommand (Join-Path $tmp 'missing-dsh.cmd') -Profile demo -DshHome $tmp
    Assert-True (-not $missing.ok) 'dump: missing executable is a structured gate failure'
    Assert-Match $missing.error 'not found' 'dump: missing executable explained'

    # ------------------------------------------------------------ ordered patch overlays
    $patchOne = Join-Path $tmp 'patch-one.yml'
    $patchTwo = Join-Path $tmp 'patch-two.yml'
    Set-Content -LiteralPath $patchOne -Value "- id: one`n  disabled: true" -Encoding utf8
    Set-Content -LiteralPath $patchTwo -Value "- id: two`n  disabled: true" -Encoding utf8
    $bootPatchRecord = Join-Path $tmp 'boot-patches.txt'
    $bootPatched = With-Env @{ FAKE_BOOT_RECORD_PATCHES = $bootPatchRecord } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 -PatchPaths @($patchOne, $patchTwo)
    }
    Assert-True $bootPatched.ok "boot-patch: overlay-bearing boot passes ($($bootPatched.error))"
    Assert-Equal (@($patchOne, $patchTwo) -join "`n") ((Get-Content -LiteralPath $bootPatchRecord -Raw).Trim()) 'boot-patch: overlays are passed in order, one argument each'

    # ------------------------------------------------------------ authenticated host probe
    $bootRpc = Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 -HostProbe
    Assert-True $bootRpc.ok "boot-rpc: inventory-bearing boot passes ($($bootRpc.error))"
    Assert-Equal 'host-rpc' ([string]$bootRpc.hostProbe.kind) 'boot-rpc: probe kind is recorded'
    Assert-Equal 'passed' ([string]$bootRpc.hostProbe.status) 'boot-rpc: probe status is passed'
    Assert-Equal 2 ([int]$bootRpc.hostProbe.entryCount) 'boot-rpc: both inventory entries are captured'
    Assert-Equal 1 ([int]$bootRpc.hostProbe.activeCount) 'boot-rpc: active entries are counted'
    Assert-Equal 'fake-idle' ([string]$bootRpc.hostProbe.entries[0].entryId) 'boot-rpc: entries are sorted by entry id'
    $rpcSerialized = $bootRpc.hostProbe | ConvertTo-Json -Depth 10 -Compress
    Assert-True ($rpcSerialized -notmatch 'token|fake-rpc') 'boot-rpc: probe evidence carries no token or rpc id'

    $bootRpcRejected = With-Env @{ FAKE_BOOT_RPC_FAIL = '1' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 -HostProbe
    }
    Assert-True (-not $bootRpcRejected.ok) 'boot-rpc: a rejected inventory fails the gate'
    Assert-Match $bootRpcRejected.error 'host RPC probe|inventory' 'boot-rpc: inventory failure is named'

    $empty = With-Env @{ FAKE_DUMP_OUTPUT = 'empty' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-True (-not $empty.ok) 'dump: empty yaml is refused'
    Assert-Match $empty.error 'no YAML' 'dump: empty output is named'
    $garbage = With-Env @{ FAKE_DUMP_OUTPUT = 'garbage' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-True (-not $garbage.ok) 'dump: garbage is refused'
    Assert-Match $garbage.error 'not a top-level YAML sequence' 'dump: garbage is named'
    $mapping = With-Env @{ FAKE_DUMP_OUTPUT = 'mapping' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-True (-not $mapping.ok) 'dump: a mapping is not a sequence'
    Assert-Match $mapping.error 'not a top-level YAML sequence' 'dump: mapping is named'
    $twoDocuments = With-Env @{ FAKE_DUMP_OUTPUT = 'two-documents' } { Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp }
    Assert-True (-not $twoDocuments.ok) 'dump: a second YAML document marker is refused'
    Assert-Match $twoDocuments.error 'second document' 'dump: multi-document output is named'

    $largeWarning = With-Env @{ FAKE_DUMP_LARGE_WARNING = '1' } {
        Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 60000
    }
    Assert-True $largeWarning.ok 'dump-large: a complete sequence beyond the old tail window passes'
    Assert-Equal 1 $largeWarning.warnings 'dump-large: warnings before the tail are counted'

    $largeInvalid = With-Env @{ FAKE_DUMP_LARGE_INVALID_PREFIX = '1' } {
        Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 60000
    }
    Assert-True (-not $largeInvalid.ok) 'dump-large: invalid prefix cannot hide behind a valid tail'
    Assert-Match $largeInvalid.error 'top-level YAML sequence' 'dump-large: invalid prefix is named'

    # ------------------------------------------------------------ bounded line capture
    $limit = 1048576
    $exactState = Add-CaptureText -State (New-CaptureState) -Text (('- ' + ('x' * ($limit - 2))) + "`n")
    Assert-Equal $null $exactState.CaptureError 'capture-limit: exactly 1,048,576 characters is accepted'
    Assert-Equal 1 $exactState.YamlState.itemCount 'capture-limit: exact line still reaches the YAML state'

    $overState = Add-CaptureText -State (New-CaptureState) -Text (('- ' + ('x' * ($limit - 1))) + "`n")
    Assert-True ($null -ne $overState.CaptureError) 'capture-limit: one character over the limit fails'

    $crossState = New-CaptureState
    $crossState = Add-CaptureText -State $crossState -Text ('- ' + ('x' * ($limit - 7)))
    Assert-Equal $null $crossState.CaptureError 'capture-limit: a partial line under the limit is buffered'
    $crossState = Add-CaptureText -State $crossState -Text (('x' * 6) + "`n")
    Assert-True ($null -ne $crossState.CaptureError) 'capture-limit: a newline in the next chunk cannot hide an overlong logical line'

    $finalCarryState = Add-CaptureText -State (New-CaptureState) -Text ('- ' + ('x' * $limit))
    Assert-True ($null -ne $finalCarryState.CaptureError) 'capture-limit: an overlong final carry fails without a newline'

    $validMultiState = Add-CaptureText -State (New-CaptureState) -Text (('- ' + ('a' * 599998)) + "`n" + ('- ' + ('b' * 599998)) + "`n")
    Assert-Equal $null $validMultiState.CaptureError 'capture-limit: multiple legal large lines remain accepted'
    Assert-Equal 2 $validMultiState.YamlState.itemCount 'capture-limit: every legal large line is processed'

    # ------------------------------------------------------------ process ownership
    $managed = & $gatesModule {
        Start-ManagedProcess -FilePath ([Environment]::ProcessPath) `
            -Arguments @('-NoProfile', '-Command', 'exit 0') -CaptureMode 'dump'
    }
    $closed = $false
    try {
        $null = $managed.Process.WaitForExit(5000)
        $closed = & $gatesModule { param($Managed) Close-ManagedProcess -Managed $Managed -CleanupBudgetMs 1000 } $managed
        Assert-True $closed 'process-close: capture completes'
        $closedAgain = & $gatesModule { param($Managed) Close-ManagedProcess -Managed $Managed -CleanupBudgetMs 0 } $managed
        Assert-True $closedAgain 'process-close: repeated Close is idempotent'
        $disposedError = $null
        try { $managed.Process.WaitForExit() } catch { $disposedError = $_.Exception.Message }
        Assert-True ($null -ne $disposedError) 'process-close: the Process object is disposed, not left to the finalizer'
    } finally {
        if (-not [bool]$managed.Closed) {
            $null = & $gatesModule { param($Managed) Close-ManagedProcess -Managed $Managed -CleanupBudgetMs 500 } $managed
        }
    }

    # ------------------------------------------------------------ boot gate
    $boot = Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0
    Assert-True $boot.ok "boot: ok ($($boot.error))"
    Assert-Equal 200 $boot.status 'boot: probe status'
    Assert-True $boot.marker 'boot: marker found'
    Assert-Match $boot.url '^http://127\.0\.0\.1:\d+$' 'boot: url parsed'

    $noMarker = With-Env @{ FAKE_BOOT_NO_MARKER = '1' } { Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 }
    Assert-True (-not $noMarker.ok) 'boot: 200 without boot marker fails'
    Assert-Match $noMarker.error 'marker' 'boot: marker failure explained'

    $fatal = With-Env @{ FAKE_BOOT_FATAL = '1' } { Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 }
    Assert-True (-not $fatal.ok) 'boot: fatal activation log fails'
    Assert-Match $fatal.error 'fatal' 'boot: fatal log explained'

    $token401 = With-Env @{ FAKE_BOOT_401 = '1' } { Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 }
    Assert-True (-not $token401.ok) 'boot: a token-bearing startup URL cannot pass on 401'
    Assert-Equal 401 $token401.status 'boot-token-401: status is still recorded'
    Assert-Match $token401.error 'token' 'boot-token-401: the authentication failure is explicit'

    $tokenless401 = With-Env @{ FAKE_BOOT_401 = '1'; FAKE_BOOT_NO_TOKEN = '1' } { Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 }
    Assert-True $tokenless401.ok 'boot-tokenless: 401 remains the documented alive fallback'
    Assert-Equal 401 $tokenless401.status 'boot-tokenless: 401 status recorded'

    $tokenBoot = With-Env @{ FAKE_BOOT_REQUIRE_TOKEN = '1' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0
    }
    Assert-True $tokenBoot.ok 'boot-token: printed token is used for the probe'
    Assert-Equal 200 $tokenBoot.status 'boot-token: token probe reaches the authenticated page'
    Assert-True $tokenBoot.marker 'boot-token: authenticated page carries the boot marker'
    Assert-True ($tokenBoot.url -notmatch '\?|token=') 'boot-token: evidence URL omits the token'

    $stormWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $storm = With-Env @{ FAKE_BOOT_LOG_STORM_MS = '8000' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 1500 -SettleSeconds 0
    }
    $stormWatch.Stop()
    Assert-True $storm.ok 'boot-storm: continuously logging host still yields a result'
    Assert-True ($stormWatch.ElapsedMilliseconds -lt 6000) "boot-storm: final drain respects its budget ($($stormWatch.ElapsedMilliseconds) ms)"

    $exitAfter = With-Env @{ FAKE_BOOT_EXIT_AFTER_PROBE = '1' } { Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 20000 -SettleSeconds 0 }
    Assert-True (-not $exitAfter.ok) 'boot: exit after probe cannot pass with zero settle'
    Assert-Match $exitAfter.error 'exited before' 'boot: post-probe exit is named'

    $hung = With-Env @{ FAKE_BOOT_MODE = 'hang' } { Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 1500 -SettleSeconds 0 }
    Assert-True (-not $hung.ok) 'boot: hang fails'
    Assert-True $hung.timedOut 'boot: timeout flag recorded'
    Assert-Match $hung.error 'did not print' 'boot: timeout reported'
    Assert-True ($hung.durationMs -lt 20000) "boot: timeout respected ($($hung.durationMs) ms)"

    $probeHang = With-Env @{ FAKE_BOOT_PROBE_HANG = '1' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 1500 -ProbeTimeoutSeconds 10 -SettleSeconds 0
    }
    Assert-True (-not $probeHang.ok) 'boot-budget: hanging probe fails the whole gate'
    Assert-True $probeHang.timedOut 'boot-budget: probe overrun is a timeout'
    Assert-True ($probeHang.durationMs -lt 5000) "boot-budget: whole gate respects the budget ($($probeHang.durationMs) ms)"

    $probeLate = With-Env @{ FAKE_BOOT_RESPONSE_DELAY_MS = '1800' } {
        Invoke-BootGate -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 1500 -ProbeTimeoutSeconds 10 -SettleSeconds 0
    }
    Assert-True (-not $probeLate.ok) 'boot-budget: successful response after the deadline cannot pass'
    Assert-True $probeLate.timedOut 'boot-budget: late successful response is recorded as timeout'

    # ------------------------------------------------------------ process-tree cleanup and environment isolation
    $parent = Join-Path $PSScriptRoot '..\fixtures\fake-orphan-parent.ps1'
    $child = Join-Path $PSScriptRoot '..\fixtures\fake-stubborn-child.ps1'
    $pidFile = Join-Path $tmp 'orphan-child.pid'
    $parentEnv = $env:DSH_HOME
    $env:DSH_HOME = 'parent-home'
    try {
        $run = Invoke-ProcessWithTimeout -FilePath ([Environment]::ProcessPath) `
            -Arguments @('-NoProfile', '-File', $parent, '-ChildScript', $child, '-PidFile', $pidFile) `
            -TimeoutMs 10000 -Environment @{ DSH_HOME = 'child-home' }
        Assert-Equal 'parent-home' $env:DSH_HOME 'process-env: parent environment is never mutated'
        Assert-Equal 0 $run.exitCode 'process-env: parent exits cleanly'
    } finally {
        $env:DSH_HOME = $parentEnv
    }
    Assert-True (Test-Path -LiteralPath $pidFile) 'job-object: child pid was published'
    $childPid = [int](Get-Content -LiteralPath $pidFile -Raw)
    try {
        Start-Sleep -Milliseconds 700
        $alive = Get-Process -Id $childPid -ErrorAction SilentlyContinue
        Assert-True ($null -eq $alive) 'job-object: child is killed after the launcher exits'
    } finally {
        if ($null -ne (Get-Process -Id $childPid -ErrorAction SilentlyContinue)) {
            Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue
        }
    }

    # ------------------------------------------------------------ merged config capture
    $longConfig = ((1..400 | ForEach-Object { "- id: entry-$_`n  name: 'bundle-$_'" }) -join "`n")
    $configText = With-Env @{ FAKE_CONFIG_TEXT = $longConfig } {
        Get-AutoUpgradeConfigText -DshCommand $stub -Profile demo -DshHome $tmp
    }
    Assert-True $configText.Contains('id: entry-1') 'config: first entry is not truncated'
    Assert-True $configText.Contains('id: entry-400') 'config: last entry is captured'
    Assert-True ($configText.Length -gt 8192) 'config: capture exceeds the ordinary tail budget'

    # ------------------------------------------------------------ npm shim resolution
    # On this machine `Get-Command dsh` resolves to dsh.ps1. Start-Process cannot launch a
    # .ps1 ("not a valid Win32 application"), so the gate must prefer the sibling dsh.cmd.
    $shimDir = Join-Path $tmp 'shim'
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
    Set-Content -Path (Join-Path $shimDir 'dsh.ps1') -Value 'exit 9' -Encoding utf8
    $stubPs1 = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\fake-dsh.ps1')).Path
    Set-Content -Path (Join-Path $shimDir 'dsh.cmd') -Value "@echo off`r`npwsh -NoProfile -File `"$stubPs1`" %*" -Encoding ascii
    $savedPath = $env:PATH
    $env:PATH = "$shimDir;$savedPath"
    try {
        $viaPath = Invoke-DumpGate -Profile demo -DshHome $tmp
        Assert-True $viaPath.ok 'shim: gate falls back to dsh.cmd beside dsh.ps1'
        Assert-Equal 0 $viaPath.exitCode 'shim: stub exit code'
        $resolvedExplicit = Resolve-DshCommand -DshCommand (Join-Path $shimDir 'dsh.ps1')
        Assert-Match $resolvedExplicit '\.cmd$' 'shim: explicit .ps1 override is normalised to the executable shim'
        $viaExplicit = Invoke-DumpGate -DshCommand (Join-Path $shimDir 'dsh.ps1') -Profile demo -DshHome $tmp
        Assert-True $viaExplicit.ok 'shim: explicit .ps1 override reaches the gate'
    } finally {
        $env:PATH = $savedPath
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL gates: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS gates: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
