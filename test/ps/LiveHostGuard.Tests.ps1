# Live-host guard: a profile rename must not run under a host that still owns it.
# Run: pwsh -File test/ps/LiveHostGuard.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Transaction.psm1'
Import-Module $modulePath -Force

try {
    # ------------------------------------------------------------ command-line parsing
    $shorthand = @(Get-AutoUpgradeProfileNamesFromCommandLine -CommandLine 'node "C:\npm\node_modules\@deepseek-ai\dsh\lib\bin.js" web --no-open')
    Assert-True ($shorthand -contains 'web') 'live-host: `dsh web` shorthand names the web profile'

    $explicit = @(Get-AutoUpgradeProfileNamesFromCommandLine -CommandLine 'node "C:\npm\node_modules\@deepseek-ai\dsh\lib\bin.js" --profile demo --port 0 --no-open')
    Assert-True ($explicit -contains 'demo') 'live-host: explicit --profile is parsed'

    $equals = @(Get-AutoUpgradeProfileNamesFromCommandLine -CommandLine 'node "C:\npm\@deepseek-ai\dsh\lib\bin.js" --profile=tui')
    Assert-True ($equals -contains 'tui') 'live-host: --profile=name is parsed'

    $desktop = @(Get-AutoUpgradeProfileNamesFromCommandLine -CommandLine '"C:\Program Files\DeepSeek Harness\DeepSeek Harness.exe" --profile "C:\Users\me\.dsh\profiles\desktop"')
    Assert-True ($desktop -contains 'desktop') 'live-host: a profiles\desktop path names the desktop profile'

    $pluginCommand = @(Get-AutoUpgradeProfileNamesFromCommandLine -CommandLine 'node "C:\npm\node_modules\@deepseek-ai\dsh\lib\bin.js" plugin --profile web add demo-plugin')
    Assert-Equal 0 $pluginCommand.Count 'live-host: package-manager commands are not hosts'

    $unrelated = @(Get-AutoUpgradeProfileNamesFromCommandLine -CommandLine 'node "C:\tools\unrelated\server.js" --profile web')
    Assert-Equal 0 $unrelated.Count 'live-host: a non-DSH process is ignored'

    # ------------------------------------------------------------ synthetic process inventory
    $record = [pscustomobject]@{ targetKind = 'profile'; profile = 'web'; livePath = 'C:\home\profiles\web' }
    $processes = @(
        [pscustomobject]@{ ProcessId = 111; Name = 'node.exe'; CommandLine = 'node "C:\npm\@deepseek-ai\dsh\lib\bin.js" web --no-open' }
        [pscustomobject]@{ ProcessId = 222; Name = 'node.exe'; CommandLine = 'node "C:\npm\@deepseek-ai\dsh\lib\bin.js" plugin --profile web why x' }
        [pscustomobject]@{ ProcessId = 333; Name = 'node.exe'; CommandLine = 'node "C:\npm\@deepseek-ai\dsh\lib\bin.js" --profile tui' }
        [pscustomobject]@{ ProcessId = 666; Name = 'cmd.exe'; CommandLine = 'cmd.exe /c set DSH_PROFILE=web&& dsh web --no-open' }
        [pscustomobject]@{ ProcessId = 777; Name = 'DeepSeek Harness.exe'; CommandLine = '"C:\Program Files\DeepSeek Harness\DeepSeek Harness.exe" "...\dsh-subprocess-local\lib\runner.js" -- "pwsh.exe" -NoProfile -Command "dsh web --no-open"' }
    )
    $problems = @(Get-AutoUpgradeProfileTargetProcessProblems -Record $record -Processes $processes)
    Assert-Equal 1 $problems.Count 'live-host: exactly the live web host blocks the profile swap'
    Assert-Match ($problems -join ';') '111' 'live-host: the blocking PID is named'

    $idleRecord = [pscustomobject]@{ targetKind = 'profile'; profile = 'desktop'; livePath = 'C:\home\profiles\desktop' }
    $idle = @(Get-AutoUpgradeProfileTargetProcessProblems -Record $idleRecord -Processes $processes)
    Assert-Equal 0 $idle.Count 'live-host: a different profile leaves this swap idle'

    $coreRecord = [pscustomobject]@{ targetKind = 'core'; profile = 'web'; livePath = 'C:\npm\@deepseek-ai\dsh' }
    $core = @(Get-AutoUpgradeProfileTargetProcessProblems -Record $coreRecord -Processes $processes)
    Assert-Equal 0 $core.Count 'live-host: core swaps use the packageRoot guard, not the profile guard'

    $coreProcesses = @(
        [pscustomobject]@{ ProcessId = 444; Name = 'node.exe'; CommandLine = 'node "C:\npm\\node_modules\@deepseek-ai\dsh\lib\bin.js" web --no-open' }
        [pscustomobject]@{ ProcessId = 555; Name = 'node.exe'; CommandLine = 'node "C:\other\node_modules\@deepseek-ai\dsh\lib\bin.js" web' }
        [pscustomobject]@{ ProcessId = 666; Name = 'cmd.exe'; CommandLine = 'cmd.exe /c node "C:\npm\node_modules\@deepseek-ai\dsh\lib\bin.js" web' }
        [pscustomobject]@{ ProcessId = 777; Name = 'DeepSeek Harness.exe'; CommandLine = '"C:\Program Files\DeepSeek Harness\DeepSeek Harness.exe" "...\dsh-subprocess-local\lib\runner.js" -- "pwsh.exe" -Command "node C:\npm\node_modules\@deepseek-ai\dsh\lib\bin.js web"' }
    )
    $coreProblems = @(Get-AutoUpgradeCoreTargetProcessProblems -Record ([pscustomobject]@{ targetKind = 'core'; livePath = 'C:\npm\node_modules\@deepseek-ai\dsh' }) -Processes $coreProcesses)
    Assert-Equal 1 $coreProblems.Count 'live-host: a core host with doubled separators is detected'
    Assert-Match ($coreProblems -join ';') '444' 'live-host: the blocking core PID is named'
} finally {
    Remove-Module AutoUpgrade.Transaction -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "FAIL: $failure" -ForegroundColor Red }
    Write-Host "FAIL live-host guard: $($script:Failures.Count) of $script:Assertions assertions" -ForegroundColor Red
    exit 1
}
Write-Host "PASS live-host guard: $($script:Assertions) assertions" -ForegroundColor Green