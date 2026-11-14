# T6-R4: opt-in real Web acceptance. This file is intentionally NOT named *.Tests.ps1.
# It must never target the ambient Desktop or Web profile. The caller supplies an isolated fixture.
param(
    [switch]$RealWeb,
    [string]$AllowedRoot,
    [string]$FixtureProfile,
    [string]$CandidatePackageRoot,
    [string]$Profile = 'webaccept',
    [int]$TimeoutSeconds = 1800
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

if (-not $RealWeb) {
    Write-Host 'SKIP web-live acceptance: pass -RealWeb, DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE=1, and an isolated AllowedRoot to enable.'
    exit 0
}
if ($env:DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE -ne '1') {
    Write-Host 'FAIL web-live acceptance: -RealWeb requires DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE=1' -ForegroundColor Red
    exit 2
}
if ([string]::IsNullOrWhiteSpace($AllowedRoot) -or [string]::IsNullOrWhiteSpace($FixtureProfile) -or [string]::IsNullOrWhiteSpace($CandidatePackageRoot)) {
    Write-Host 'FAIL web-live acceptance: isolated AllowedRoot, FixtureProfile, and CandidatePackageRoot are required' -ForegroundColor Red
    exit 2
}

$allowed = (Resolve-Path -LiteralPath $AllowedRoot -ErrorAction Stop).Path.TrimEnd('\')
$fixture = (Resolve-Path -LiteralPath $FixtureProfile -ErrorAction Stop).Path
$candidate = (Resolve-Path -LiteralPath $CandidatePackageRoot -ErrorAction Stop).Path
$tempRoot = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')
if (-not $allowed.StartsWith($tempRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Host "FAIL web-live acceptance: AllowedRoot must be below TEMP, not $allowed" -ForegroundColor Red
    exit 2
}
foreach ($path in @($fixture, $candidate)) {
    if (-not $path.StartsWith($allowed + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "FAIL web-live acceptance: fixture path escapes AllowedRoot: $path" -ForegroundColor Red
        exit 2
    }
}
if ($Profile -in @('desktop', 'web') -or $allowed -match '\\\.dsh(?:\\|$)') {
    Write-Host 'FAIL web-live acceptance: production/Desktop profile names and ambient .dsh roots are forbidden' -ForegroundColor Red
    exit 2
}

$supervisor = Join-Path $PSScriptRoot '..\..\scripts\Invoke-AutoUpgradeSupervisor.ps1'
if (-not (Test-Path $supervisor)) {
    Write-Host 'FAIL web-live acceptance: supervisor CLI is not implemented' -ForegroundColor Red
    exit 1
}
$runRoot = Join-Path $allowed ('run-' + [guid]::NewGuid().ToString('n'))
$dshHome = Join-Path $runRoot 'home'
$profilePath = Join-Path $runRoot 'profile'
$autoRoot = Join-Path $runRoot 'auto-upgrade'
$queue = Join-Path $autoRoot 'queue'
$txn = 'live-' + [guid]::NewGuid().ToString('n')
New-Item -ItemType Directory -Force -Path $dshHome, $profilePath, $autoRoot | Out-Null
Copy-Item -Path (Join-Path $fixture '*') -Destination $profilePath -Recurse -Force

$oldHome = $env:DSH_HOME
$oldProfile = $env:DSH_PROFILE
$started = $false
try {
    $env:DSH_HOME = $dshHome
    $env:DSH_PROFILE = $Profile
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $jobPath = Join-Path $queue "$txn\job.json"
    & pwsh -NoProfile -File $supervisor -Start -Once -Confirm -Kind live -QueueRoot $autoRoot -TxnId $txn -Profile $Profile -DshHome $dshHome -CandidatePackageRoot $candidate -FixtureProfile $profilePath
    if ($LASTEXITCODE -ne 0) { throw "supervisor exited $LASTEXITCODE" }
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $jobPath) {
            $job = Get-Content -Raw $jobPath | ConvertFrom-Json
            if ($job.terminal) { break }
        }
        Start-Sleep -Milliseconds 500
    }
    Assert-True (Test-Path $jobPath) 'T6-R4: real supervisor writes a durable job'
    $job = Get-Content -Raw $jobPath | ConvertFrom-Json
    Assert-True ([bool]$job.terminal) 'T6-R4: real rollout reaches a terminal state before the budget'
    Assert-True ($job.state -in @('committed','committed-degraded','attention','rolled-back')) 'T6-R4: terminal state is explicit'
    Assert-True ($job.lastStep -and $job.nextAction) 'T6-R4: recovery checkpoint is persisted'
    Assert-True ($null -ne $job.committedEnabledBundles) 'T6-R4: enabled set is persisted'
    Assert-True ($null -ne $job.failedBundles) 'T6-R4: failed set is persisted'
    if ($job.state -eq 'committed-degraded') {
        Assert-True (@($job.failedBundles).Count -gt 0) 'T6-R4: degraded success names isolated plugins'
    }
    if ($script:Failures.Count -gt 0) {
        Write-Host "FAIL web-live acceptance: $($script:Failures.Count) assertion(s) failed" -ForegroundColor Red
        $script:Failures | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        exit 1
    }
    Write-Host "PASS web-live acceptance: $($job.state), txn=$txn, budget=$TimeoutSeconds seconds"
} finally {
    $env:DSH_HOME = $oldHome
    $env:DSH_PROFILE = $oldProfile
    # The supervisor fixture owns its host PIDs. Never kill by port or profile name here.
    Remove-Item -LiteralPath $runRoot -Recurse -Force -ErrorAction SilentlyContinue
}
