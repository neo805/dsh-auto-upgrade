# N9 gate closure: complete configuration capture and assign-before-resume process ownership.
# These tests are intentionally red until the corresponding production behavior exists.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Gates.psm1'
Import-Module $modulePath -Force
$gatesModule = Get-Module AutoUpgrade.Gates
$stub = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\fake-dsh.ps1')).Path
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-gates-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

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

if (-not ('AutoUpgradeNext.JobProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace AutoUpgradeNext {
    public static class JobProbe {
        [DllImport("kernel32.dll", SetLastError=true)]
        public static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool inJob);
    }
}
'@
}

try {
    # The old 256 KiB tail silently loses entry-1 while leaving a valid YAML suffix.
    $configText = With-Env @{ FAKE_CONFIG_ENTRY_COUNT = '12000' } {
        Get-AutoUpgradeConfigText -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 30000
    }
    Assert-True ($configText -match '(?m)^- id: entry-1\r?$') 'config-full-stream: the exact first entry survives beyond the old 256 KiB tail'
    Assert-True ($configText -match '(?m)^- id: entry-12000\r?$') 'config-full-stream: the final entry is present'
    Assert-True ($configText.Length -ge 262144) "config-full-stream: fixture reaches the historical tail limit (actual=$($configText.Length))"

    # An explicit internal ceiling is allowed, but overflow must be a structured refusal,
    # never a valid-looking tail. The parameter also keeps this test hermetic and small.
    $overflowError = $null
    try {
        $null = With-Env @{ FAKE_CONFIG_ENTRY_COUNT = '400' } {
            Get-AutoUpgradeConfigText -DshCommand $stub -Profile demo -DshHome $tmp -TimeoutMs 30000 -CaptureLimitChars 8192
        }
    } catch { $overflowError = $_.Exception.Message }
    Assert-Match ([string]$overflowError) 'CONFIG_CAPTURE_TRUNCATED|capture.*truncat|truncat.*capture' 'config-overflow: exceeding the complete-stream budget fails closed with a stable reason'

    # Start-ManagedProcess must create the parent suspended, assign its JobObject, then
    # resume it. We inspect the child against this specific job, not "any job", so a
    # host-level CI/sandbox job cannot create a false pass.
    $parent = Join-Path $PSScriptRoot '..\fixtures\fake-early-job-parent.ps1'
    $child = Join-Path $PSScriptRoot '..\fixtures\fake-early-job-child.ps1'
    $pidFile = Join-Path $tmp 'early-child.pid'
    $managed = & $gatesModule {
        param($ParentScript, $ChildScript, $ChildPidFile)
        Start-ManagedProcess -FilePath ([Environment]::ProcessPath) `
            -Arguments @('-NoProfile', '-File', $ParentScript, '-ChildScript', $ChildScript, '-PidFile', $ChildPidFile) `
            -CaptureMode 'dump'
    } $parent $child $pidFile
    $childPid = 0
    $assignmentProperty = $managed.PSObject.Properties['AssignedBeforeResume']
    Assert-True ($null -ne $assignmentProperty) 'job-assign-before-resume: managed process records the native start ordering'
    Assert-True ($null -ne $assignmentProperty -and [bool]$assignmentProperty.Value) 'job-assign-before-resume: parent was assigned while still suspended'
    try {
        $deadline = [Environment]::TickCount64 + 10000
        while (-not (Test-Path -LiteralPath $pidFile) -and [Environment]::TickCount64 -lt $deadline) {
            Start-Sleep -Milliseconds 25
        }
        Assert-True (Test-Path -LiteralPath $pidFile) "job-assign-before-resume: immediate child was created (parentExited=$($managed.Process.HasExited); stderr=$($managed.State.StderrTail))"
        if (Test-Path -LiteralPath $pidFile) {
            $childPid = [int](Get-Content -LiteralPath $pidFile -Raw)
            $childProcess = Get-Process -Id $childPid -ErrorAction Stop
            $jobField = $managed.Job.GetType().GetField('handle', [System.Reflection.BindingFlags]'NonPublic,Instance')
            Assert-True ($null -ne $jobField) 'job-assign-before-resume: managed job handle remains inspectable'
            $jobHandle = $jobField.GetValue($managed.Job)
            $inJob = $false
            $queried = [AutoUpgradeNext.JobProbe]::IsProcessInJob($childProcess.Handle, $jobHandle, [ref]$inJob)
            Assert-True $queried "job-assign-before-resume: child job query succeeds (win32=$([Runtime.InteropServices.Marshal]::GetLastWin32Error()))"
            Assert-True $inJob 'job-assign-before-resume: a child spawned at parent entry belongs to the managed job from birth'
        }
    } finally {
        if (-not [bool]$managed.Closed) {
            $null = & $gatesModule { param($Managed) Close-ManagedProcess -Managed $Managed -CleanupBudgetMs 2000 } $managed
        }
        if ($childPid -gt 0) { Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue }
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL gates-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS gates-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
