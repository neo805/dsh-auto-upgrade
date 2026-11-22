$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
Import-Module (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'scripts/lib/AutoUpgrade.Supervisor.psm1') -Force

$script:Passed = 0
$script:Failed = 0
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("n10-supervisor-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
$processes = [Collections.Generic.List[System.Diagnostics.Process]]::new()

function Assert-N10True([bool]$Condition, [string]$Name) {
    if ($Condition) {
        Write-Host "[PASS] $Name" -ForegroundColor Green
        $script:Passed++
    } else {
        Write-Host "[FAIL] $Name" -ForegroundColor Red
        $script:Failed++
    }
}

function Assert-N10Equal($Expected, $Actual, [string]$Name) {
    Assert-N10True ($Expected -eq $Actual) "$Name (expected=$Expected actual=$Actual)"
}

function Stop-N10Process([System.Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            $null = Start-Process -FilePath 'taskkill.exe' -ArgumentList @('/PID', [string]$Process.Id, '/T', '/F') -NoNewWindow -Wait -PassThru
            $null = $Process.WaitForExit(10000)
        }
    } catch { }
}

function Read-N10HandlerCount([string]$Path, [string]$Worker) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 0 }
    return @([IO.File]::ReadAllLines($Path) | Where-Object { $_ -like "handler=$Worker;*" }).Count
}

function Start-N10Owner {
    param(
        [string]$QueueRoot,
        [string]$TxnId,
        [string]$Profile,
        [string]$WorkerId,
        [string]$HandlerLog,
        [string]$ReleaseFile,
        [datetime]$Now
    )
    $childPath = Join-Path $tempRoot ("owner-" + $TxnId + '.ps1')
    $childSource = @'
param(
    [string]$QueueRoot,
    [string]$TxnId,
    [string]$Profile,
    [string]$WorkerId,
    [string]$ModulePath,
    [string]$HandlerLog,
    [string]$ReleaseFile,
    [string]$NowText
)
$ErrorActionPreference = 'Stop'
Import-Module $ModulePath -Force
$now = [datetime]$NowText
$null = New-AutoUpgradeSupervisorJob -QueueRoot $QueueRoot -TxnId $TxnId -Profile $Profile -Kind 'core' -Payload @{ marker = 'n10' } -Now $now
$handler = {
    param($Job, $FencingToken)
    [IO.File]::AppendAllText($HandlerLog, "handler=$WorkerId;pid=$PID;token=$FencingToken`n")
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path -LiteralPath $ReleaseFile) -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 50
    }
    if (-not (Test-Path -LiteralPath $ReleaseFile)) { throw 'controlled owner release timed out' }
    [pscustomobject]@{ outcome = 'continue'; nextAction = 'CONTINUE'; checkpoint = @{}; committedEnabledBundles = @(); failedBundles = @() }
}.GetNewClosure()
$null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $QueueRoot -TxnId $TxnId -WorkerId $WorkerId -Handler $handler -Now $now
'@
    [IO.File]::WriteAllText($childPath, $childSource, [Text.UTF8Encoding]::new($false))
    $modulePath = (Get-Module AutoUpgrade.Supervisor).Path
    $stdout = $childPath + '.stdout.log'
    $stderr = $childPath + '.stderr.log'
    $process = Start-Process -FilePath 'pwsh' -ArgumentList @(
        '-NoLogo', '-NoProfile', '-File', $childPath,
        '-QueueRoot', $QueueRoot, '-TxnId', $TxnId, '-Profile', $Profile,
        '-WorkerId', $WorkerId, '-ModulePath', $modulePath,
        '-HandlerLog', $HandlerLog, '-ReleaseFile', $ReleaseFile,
        '-NowText', $Now.ToString('o')
    ) -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $processes.Add($process)
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    while ((Read-N10HandlerCount $HandlerLog $WorkerId) -lt 1 -and [DateTime]::UtcNow -lt $deadline) {
        if ($process.HasExited) { break }
        Start-Sleep -Milliseconds 50
    }
    Assert-N10Equal 1 (Read-N10HandlerCount $HandlerLog $WorkerId) "$TxnId controlled old owner entered its handler"
    Assert-N10True (-not $process.HasExited) "$TxnId controlled old owner remains alive"
    return $process
}

function Release-N10Owner([System.Diagnostics.Process]$Process, [string]$ReleaseFile) {
    Set-Content -LiteralPath $ReleaseFile -Value 'release'
    if ($null -ne $Process) {
        try { $null = $Process.WaitForExit(10000) } catch { }
        Stop-N10Process $Process
    }
}

function Invoke-N10Block([string]$Name, [scriptblock]$Body) {
    Write-Host "`n--- $Name ---"
    try { & $Body } catch {
        Write-Host "[FAIL] $Name threw: $($_.Exception.Message)" -ForegroundColor Red
        $script:Failed++
    }
}

function New-N10RollbackWrapper {
    param(
        [hashtable]$Adapter,
        [object]$Record,
        [string]$JournalPath,
        [scriptblock]$Body
    )
    $adapter = $Adapter
    $record = $Record
    $journalPath = $JournalPath
    return $Body.GetNewClosure()
}

try {
    Invoke-N10Block 'same worker id with a different live pid cannot run twice' {
        $queue = Join-Path $tempRoot 'same-worker'
        New-Item -ItemType Directory -Force -Path $queue | Out-Null
        $log = Join-Path $queue 'handlers.jsonl'
        $release = Join-Path $queue 'release.flag'
        $now = [datetime]::UtcNow
        $owner = Start-N10Owner -QueueRoot $queue -TxnId 'TXN-SAME' -Profile 'web-n10-same' -WorkerId 'shared-worker' -HandlerLog $log -ReleaseFile $release -Now $now
        try {
            $competitor = {
                param($Job, $Token)
                [IO.File]::AppendAllText($log, "handler=competitor;pid=$PID;token=$Token`n")
                [pscustomobject]@{ outcome = 'continue'; nextAction = 'CONTINUE'; checkpoint = @{}; committedEnabledBundles = @(); failedBundles = @() }
            }.GetNewClosure()
            try {
                $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $queue -TxnId 'TXN-SAME' -WorkerId 'shared-worker' -Handler $competitor -Now $now.AddSeconds(1)
            } catch { }
            Assert-N10Equal 0 (Read-N10HandlerCount $log 'competitor') 'same worker id on another pid invokes zero competing handlers'
            Assert-N10Equal 1 (Read-N10HandlerCount $log 'shared-worker') 'old owner remains the only handler invocation'
        } finally {
            Release-N10Owner $owner $release
        }
    }

    Invoke-N10Block 'expired profile lease cannot displace a live owner' {
        $queue = Join-Path $tempRoot 'expired-lease'
        New-Item -ItemType Directory -Force -Path $queue | Out-Null
        $log = Join-Path $queue 'handlers.jsonl'
        $release = Join-Path $queue 'release.flag'
        $now = [datetime]::UtcNow
        $owner = Start-N10Owner -QueueRoot $queue -TxnId 'TXN-LEASE-A' -Profile 'web-n10-lease' -WorkerId 'lease-owner-a' -HandlerLog $log -ReleaseFile $release -Now $now
        try {
            $null = New-AutoUpgradeSupervisorJob -QueueRoot $queue -TxnId 'TXN-LEASE-B' -Profile 'web-n10-lease' -Kind 'core' -Payload @{ marker = 'n10-b' } -Now $now
            $competitor = {
                param($Job, $Token)
                [IO.File]::AppendAllText($log, "handler=lease-owner-b;pid=$PID;token=$Token`n")
                [pscustomobject]@{ outcome = 'continue'; nextAction = 'CONTINUE'; checkpoint = @{}; committedEnabledBundles = @(); failedBundles = @() }
            }.GetNewClosure()
            try {
                $null = Invoke-AutoUpgradeSupervisorStep -QueueRoot $queue -TxnId 'TXN-LEASE-B' -WorkerId 'lease-owner-b' -Handler $competitor -Now $now.AddSeconds(301)
            } catch { }
            Assert-N10Equal 0 (Read-N10HandlerCount $log 'lease-owner-b') 'expired lease with a live old pid invokes zero new txn handlers'
            Assert-N10True (-not $owner.HasExited) 'old profile owner was not killed by lease expiry'
        } finally {
            Release-N10Owner $owner $release
        }
    }

    Invoke-N10Block 'production rollback wrapper preserves adapter and transaction outcomes' {
        $entryPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'scripts/Invoke-AutoUpgradeSupervisor.ps1'
        $tokens = $null
        $parseErrors = $null
        $entryAst = [Management.Automation.Language.Parser]::ParseFile($entryPath, [ref]$tokens, [ref]$parseErrors)
        Assert-N10Equal 0 @($parseErrors).Count 'production Supervisor parses without errors'
        $rollbackAsts = @($entryAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.ScriptBlockAst] -and
            $node.Extent.Text.Contains('& $adapter.RollbackCore') -and
            $node.Extent.Text.Contains('Invoke-RollbackTransaction')
        }, $true))
        Assert-N10True ($rollbackAsts.Count -ge 1) 'production RollbackCore wrapper is found by AST'
        $rollbackAst = $rollbackAsts | Sort-Object { $_.Extent.Text.Length } | Select-Object -First 1
        $rollbackText = $rollbackAst.Extent.Text
        $rollbackBody = [scriptblock]::Create($rollbackText.Substring(1, $rollbackText.Length - 2))
        $global:N10AdapterCalls = 0
        $global:N10TransactionCalls = 0
        $global:N10RenameCalls = 0
        $global:N10AdapterMode = 'ok'
        function global:Invoke-RollbackTransaction {
            param($Record, $JournalPath)
            $global:N10TransactionCalls++
            $global:N10RenameCalls++
        }
        try {
            $adapter = @{
                RollbackCore = {
                    param($Context)
                    $global:N10AdapterCalls++
                    if ($global:N10AdapterMode -eq 'throw') { throw 'controlled adapter rollback failure' }
                    if ($global:N10AdapterMode -eq 'false') { return [pscustomobject]@{ ok = $false; error = 'controlled adapter rollback refusal' } }
                    return [pscustomobject]@{ ok = $true }
                }
            }
            foreach ($mode in @('ok', 'false', 'throw')) {
                $global:N10AdapterMode = $mode
                $global:N10AdapterCalls = 0
                $global:N10TransactionCalls = 0
                $global:N10RenameCalls = 0
                $wrapper = New-N10RollbackWrapper -Adapter $adapter -Record @{ txnId = "TXN-$mode" } -JournalPath 'unused-journal' -Body $rollbackBody
                $result = $null
                $caught = $null
                try { $result = & $wrapper } catch { $caught = $_ }
                Assert-N10Equal 1 $global:N10AdapterCalls "$mode adapter rollback executes once"
                if ($mode -eq 'ok') {
                    Assert-N10Equal 1 $global:N10TransactionCalls 'successful adapter rollback reaches the transaction once'
                    Assert-N10Equal 1 $global:N10RenameCalls 'successful adapter rollback performs one controlled transaction mutation'
                    Assert-N10True ($null -eq $caught) 'successful production rollback wrapper does not throw'
                    Assert-N10True ($null -ne $result -and [bool]$result.ok) 'adapter ok plus transaction success returns ok=true'
                } else {
                    Assert-N10Equal 0 $global:N10TransactionCalls "$mode adapter failure skips the transaction"
                    Assert-N10Equal 0 $global:N10RenameCalls "$mode adapter failure performs zero renames"
                    Assert-N10True ($null -eq $caught) "$mode adapter failure returns a structured result instead of throwing"
                    Assert-N10True ($null -ne $result -and -not [bool]$result.ok) "$mode adapter failure returns ok=false"
                }
            }
        } finally {
            Remove-Item -Path Function:global:Invoke-RollbackTransaction -Force -ErrorAction SilentlyContinue
        }
    }
} finally {
    foreach ($process in $processes) { Stop-N10Process $process }
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`nN10 Supervisor safety: $script:Passed passed, $script:Failed failed"
if ($script:Failed -gt 0) { exit 1 }
