$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$projectRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $projectRoot 'scripts/lib/AutoUpgrade.WebHostAdapter.psm1') -Force

$script:Passed = 0
$script:Failed = 0
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("n10-web-recovery-" + [guid]::NewGuid().ToString('N'))
$homeDir = Join-Path $tempRoot 'home'
$profile = 'n10-recovery'
$profilePath = Join-Path (Join-Path $homeDir 'profiles') $profile
New-Item -ItemType Directory -Force -Path $profilePath | Out-Null
$startedAt = [DateTime]::Now
$ownedRootIds = [Collections.Generic.List[int]]::new()
$ownedChildIds = [Collections.Generic.List[int]]::new()
$foreign = $null
$webModule = Get-Module AutoUpgrade.WebHostAdapter
$oldEnvironment = @{
    DSH_HOME = $env:DSH_HOME
    DSH_PROFILE = $env:DSH_PROFILE
    FAKE_CORE_VERSION = $env:FAKE_CORE_VERSION
}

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

function Test-N10Alive([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    return $null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Stop-N10OwnedPid([int]$ProcessId) {
    if ($ProcessId -le 0) { return }
    try {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction SilentlyContinue
        if ($null -eq $process) { return }
        $command = [string]$process.CommandLine
        $controlled = $command.Contains($tempRoot) -or
            ($command.Contains('FakeWebHost.ps1') -and $process.CreationDate -ge $startedAt.AddSeconds(-5)) -or
            $command.Contains('n10-web-recovery-foreign')
        if (-not $controlled) { return }
        $null = Start-Process -FilePath 'taskkill.exe' -ArgumentList @('/PID', [string]$ProcessId, '/T', '/F') -NoNewWindow -Wait -PassThru
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        while ((Test-N10Alive $ProcessId) -and [DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 50
        }
    } catch { }
}

function Read-N10Starts {
    $path = Join-Path $homeDir 'fake-host-starts.jsonl'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
    return @([IO.File]::ReadAllLines($path) | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
}

function New-N10Adapter([string]$DshCommand) {
    return New-AutoUpgradeWebHostAdapter -DshCommand $DshCommand -DshHome $homeDir -Profile $profile `
        -ProfilePath $profilePath -ConfigText 'bundles: []' -Bundles @('alpha-plugin') -TimeoutSeconds 10
}

try {
    $fakeHost = Join-Path $projectRoot 'test/ps/FakeWebHost.ps1'
    $control = [ordered]@{
        token = 'n10-controlled-token'
        entries = @(@{ entryId = 'alpha-plugin'; moduleName = 'alpha-plugin'; enabled = $true; fiberPhase = 'Active' })
        failProbe = $false
        stderrOnly = $false
        stopFile = ''
        stopAttemptFile = ''
    } | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText((Join-Path $homeDir 'fake-host-control.json'), $control, [Text.UTF8Encoding]::new($false))
    $fakeDsh = Join-Path $tempRoot 'dsh.cmd'
    $cmd = @"
@echo off
setlocal
if "%~1"=="--dump-config" (
  echo - "n10-recovery"
  exit /b 0
)
pwsh -NoLogo -NoProfile -File "$fakeHost"
exit /b %ERRORLEVEL%
"@
    [IO.File]::WriteAllText($fakeDsh, $cmd, [Text.ASCIIEncoding]::new())

    $registryPath = Join-Path $tempRoot 'owned-hosts.json'
    & $webModule {
        param($Path)
        $script:N10OriginalRegistryFunction = (Get-Item -Path Function:Get-WebHostAdapterRegistryPath).ScriptBlock
        $script:N10RegistryPath = $Path
        Set-Item -Path Function:Get-WebHostAdapterRegistryPath -Value { return $script:N10RegistryPath }
    } $registryPath

    $env:DSH_HOME = $homeDir
    $env:DSH_PROFILE = $profile
    $env:FAKE_CORE_VERSION = 'n10-candidate'

    $foreignCommand = "Start-Sleep -Seconds 120 # n10-web-recovery-foreign dsh\bin.js --profile foreign-profile $tempRoot"
    $foreign = Start-Process -FilePath 'pwsh' -ArgumentList @(
        '-NoLogo', '-NoProfile', '-Command', ('"' + $foreignCommand + '"')
    ) -PassThru -WindowStyle Hidden
    Start-Sleep -Milliseconds 200
    Assert-N10True (Test-N10Alive $foreign.Id) 'controlled foreign process is alive before recovery'
    Assert-N10Equal 0 @(AutoUpgrade.WebHostAdapter\Read-WebHostAdapterOwnedHosts).Count 'isolated owned-host registry starts empty'

    $adapters = @()
    for ($index = 1; $index -le 3; $index++) {
        $adapter = New-N10Adapter $fakeDsh
        $adapters += $adapter
        $start = & $adapter.StartHost @{ phase = "resume-$index"; enabledBundles = @('alpha-plugin') }
        Assert-N10True ($null -ne $start -and [bool]$start.ok) "adapter $index starts its controlled fake host"
        $starts = @(Read-N10Starts)
        Assert-N10Equal $index $starts.Count "adapter $index adds exactly one sequential host start"
        if ($starts.Count -ge $index) {
            $childPid = [int]$starts[$index - 1].pid
            $ownedChildIds.Add($childPid)
        }
        $entries = @(AutoUpgrade.WebHostAdapter\Read-WebHostAdapterOwnedHosts)
        if ($entries.Count -gt 0) {
            $newRoot = $entries | Where-Object { $ownedRootIds -notcontains [int]$_.pid } | Select-Object -Last 1
            if ($null -ne $newRoot) { $ownedRootIds.Add([int]$newRoot.pid) }
        }
        if ($index -gt 1) {
            $oldRoot = $ownedRootIds[$index - 2]
            $oldChild = $ownedChildIds[$index - 2]
            Assert-N10True (-not (Test-N10Alive $oldRoot)) "resume $index stops the previous owned root process"
            Assert-N10True (-not (Test-N10Alive $oldChild)) "resume $index stops the previous owned host process"
        }
        Assert-N10Equal 1 $entries.Count "resume $index retains exactly one owned-host registry entry"
        Assert-N10True (Test-N10Alive $foreign.Id) "resume $index does not kill the foreign process"
    }

    $liveRoots = @($ownedRootIds | Where-Object { Test-N10Alive $_ })
    $liveChildren = @($ownedChildIds | Where-Object { Test-N10Alive $_ })
    Assert-N10Equal 1 $liveRoots.Count 'three resumed adapters leave one live owned root process'
    Assert-N10Equal 1 $liveChildren.Count 'three resumed adapters leave one live owned host process'
    Assert-N10Equal $ownedRootIds[2] $liveRoots[0] 'the surviving root belongs to the latest adapter'
    Assert-N10Equal $ownedChildIds[2] $liveChildren[0] 'the surviving host belongs to the latest adapter'
} catch {
    Write-Host "[FAIL] Web host recovery scenario threw: $($_.Exception.Message)" -ForegroundColor Red
    $script:Failed++
} finally {
    foreach ($processId in $ownedRootIds) { Stop-N10OwnedPid $processId }
    foreach ($processId in $ownedChildIds) { Stop-N10OwnedPid $processId }
    if ($null -ne $foreign) { Stop-N10OwnedPid $foreign.Id }
    & $webModule {
        if ($null -ne $script:N10OriginalRegistryFunction) {
            Set-Item -Path Function:Get-WebHostAdapterRegistryPath -Value $script:N10OriginalRegistryFunction
        }
    }
    $env:DSH_HOME = $oldEnvironment.DSH_HOME
    $env:DSH_PROFILE = $oldEnvironment.DSH_PROFILE
    $env:FAKE_CORE_VERSION = $oldEnvironment.FAKE_CORE_VERSION
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`nN10 Web host recovery: $script:Passed passed, $script:Failed failed"
if ($script:Failed -gt 0) { exit 1 }
