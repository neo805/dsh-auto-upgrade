#requires -Version 7.0
<#
.SYNOPSIS
    The agent-facing self-promotion path must be silent, inspectable and refuse foreign hosts.
.DESCRIPTION
    Operators already had a human-facing restart script (`RestartDSH.bat` + a VBS launcher) that
    works reliably: it pins an absolute dsh shim, redirects stdout/stderr to logs, waits for the
    announced URL, and - crucially - decides whether the process on the port is really a DSH Web
    host before touching it. An agent cannot use a menu, so the same decisions must live in a
    script with exit codes and a result file.

    A real 0.17.0 upgrade worked, but only because the model hand-wrote a `promote.ps1` that
    killed whatever owned the port. That is the gap this suite pins down.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $root 'scripts\lib\AutoUpgrade.SelfPromote.psm1'
$scriptPath = Join-Path $root 'scripts\Start-AutoUpgradeSelfPromote.ps1'
$launcherPath = Join-Path $root 'scripts\Start-AutoUpgradeWebHost.ps1'

$tmp = Join-Path $PSScriptRoot ('.tmp-selfpromote-' + [guid]::NewGuid().ToString('n').Substring(0, 6))

function New-FakeProcess {
    param([int]$ProcessId, [string]$CommandLine)
    return [pscustomobject]@{ ProcessId = $ProcessId; CommandLine = $CommandLine }
}

function New-FakeConnection {
    param([int]$OwningProcess)
    return [pscustomobject]@{ LocalPort = 3080; State = 'Listen'; OwningProcess = $OwningProcess }
}

try {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    if (-not (Test-Path -LiteralPath $modulePath)) { throw "SelfPromote module is missing: $modulePath" }
    Import-Module $modulePath -Force

    # ---- 1. port ownership classification ---------------------------------
    $none = Get-AutoUpgradePortOwner -Port 3080 -Profile 'web' -Connections @() -Processes @()
    Assert-Equal 'none' $none.state 'owner: no listener means none'
    Assert-Equal 0 ([int]$none.pid) 'owner: none carries no pid'

    $webHost = @(New-FakeProcess -ProcessId 501 -CommandLine 'node.exe C:\dsh\lib\bin.js web --no-open')
    $running = Get-AutoUpgradePortOwner -Port 3080 -Profile 'web' -Connections @((New-FakeConnection 501)) -Processes $webHost
    Assert-Equal 'running' $running.state "owner: a dsh web host is ours ($($running.state))"
    Assert-Equal 501 ([int]$running.pid) 'owner: reports the host pid'
    Assert-Match ([string]$running.commandLine) 'bin\.js' 'owner: keeps the command line for evidence'

    $otherApp = @(New-FakeProcess -ProcessId 502 -CommandLine 'C:\Program Files\Other\server.exe --port 3080')
    $foreign = Get-AutoUpgradePortOwner -Port 3080 -Profile 'web' -Connections @((New-FakeConnection 502)) -Processes $otherApp
    Assert-Equal 'foreign' $foreign.state 'owner: a non-dsh listener is foreign'
    Assert-Equal 502 ([int]$foreign.pid) 'owner: foreign still names the pid'

    $desktop = @(New-FakeProcess -ProcessId 503 -CommandLine 'node.exe C:\dsh\lib\bin.js --profile web dsh-desktop-host')
    $desktopOwner = Get-AutoUpgradePortOwner -Port 3080 -Profile 'web' -Connections @((New-FakeConnection 503)) -Processes $desktop
    Assert-Equal 'foreign' $desktopOwner.state 'owner: the desktop host is not a web host'

    $otherProfile = @(New-FakeProcess -ProcessId 504 -CommandLine 'node.exe C:\dsh\lib\bin.js --profile desktop --port 3080 --no-open')
    $otherProfileOwner = Get-AutoUpgradePortOwner -Port 3080 -Profile 'web' -Connections @((New-FakeConnection 504)) -Processes $otherProfile
    Assert-Equal 'foreign' $otherProfileOwner.state 'owner: another profile''s host is foreign to us'

    # ---- 2. promotion preflight ------------------------------------------
    $fixtureHome = Join-Path $tmp 'home'
    $txDir = Join-Path $fixtureHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null
    $txnId = 'web-20261129212518-810697'
    Set-Content -LiteralPath (Join-Path $txDir "$txnId.json") -Encoding utf8 -Value (@{
            txnId   = $txnId
            phase   = 'verified'
            profile = 'web'
            target  = @{ plugin = 'dsh-genui'; requestedSpec = '0.17.0' }
        } | ConvertTo-Json -Depth 5)

    $verified = Get-AutoUpgradeSelfPromoteRecord -DshHome $fixtureHome -TxnId $txnId
    Assert-True ($null -ne $verified) 'preflight: a verified record loads'
    Assert-Equal 'verified' ([string]$verified.phase) 'preflight: the record keeps its phase'

    $missing = Get-AutoUpgradeSelfPromoteRecord -DshHome $fixtureHome -TxnId 'web-does-not-exist'
    Assert-True ($null -eq $missing) 'preflight: a missing record returns null'

    $okProblems = @(Test-AutoUpgradeSelfPromotion -Record $verified -PortOwner $running -Profile 'web' -RestartScript $launcherPath)
    Assert-Equal 0 $okProblems.Count "preflight: verified + own host passes ($($okProblems -join '; '))"

    $rehearsed = Get-AutoUpgradeSelfPromoteRecord -DshHome $fixtureHome -TxnId $txnId
    $rehearsed.phase = 'rehearsed'
    $phaseProblems = @(Test-AutoUpgradeSelfPromotion -Record $rehearsed -PortOwner $running -Profile 'web' -RestartScript $launcherPath)
    Assert-True (($phaseProblems -join ';') -match 'transaction-not-promotable') "preflight: rehearsed is refused ($($phaseProblems -join '; '))"

    $foreignProblems = @(Test-AutoUpgradeSelfPromotion -Record $verified -PortOwner $foreign -Profile 'web' -RestartScript $launcherPath)
    Assert-True (($foreignProblems -join ';') -match 'foreign-port-owner') "preflight: a foreign listener is refused ($($foreignProblems -join '; '))"

    $missingProblems = @(Test-AutoUpgradeSelfPromotion -Record $null -PortOwner $running -Profile 'web' -RestartScript $launcherPath)
    Assert-True (($missingProblems -join ';') -match 'transaction-missing') 'preflight: no record is refused'

    $profileProblems = @(Test-AutoUpgradeSelfPromotion -Record $verified -PortOwner $running -Profile 'desktop' -RestartScript $launcherPath)
    Assert-True (($profileProblems -join ';') -match 'profile-mismatch') "preflight: another profile is refused ($($profileProblems -join '; '))"

    # ---- 3. one hidden-console starter, no duplication --------------------
    $moduleText = Get-Content -LiteralPath $modulePath -Raw
    Assert-Match $moduleText 'CREATE_NO_WINDOW' 'module: the detached starter asks for no console window'
    Assert-True (-not ($moduleText -match 'DETACHED_PROCESS\s*\|')) 'module: never detaches without a console'

    $launcherText = Get-Content -LiteralPath $launcherPath -Raw
    Assert-Match $launcherText 'Start-AutoUpgradeDetachedProcess' 'launcher: reuses the shared detached starter'
    Assert-True (-not ($launcherText -match 'Add-Type')) 'launcher: no private copy of the CreateProcess wrapper'
    Assert-True (-not ($launcherText -match 'public static extern bool CreateProcessW')) 'launcher: the P/Invoke lives in one place'

    # ---- 4. the promote script an agent is told to call ------------------
    Assert-True (Test-Path -LiteralPath $scriptPath -PathType Leaf) 'promote: the script exists'
    $promoteText = Get-Content -LiteralPath $scriptPath -Raw
    Assert-Match $promoteText '-Wait' 'promote: can block until the result is known'
    Assert-Match $promoteText 'promote-result\.json' 'promote: writes a machine-readable result'
    Assert-Match $promoteText "'-Confirm',\s*'-Postcheck'|""-Confirm"",\s*""-Postcheck""|\-Confirm.*\-Postcheck" 'promote: runs the postcheck switch step'
    Assert-Match $promoteText "'-Commit'|""-Commit""|\-Commit" 'promote: runs the commit step'
    Assert-Match $promoteText 'Start-AutoUpgradeWebHost\.ps1' 'promote: restarts through the silent launcher'
    # AST, not text: the help block legitimately explains why `cmd /c start` is avoided.
    $promoteAstEarly = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
    $cmdStarts = @($promoteAstEarly.FindAll({
                param($node)
                if ($node -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
                $name = $node.GetCommandName()
                if ($name -notin @('cmd', 'cmd.exe')) { return $false }
                $args = @($node.CommandElements | Select-Object -Skip 1 | ForEach-Object { [string]$_.Extent.Text })
                return ($args -contains '/c') -and ($args -contains 'start')
            }, $true))
    Assert-Equal 0 $cmdStarts.Count 'promote: never opens a console with cmd start'
    Assert-True (-not ($promoteText -match '\bpause\b')) 'promote: never blocks on pause'
    Assert-True (-not ($promoteText -match 'Read-Host')) 'promote: never prompts for input'

    $promoteAst = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
    $startProcess = @($promoteAst.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process'
            }, $true))
    Assert-Equal 0 $startProcess.Count 'promote: no Start-Process (it can surface a window)'

    # ---- 5. the report names the promote command -------------------------
    $isolationPath = Join-Path $root 'scripts\lib\AutoUpgrade.Isolation.psm1'
    Import-Module $isolationPath -Force
    $actions = @(Get-AutoUpgradePromoteNextActions -TxnId $txnId -Profile 'web' -Port 3080 -ScriptRoot (Join-Path $root 'scripts\lib') -DshHome 'C:\au-home')
    Assert-Equal 1 $actions.Count 'next: one promote action for a verified transaction'
    Assert-Equal 'promote-verified-transaction' ([string]$actions[0].id) 'next: the action has a stable id'
    Assert-Match ([string]$actions[0].command) 'Start-AutoUpgradeSelfPromote\.ps1' 'next: the command points at the supported script'
    Assert-Match ([string]$actions[0].command) ('-TxnId ' + [regex]::Escape($txnId)) 'next: the command carries the transaction'
    Assert-Match ([string]$actions[0].command) '-Wait' 'next: the command waits for the result'
    Assert-Match ([string]$actions[0].consequence) 'restart' 'next: the consequence names the restart'

    $verifyPath = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
    $verifyText = Get-Content -LiteralPath $verifyPath -Raw
    Assert-Match $verifyText 'Get-AutoUpgradePromoteNextActions' 'next: Verify appends the promote action'
} catch {
    $script:Failures.Add("unexpected: $($_.Exception.Message)") | Out-Null
} finally {
    if (Test-Path -LiteralPath $tmp) { try { [System.IO.Directory]::Delete($tmp, $true) } catch { } }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "  x $failure" }
    Write-Host "FAIL self-promote: $($script:Failures.Count) failure(s)"
    exit 1
}
Write-Host "PASS self-promote: $($script:Assertions) assertions"
exit 0