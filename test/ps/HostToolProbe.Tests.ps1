# M1 real transport: a temporary host overlay plus a deterministic scene join.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.HostToolProbe.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host 'FAIL [M1/host-transport] AutoUpgrade.HostToolProbe.psm1 is missing' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-host-tool-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $temp | Out-Null
try {
    $overlay = Join-Path $temp 'probe.patch.yml'
    New-AutoUpgradeHostProbeOverlay -Path $overlay | Out-Null
    $overlayText = Get-Content -LiteralPath $overlay -Raw
    Assert-True ($overlayText -match '- insert:') 'M1: overlay inserts a loader row'
    Assert-True ($overlayText -match "id: auto-upgrade-host-probe") 'M1: overlay has a stable probe id'
    Assert-True ($overlayText -match "'dsh-auto-upgrade/host-probe'") 'M1: overlay resolves the subpath export'

    $request = New-AutoUpgradeHostProbeRequest -Scene 'A' -HostIdentity 'host-a' -CandidateHash 'hash-a' `
        -Probes @(@{ id = 'p1'; tool = 'markitdown'; arguments = @{ path = 'fixture.txt' } }) -OutPath (Join-Path $temp 'a.json')
    Assert-Equal 1 $request.schemaVersion 'M1: request schema is versioned'
    Assert-Equal 'A' $request.scene 'M1: request carries its scene'
    Assert-Equal 'markitdown' $request.probes[0].tool 'M1: request carries the tool name'
    Assert-True ([System.IO.Path]::IsPathRooted($request.outPath)) 'M1: report path is absolute'

    $rejected = $false
    try { New-AutoUpgradeHostProbeRequest -Scene 'C' -HostIdentity 'h' -CandidateHash 'c' -Probes @(@{ id = 'p'; tool = 't' }) -OutPath (Join-Path $temp 'bad.json') | Out-Null } catch { $rejected = $true }
    Assert-True $rejected 'M1: unknown scene is rejected'

    $reportA = [pscustomobject]@{
        scene = 'A'; hostIdentity = 'host-a'; candidateHash = 'hash-a'; tools = @('markitdown')
        probes = @([pscustomobject]@{ id = 'p1'; tool = 'markitdown'; ok = $true; error = $null; result = @([pscustomobject]@{ type = 'text'; text = 'string' }); durationMs = 10 })
    }
    $reportB = [pscustomobject]@{
        scene = 'B'; hostIdentity = 'host-b'; candidateHash = 'hash-b'; tools = @('markitdown')
        probes = @([pscustomobject]@{ id = 'p1'; tool = 'markitdown'; ok = $true; error = $null; result = @([pscustomobject]@{ type = 'text'; text = 'string' }); durationMs = 12 })
    }
    $runner = {
        param($scene, $spec, $reportPath)
        if ($scene -eq 'A') { return $reportA }
        return $reportB
    }
    $plan = [pscustomobject]@{
        sceneA = [pscustomobject]@{ hostIdentity = 'host-a'; candidateHash = 'hash-a' }
        sceneB = [pscustomobject]@{ hostIdentity = 'host-b'; candidateHash = 'hash-b' }
        probes = @([pscustomobject]@{ id = 'p1'; tool = 'markitdown'; arguments = @{ fixture = 'fixture.txt' } })
    }
    $out = Join-Path $temp 'ab.json'
    $result = Invoke-AutoUpgradeHostToolAb -Plan $plan -SceneRunner $runner -OutPath $out
    Assert-Equal 'tool-ab-v1' $result.kind 'M1: host transport emits the matrix kind'
    Assert-Equal 1 $result.summary.total 'M1: one probe is compared'
    Assert-Equal $true $result.summary.passed 'M1: identical host results pass'
    Assert-Equal 'fixture.txt' $result.probes[0].fixture 'M1: fixture label survives the join'
    Assert-True (Test-Path -LiteralPath $out) 'M1: the matrix report is persisted'

    $reportBBad = [pscustomobject]@{
        scene = 'B'; hostIdentity = 'host-b'; candidateHash = 'hash-b'; tools = @('markitdown')
        probes = @([pscustomobject]@{ id = 'p1'; tool = 'markitdown'; ok = $false; error = 'boom'; result = $null; durationMs = 4 })
    }
    $badRunner = {
        param($scene, $spec, $reportPath)
        if ($scene -eq 'A') { return $reportA }
        return $reportBBad
    }
    $bad = Invoke-AutoUpgradeHostToolAb -Plan $plan -SceneRunner $badRunner -OutPath (Join-Path $temp 'ab-bad.json')
    Assert-Equal 'regression' $bad.probes[0].classification 'M1: a new error is a regression'
    Assert-Equal $true $bad.summary.veto 'M1: a regression vetoes the matrix'
    Assert-Equal $false $bad.summary.passed 'M1: a veto is not a pass'

    $missing = [pscustomobject]@{ scene = 'A'; hostIdentity = 'host-a'; candidateHash = 'hash-a'; tools = @(); probes = @() }
    $threw = $false
    try { ConvertFrom-AutoUpgradeHostProbeReport -Report ([pscustomobject]@{ scene = 'A'; hostIdentity = ''; candidateHash = ''; tools = @(); probes = @() }) | Out-Null } catch { $threw = $true }
    Assert-True $threw 'M1: a report without identity is rejected'
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL host-tool-probe: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS host-tool-probe: $($script:Assertions) assertions"
