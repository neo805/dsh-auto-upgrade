# Real process-kill recovery tests. Fixtures stage real directories; a real child process
# is terminated at each dangerous window and a second process must converge the result.
# Run: pwsh -File test/ps/Kill.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
. (Join-Path $PSScriptRoot 'ToolEvidenceFixture.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$killChild = Join-Path $PSScriptRoot '..\fixtures\transaction-kill-child.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'

Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force

function New-KillScenario {
    param([string]$Name)
    $base = Join-Path $tmp $Name
    $homeDir = Join-Path $base 'home'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $homeDir 'auto-upgrade\shadow\KILL\home\profiles\demo'
    New-Item -ItemType Directory -Force -Path $live, (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8
    return [pscustomobject]@{ base = $base; home = $homeDir; live = $live; candidate = $candidate }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-kill-' + [guid]::NewGuid().ToString('n'))
$savedBootMode = $env:FAKE_BOOT_MODE
try {
    # ------------------------------------------------------------ child process self-kills at promotion/rollback windows
    foreach ($mode in @('after-intent', 'after-first', 'after-second', 'rollback-after-first')) {
        $s = New-KillScenario -Name $mode
        $stdout = Join-Path $s.base 'child.stdout.log'
        $stderr = Join-Path $s.base 'child.stderr.log'
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $killChild, '-DshHome', $s.home, '-Mode', $mode) `
            -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        $exited = $proc.WaitForExit(20000)
        if (-not $exited) {
            & taskkill /PID $proc.Id /T /F 2>$null | Out-Null
            throw "kill child '$mode' did not terminate"
        }
        Assert-True ($proc.ExitCode -ne 0) "kill/${mode}: child was terminated abnormally"
        $record = Read-TransactionRecord -Path (Join-Path $s.home 'auto-upgrade\tx\KILL.json')
        $expectedPhase = if ($mode -eq 'rollback-after-first') { 'rolling-back' } else { 'promoting' }
        Assert-Equal $expectedPhase ([string]$record.phase) "kill/${mode}: durable intent survived the kill"
        $entryPath = Join-Path $s.home 'AUTO-UPGRADE-START-HERE.md'
        Assert-True (Test-Path -LiteralPath $entryPath) "kill/${mode}: recovery entry survives the kill"
        $entryText = Get-Content -LiteralPath $entryPath -Raw
        Assert-Match $entryText 'KILL' "kill/${mode}: entry names the transaction to resume"
        Assert-Match $entryText 'Restore-AutoUpgrade\.ps1' "kill/${mode}: entry supplies a recovery command"
        $recovery = Invoke-Script @($restoreScript, '-DshHome', $s.home, '-TxnId', 'KILL', '-DshCommand', $stub)
        Assert-Equal 0 $recovery.code "kill/${mode}: a second process converges recovery"
        $after = Read-TransactionRecord -Path (Join-Path $s.home 'auto-upgrade\tx\KILL.json')
        Assert-True ([string]$after.phase -in @('rolled-back', 'aborted')) "kill/${mode}: recovery reaches a terminal phase"
        Assert-Match (Get-Content -LiteralPath (Join-Path $s.live 'package.json') -Raw) '1\.0\.0' "kill/${mode}: live is back on the original version"
        Assert-True (Test-Path -LiteralPath (Join-Path $s.home 'AUTO-UPGRADE-START-HERE.md')) "kill/${mode}: recovery entry exists"
    }

    # ------------------------------------------------------------ T2 revert kill windows preserve T1 history
    foreach ($mode in @('revert-promote-after-intent', 'revert-promote-after-first', 'revert-rollback-after-first', 'revert-rollback-after-second')) {
        $s = New-KillScenario -Name $mode
        $stdout = Join-Path $s.base 'child.stdout.log'
        $stderr = Join-Path $s.base 'child.stderr.log'
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $killChild, '-DshHome', $s.home, '-Mode', $mode) `
            -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        $exited = $proc.WaitForExit(30000)
        if (-not $exited) {
            & taskkill /PID $proc.Id /T /F 2>$null | Out-Null
            throw "revert kill child '$mode' did not terminate"
        }
        Assert-True ($proc.ExitCode -ne 0) "revert-kill/${mode}: child was terminated abnormally"
        $t1Path = Join-Path $s.home 'auto-upgrade\tx\KILL.json'
        $t1Bytes = Get-Content -LiteralPath $t1Path -Raw
        $t2File = @(Get-ChildItem -LiteralPath (Join-Path $s.home 'auto-upgrade\tx') -File -Filter '*.json' |
                Where-Object { $_.BaseName -ne 'KILL' }) | Select-Object -First 1
        Assert-True ($null -ne $t2File) "revert-kill/${mode}: T2 record was persisted"
        $t2Id = if ($null -ne $t2File) { $t2File.BaseName } else { '' }
        $t2 = if ($t2Id) { Read-TransactionRecord -Path $t2File.FullName } else { $null }
        $expectedPhase = if ($mode -like '*rollback*') { 'rolling-back' } else { 'promoting' }
        Assert-Equal $expectedPhase ([string]$t2.phase) "revert-kill/${mode}: durable T2 phase survived"
        $recovery = Invoke-Script @($restoreScript, '-DshHome', $s.home, '-TxnId', $t2Id, '-DshCommand', $stub)
        Assert-Equal 0 $recovery.code "revert-kill/${mode}: a second process converges T2"
        $after = Read-TransactionRecord -Path $t2File.FullName
        Assert-True ([string]$after.phase -in @('rolled-back', 'aborted')) "revert-kill/${mode}: T2 reaches a terminal phase"
        Assert-Match (Get-Content -LiteralPath (Join-Path $s.live 'package.json') -Raw) '1\.1\.0' "revert-kill/${mode}: current version is live again"
        Assert-Equal $t1Bytes (Get-Content -LiteralPath $t1Path -Raw) "revert-kill/${mode}: T1 record bytes are unchanged"
    }

    # ------------------------------------------------------------ Postcheck interruption leaves no valid health evidence
    $post = New-KillScenario -Name 'postcheck'
    $postEvidence = New-TestToolAbEvidence -DshHome $post.home -LivePath $post.live -CandidatePath $post.candidate -Name 'kill-postcheck'
    $v = Invoke-ToolEvidenceScript -Arguments @($verifyScript, '-DshHome', $post.home, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $post.candidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000') -ToolEvidence $postEvidence -Name 'kill-postcheck-verify'
    $vj = $v.json | ConvertFrom-Json
    Assert-Equal 0 $v.code 'kill/postcheck: verification succeeds'
    $confirm = Invoke-Script @($switchScript, '-DshHome', $post.home, '-TxnId', $vj.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $confirm.code 'kill/postcheck: promotion succeeds'
    $stdout = Join-Path $post.base 'postcheck.stdout.log'
    $stderr = Join-Path $post.base 'postcheck.stderr.log'
    $env:FAKE_BOOT_MODE = 'hang'
    $postProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $switchScript, '-DshHome', $post.home, '-TxnId', $vj.txnId, '-Postcheck', '-DshCommand', $stub) `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    Remove-Item Env:FAKE_BOOT_MODE -ErrorAction SilentlyContinue
    $lockPath = Join-Path $post.home 'auto-upgrade\locks\upgrade.lock'
    $observedLock = $false
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline) {
        try {
            $probe = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $probe.Dispose()
        } catch [System.IO.IOException] {
            $observedLock = $true
            break
        }
        Start-Sleep -Milliseconds 100
    }
    Assert-True $observedLock 'kill/postcheck: child process entered Postcheck under the lock'
    & taskkill /PID $postProc.Id /T /F 2>$null | Out-Null
    $postExited = $postProc.WaitForExit(10000)
    Assert-True $postExited 'kill/postcheck: interrupted Postcheck process tree is gone'
    $interrupted = Read-TransactionRecord -Path (Join-Path $post.home "auto-upgrade\tx\$($vj.txnId).json")
    Assert-Equal 'promoted' ([string]$interrupted.phase) 'kill/postcheck: transaction remains promoted after the kill'
    Assert-Equal 0 @($interrupted.attestations).Count 'kill/postcheck: interrupted Postcheck writes no passed evidence'
    $blocked = Invoke-Script @($switchScript, '-DshHome', $post.home, '-TxnId', $vj.txnId, '-Commit')
    Assert-Equal 2 $blocked.code 'kill/postcheck: Commit is blocked without evidence'
    Assert-Equal 'promoted' (Read-TransactionRecord -Path (Join-Path $post.home "auto-upgrade\tx\$($vj.txnId).json")).phase 'kill/postcheck: blocked Commit leaves the record promoted'
    $recoverPost = Invoke-Script @($restoreScript, '-DshHome', $post.home, '-TxnId', $vj.txnId, '-DshCommand', $stub)
    Assert-Equal 0 $recoverPost.code 'kill/postcheck: a second process rolls back after Postcheck interruption'
    Assert-Match (Get-Content -LiteralPath (Join-Path $post.live 'package.json') -Raw) '1\.0\.0' 'kill/postcheck: old version is live again'
    Assert-Equal 'rolled-back' (Read-TransactionRecord -Path (Join-Path $post.home "auto-upgrade\tx\$($vj.txnId).json")).phase 'kill/postcheck: recovery reaches rolled-back'
} finally {
    if ($null -eq $savedBootMode) { Remove-Item Env:FAKE_BOOT_MODE -ErrorAction SilentlyContinue } else { $env:FAKE_BOOT_MODE = $savedBootMode }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL kill: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS kill: $($script:Assertions) assertions" -ForegroundColor Green
exit 0