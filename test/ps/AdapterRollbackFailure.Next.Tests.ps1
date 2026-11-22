#requires -Version 7.4
<#
.SYNOPSIS
    NEXT-STAGE red tests for ignored adapter rollback failures.
.DESCRIPTION
    Uses only temporary profiles and fake adapters. No real Web Host, Electron, Desktop core,
    or production profile is started or modified. The Web adapter cases inject Stop/Restore
    failures inside the module; the Desktop case drives the real begin/resume CLI with a fake
    adapter whose baseline RollbackCore returns ok=false.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

function Invoke-Behavior {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { Assert-True $false "$Name threw: $($_.Exception.Message) @ $($_.ScriptStackTrace)" }
}

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.WebHostAdapter.psm1') -Force -ErrorAction Stop
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-adapter-rollback-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

function New-NextWebRollbackAdapter {
    param([Parameter(Mandatory = $true)][string]$Root)
    $homeDir = Join-Path $Root 'home'
    $source = Join-Path $Root 'source'
    New-Item -ItemType Directory -Force -Path $homeDir, $source | Out-Null
    Set-Content -LiteralPath (Join-Path $source 'package.json') -Encoding utf8 -Value (
        '{"name":"rollback-fixture","version":"1.0.0","dsh":{"profile":{"bundles":["alpha-plugin"]}}}')
    Set-Content -LiteralPath (Join-Path $source 'cordis.patch.yml') -Encoding utf8 -Value '# original patch'
    return (New-AutoUpgradeWebHostAdapter -DshCommand 'dsh.cmd' -DshHome $homeDir -Profile web `
            -ProfilePath $source -ConfigText "- id: alpha-entry`n  name: alpha-plugin`n" `
            -Bundles @('alpha-plugin') -TimeoutSeconds 1)
}

function Assert-NextAdapterFailureVisible {
    param(
        [Parameter(Mandatory = $true)]$Result,
        [Parameter(Mandatory = $true)][string]$ExpectedReason
    )
    $ok = if ($null -eq $Result) { $null } elseif ($Result -is [System.Collections.IDictionary]) { $Result['ok'] } else { $Result.ok }
    Assert-True ($null -ne $ok -and -not [bool]$ok) `
        "adapter RollbackCore must return ok=false when a required rollback step fails (actual ok: $ok)"
    $json = if ($null -eq $Result) { '' } else { ConvertTo-Json -InputObject $Result -Depth 8 -Compress }
    Assert-Match $json ([regex]::Escape($ExpectedReason)) `
        "adapter result preserves the original rollback failure (actual: $json)"
}

try {
    Invoke-Behavior 'NEXT-STAGE Web adapter Stop failure cannot return ok=true' {
        $caseRoot = Join-Path $tmp 'web-stop'
        $adapter = New-NextWebRollbackAdapter -Root $caseRoot
        $module = Get-Module AutoUpgrade.WebHostAdapter
        & $module {
            function script:Stop-WebHostAdapterProcess {
                param($Process, [switch]$Kill)
                return @{ ok = $false; error = 'injected Web adapter Stop failure' }
            }
        }
        $result = & $adapter.RollbackCore @{ phase = 'baseline' }
        Assert-NextAdapterFailureVisible -Result $result -ExpectedReason 'injected Web adapter Stop failure'
    }

    Invoke-Behavior 'NEXT-STAGE Web adapter Restore failure cannot return ok=true' {
        $caseRoot = Join-Path $tmp 'web-restore'
        $adapter = New-NextWebRollbackAdapter -Root $caseRoot
        $commit = & $adapter.CommitEnabledSet @{ phase = 'baseline'; enabledBundles = @(); enabledEntryIds = @() }
        Assert-True ([bool]$commit.ok) 'fixture: initial live enabled-set commit succeeds before Restore injection'
        $module = Get-Module AutoUpgrade.ProfileActivation
        & $module {
            function script:Restore-AutoUpgradeProfileActivationPatch {
                param($Path, [string]$ProfileName)
                return @{ ok = $false; error = 'injected Web adapter Restore failure' }
            }
        }
        $result = & $adapter.RollbackCore @{ phase = 'baseline' }
        Assert-NextAdapterFailureVisible -Result $result -ExpectedReason 'injected Web adapter Restore failure'
    }

    Invoke-Behavior 'NEXT-STAGE Desktop baseline RollbackCore ok=false cannot report rolled-back success' {
        # Reuse the real production hash helpers without executing the script's main body.
        $resumeScript = Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopResume.ps1'
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($resumeScript, [ref]$null, [ref]$parseErrors)
        Assert-Equal 0 @($parseErrors).Count 'DesktopResume source parses for fixture-helper extraction'
        foreach ($name in @('Get-ResumeSha256Text', 'Get-ResumeTreeIdentity', 'Get-ResumeTreeHash')) {
            $functionAst = $ast.Find({ param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
            Assert-True ($null -ne $functionAst) "DesktopResume exposes fixture helper $name"
            . ([scriptblock]::Create($functionAst.Extent.Text))
        }

        $caseRoot = Join-Path $tmp 'desktop'
        $homeDir = Join-Path $caseRoot 'home'
        $source = Join-Path $caseRoot 'source'
        $nodeModules = Join-Path $source 'node_modules'
        $backup = Join-Path $caseRoot 'backup'
        New-Item -ItemType Directory -Force -Path $homeDir, $source, $nodeModules, $backup | Out-Null
        $manifestPath = Join-Path $source 'package.json'
        $patchPath = Join-Path $source 'cordis.patch.yml'
        Set-Content -LiteralPath $manifestPath -Encoding utf8 -Value (
            '{"name":"desktop-rollback-fixture","version":"1.0.0","dsh":{"profile":{"bundles":["alpha-plugin"]}}}')
        Set-Content -LiteralPath $patchPath -Encoding utf8 -Value '# desktop original patch'
        Set-Content -LiteralPath (Join-Path $backup 'package.json') -Encoding utf8 -Value (Get-Content -LiteralPath $manifestPath -Raw)
        Set-Content -LiteralPath (Join-Path $backup 'cordis.patch.yml') -Encoding utf8 -Value (Get-Content -LiteralPath $patchPath -Raw)
        $identity = [ordered]@{
            coreVersion = '1.0.0'
            manifestSha256 = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
            patchSha256 = (Get-FileHash -LiteralPath $patchPath -Algorithm SHA256).Hash.ToLowerInvariant()
            nodeModulesSha256 = Get-ResumeTreeHash -Path $nodeModules
            rosterSha256 = Get-ResumeSha256Text -Text 'alpha-plugin'
        }
        $planPath = Join-Path $caseRoot 'rehearsal-plan.json'
        Set-Content -LiteralPath $planPath -Encoding utf8 -Value (ConvertTo-Json -Depth 10 -InputObject ([ordered]@{
            kind = 'desktop-rehearsal-plan'; terminal = 'committed'; sourceIdentity = $identity
            targetCoreVersion = '2.0.0'; bundles = @('alpha-plugin')
        }))
        $pendingPath = Join-Path $caseRoot 'pending.json'
        Set-Content -LiteralPath $pendingPath -Encoding utf8 -Value (ConvertTo-Json -Depth 12 -InputObject ([ordered]@{
            kind = 'desktop-upgrade-pending'; profile = 'desktop'; preparationApplied = $true
            targetCoreVersion = '2.0.0'; rehearsalSourceIdentity = $identity
            enableBatches = @(@{ index = 1; bundles = @('alpha-plugin') }); incompatible = @()
            backup = @{ path = $backup; preparedBackupHash = Get-ResumeTreeHash -Path $backup }
            rehearsalPlan = $planPath; rehearsalPlanSha256 = (Get-FileHash -LiteralPath $planPath -Algorithm SHA256).Hash.ToLowerInvariant()
            orchestrationBundle = 'dsh-auto-upgrade'
        }))
        $adapterPath = Join-Path $caseRoot 'FakeDesktopResumeAdapter.psm1'
        $adapterText = @'
Set-StrictMode -Version Latest
$script:StatePath = Join-Path (Join-Path $PSScriptRoot 'home') 'next-desktop-rollback-state.json'
function Read-FakeState {
    $path = $script:StatePath
    return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
}
function Write-FakeState { param($State)
    $path = $script:StatePath
    Set-Content -LiteralPath $path -Encoding utf8 -Value (ConvertTo-Json -Depth 12 -InputObject $State)
}
function New-DesktopResumeAdapter {
    return [pscustomobject]@{
        GetLiveIdentity = { param($Context) return (Read-FakeState).liveIdentity }
        GetEnabledSet = { param($Context) return @((Read-FakeState).enabled) }
        CommitEnabledSet = { param($Context) return @{ ok = $true } }
        StopHost = { param($Context) return @{ ok = $true } }
        StartHost = { param($Context) return @{ ok = $true } }
        ProbeHost = { param($Context)
            return @{ ok = $false; infrastructure = $false; failedBundles = @(); error = 'controlled Desktop baseline probe failure' }
        }
        RollbackCore = { param($Context)
            $state = Read-FakeState
            $state.control.rollbackCalls = [int]$state.control.rollbackCalls + 1
            Write-FakeState $state
            return @{ ok = $false; error = 'injected Desktop RollbackCore returned failure' }
        }
        DetectConcurrentHost = { param($Context) return @{ detected = $false } }
    }
}
Export-ModuleMember -Function New-DesktopResumeAdapter
'@
        Set-Content -LiteralPath $adapterPath -Encoding utf8 -Value $adapterText
        $statePath = Join-Path $homeDir 'next-desktop-rollback-state.json'
        Set-Content -LiteralPath $statePath -Encoding utf8 -Value (ConvertTo-Json -Depth 12 -InputObject ([ordered]@{
            liveIdentity = $identity; enabled = @(); control = @{ rollbackCalls = 0 }
        }))
        $recordPath = Join-Path $homeDir 'auto-upgrade\desktop-resume.json'
        $common = @($resumeScript, '-DshHome', $homeDir, '-Profile', 'desktop', '-PendingPath', $pendingPath,
            '-AdapterPath', $adapterPath, '-RecordPath', $recordPath)
        $begin = Invoke-Script $common
        Assert-Equal 0 $begin.Code "fixture: Desktop begin succeeds: $($begin.Text)"
        $beginJson = if ([string]::IsNullOrWhiteSpace([string]$begin.JSON)) { $null } else { ConvertFrom-Json -InputObject $begin.JSON }
        Assert-Equal 'awaiting-restart' ([string]$beginJson.terminal) 'fixture: durable record awaits restart'
        if ($begin.Code -ne 0 -or $null -eq $beginJson) { return }

        $restarted = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        $restarted.liveIdentity.coreVersion = '2.0.0'
        Set-Content -LiteralPath $statePath -Encoding utf8 -Value (ConvertTo-Json -Depth 12 -InputObject $restarted)
        $revision = [long](Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json).revision
        $resume = Invoke-Script (@($common) + @('-Resume', '-ExpectedRevision', [string]$revision))
        $json = if ([string]::IsNullOrWhiteSpace([string]$resume.JSON)) { $null } else { ConvertFrom-Json -InputObject $resume.JSON }
        Assert-True ($null -ne $json) "Desktop resume emitted JSON: $($resume.Text)"
        if ($null -eq $json) { return }
        $resultText = ConvertTo-Json -Depth 12 -InputObject $json -Compress
        Assert-True (-not [bool]$json.ok) "RollbackCore ok=false must not produce a successful result: $resultText"
        Assert-True ([string]$json.terminal -in @('rollback-failed', 'attention')) `
            "Desktop rollback failure must be rollback-failed/attention (actual: $($json.terminal))"
        Assert-Match $resultText 'injected Desktop RollbackCore returned failure' `
            "Desktop result preserves the adapter rollback error: $resultText"
        Assert-True ($resume.Code -ne 0) "Desktop rollback failure must exit nonzero (actual: $($resume.Code))"
        $durable = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json
        Assert-True ([string]$durable.terminal -in @('rollback-failed', 'attention')) `
            "durable Desktop record must not claim rolled-back (actual: $($durable.terminal))"
        $durableText = ConvertTo-Json -Depth 12 -InputObject $durable -Compress
        Assert-Match $durableText 'injected Desktop RollbackCore returned failure' `
            "durable Desktop record preserves the adapter rollback error: $durableText"
        $finalState = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        Assert-Equal 1 ([int]$finalState.control.rollbackCalls) 'fixture: baseline RollbackCore was actually called once'
    }
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL adapter-rollback-failure-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS adapter-rollback-failure-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
