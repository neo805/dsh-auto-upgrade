# M1 fixture transport contract: the CLI must produce a reviewable tool-ab-v1
# report from relative fixture names, fail closed on unsafe/missing evidence, and
# never leak scene secrets or local absolute paths.
# Run: pwsh -File test/ps/ToolProbeCli.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$cli = Join-Path $root 'scripts\Invoke-AutoUpgradeToolProbe.ps1'
if (-not (Test-Path -LiteralPath $cli -PathType Leaf)) {
    Write-Host "FAIL tool-probe-cli: target script is missing: $cli (0 assertions executed)" -ForegroundColor Red
    exit 1
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('au-toolprobe-cli-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Path $work -Force | Out-Null

function New-SceneFixture {
    param([string]$Scene, [string]$Name, [string[]]$Tools, [hashtable]$Results)
    $dir = Join-Path $work $Scene
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $payload = @{ tools = @($Tools); results = $Results }
    $payload | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $dir ($Name + '.json')) -Encoding utf8
}

function Invoke-ToolProbeCli {
    param([string]$PlanPath, [string]$FixtureRoot, [string]$OutPath, [switch]$FailOnVeto)
    $args = @('-NoProfile', '-File', $cli, '-PlanPath', $PlanPath, '-FixtureRoot', $FixtureRoot, '-OutPath', $OutPath)
    if ($FailOnVeto) { $args += '-FailOnVeto' }
    $text = & pwsh @args 2>&1 | Out-String
    return @{ Code = $LASTEXITCODE; Text = $text }
}

try {
    New-SceneFixture -Scene 'a' -Name 'stable' -Tools @('alpha') -Results @{ alpha = @{ ok = $true; result = @{ value = 1 }; durationMs = 10 } }
    New-SceneFixture -Scene 'b' -Name 'stable' -Tools @('alpha') -Results @{ alpha = @{ ok = $true; result = @{ value = 1 }; durationMs = 12 } }
    New-SceneFixture -Scene 'a' -Name 'regressed' -Tools @('beta') -Results @{ beta = @{ ok = $true; result = @{ value = 2 }; durationMs = 10 } }
    New-SceneFixture -Scene 'b' -Name 'regressed' -Tools @('beta') -Results @{ beta = @{ ok = $false; error = 'new failure'; durationMs = 10 } }
    New-SceneFixture -Scene 'a' -Name 'absorbed' -Tools @('old-tool') -Results @{ 'old-tool' = @{ ok = $true; result = @{ value = 3 }; durationMs = 10 } }
    New-SceneFixture -Scene 'b' -Name 'absorbed' -Tools @('official.old') -Results @{ 'official.old' = @{ ok = $true; result = @{ value = 3 }; durationMs = 10 } }

    $passPlan = Join-Path $work 'pass.json'
    [ordered]@{
        sceneA = @{ hostIdentity = 'a'; candidateHash = 'hash-a' }
        sceneB = @{ hostIdentity = 'b'; candidateHash = 'hash-b' }
        probes = @(@{ id = 'stable'; tool = 'alpha'; request = @{ fixture = 'stable' } })
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $passPlan -Encoding utf8
    $passOut = Join-Path $work 'pass-report.json'
    $pass = Invoke-ToolProbeCli -PlanPath $passPlan -FixtureRoot $work -OutPath $passOut -FailOnVeto
    Assert-Equal 0 $pass.Code 'pass: exit 0'
    Assert-True (Test-Path -LiteralPath $passOut) 'pass: report exists'
    $passReport = Get-Content -LiteralPath $passOut -Raw | ConvertFrom-Json
    Assert-Equal 'tool-ab-v1' $passReport.kind 'pass: report kind'
    Assert-Equal 'fixture' $passReport.transport 'pass: fixture transport is labelled'
    Assert-Equal $true $passReport.summary.passed 'pass: summary passed'
    Assert-Equal 1 $passReport.summary.total 'pass: one probe'

    $vetoPlan = Join-Path $work 'veto.json'
    [ordered]@{
        sceneA = @{ hostIdentity = 'a'; candidateHash = 'hash-a'; token = 'scene-secret-token' }
        sceneB = @{ hostIdentity = 'b'; candidateHash = 'hash-b'; cookie = 'scene-secret-cookie' }
        probes = @(
            @{ id = 'regressed'; tool = 'beta'; request = @{ fixture = 'regressed'; token = 'request-secret-token' } }
            @{ id = 'absorbed'; tool = 'old-tool'; request = @{ fixture = 'absorbed' } }
        )
        officialAbsorptionMap = @{ 'old-tool' = 'official.old' }
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $vetoPlan -Encoding utf8
    $vetoOut = Join-Path $work 'veto-report.json'
    $veto = Invoke-ToolProbeCli -PlanPath $vetoPlan -FixtureRoot $work -OutPath $vetoOut -FailOnVeto
    Assert-Equal 2 $veto.Code 'veto: exit 2 when requested'
    $vetoReport = Get-Content -LiteralPath $vetoOut -Raw | ConvertFrom-Json
    Assert-Equal $true $vetoReport.summary.veto 'veto: summary veto'
    Assert-Equal 1 $vetoReport.summary.regressions 'veto: one regression'
    Assert-Equal 1 $vetoReport.summary.officialAbsorptions 'veto: one official absorption'
    $vetoJson = Get-Content -LiteralPath $vetoOut -Raw
    foreach ($sentinel in @('scene-secret-token', 'scene-secret-cookie', 'request-secret-token')) {
        Assert-True ($vetoJson -notmatch [regex]::Escape($sentinel)) "veto: '$sentinel' is absent"
    }
    Assert-True ($vetoJson -notmatch [regex]::Escape($work)) 'veto: no absolute fixture root'

    $unsafePlan = Join-Path $work 'unsafe.json'
    [ordered]@{
        sceneA = @{ hostIdentity = 'a'; candidateHash = 'hash-a' }
        sceneB = @{ hostIdentity = 'b'; candidateHash = 'hash-b' }
        probes = @(@{ id = 'unsafe'; tool = 'alpha'; request = @{ fixture = '..\escape' } })
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $unsafePlan -Encoding utf8
    $unsafe = Invoke-ToolProbeCli -PlanPath $unsafePlan -FixtureRoot $work -OutPath (Join-Path $work 'unsafe-report.json')
    Assert-Equal 1 $unsafe.Code 'unsafe: rejected'
    Assert-Match $unsafe.Text 'fixture' 'unsafe: error identifies fixture path'

    $missingPlan = Join-Path $work 'missing.json'
    [ordered]@{
        sceneA = @{ hostIdentity = 'a'; candidateHash = 'hash-a' }
        sceneB = @{ hostIdentity = 'b'; candidateHash = 'hash-b' }
        probes = @(@{ id = 'missing'; tool = 'alpha'; request = @{ fixture = 'does-not-exist' } })
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $missingPlan -Encoding utf8
    $missing = Invoke-ToolProbeCli -PlanPath $missingPlan -FixtureRoot $work -OutPath (Join-Path $work 'missing-report.json')
    Assert-Equal 1 $missing.Code 'missing fixture: rejected'
} catch {
    Assert-True $false "unhandled tool-probe-cli test error: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL tool-probe-cli: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS tool-probe-cli: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
