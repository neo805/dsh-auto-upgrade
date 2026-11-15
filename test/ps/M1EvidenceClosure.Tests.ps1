# M1 fail-closed matrix, host A/B binding, and Postcheck suite-v5 closure tests.
# Run: pwsh -File test/ps/M1EvidenceClosure.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.HostToolProbe.psm1') -Force
# Import the matrix last so its exported function is also available to this test script.
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.ToolProbe.psm1') -Force

function New-M1Plan {
    param([AllowNull()][object[]]$Probes)
    if ($null -eq $Probes) {
        $Probes = @([pscustomobject]@{ id = 'one'; tool = 'alpha'; request = [ordered]@{ fixture = 'safe.txt' } })
    }
    return [pscustomobject]@{
        sceneA = [pscustomobject]@{ hostIdentity = 'host-a'; candidateHash = 'hash-a' }
        sceneB = [pscustomobject]@{ hostIdentity = 'host-b'; candidateHash = 'hash-b' }
        probes = $Probes
        durationWarningMs = 1000
        officialAbsorptionMap = @{}
    }
}

function New-M1Outcome {
    param(
        [bool]$Ok = $true,
        [AllowNull()][string]$Error = $null,
        [object[]]$Tools = @('alpha')
    )
    return @{ ok = $Ok; error = $Error; tools = $Tools; result = $null; durationMs = 0 }
}

function Assert-M1Throws {
    param([scriptblock]$Action, [string]$Name)
    $threw = $false
    try { $null = & $Action } catch { $threw = $true }
    Assert-True $threw $Name
}

function Assert-M1FailClosed {
    param([scriptblock]$Action, [string]$Name)
    try {
        $result = & $Action
    } catch {
        Assert-True $true "$Name (rejected with an error)"
        return
    }
    if ($null -eq $result -or $null -eq $result.summary) {
        Assert-True $false "$Name (no vetoing result was produced)"
        return
    }
    Assert-True ([bool]$result.summary.veto -and -not [bool]$result.summary.passed) `
        "$Name (classification was $($result.probes[0].classification); summary was $($result.summary | ConvertTo-Json -Compress))"
}

function New-M1HostPlan {
    return [pscustomobject]@{
        sceneA = [pscustomobject]@{ hostIdentity = 'host-a'; candidateHash = 'hash-a' }
        sceneB = [pscustomobject]@{ hostIdentity = 'host-b'; candidateHash = 'hash-b' }
        probes = @([pscustomobject]@{
                id = 'one'; tool = 'alpha'
                arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
                request = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
            })
        durationWarningMs = 1000
        officialAbsorptionMap = @{}
    }
}

function New-M1HostReport {
    param(
        [ValidateSet('A', 'B')][string]$Scene,
        [string]$HostIdentity,
        [string]$CandidateHash,
        [string]$Tool = 'alpha',
        [object]$Arguments = $null
    )
    if ($null -eq $Arguments) { $Arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' } }
    return [pscustomobject]@{
        schemaVersion = 1
        scene = $Scene
        hostIdentity = $HostIdentity
        candidateHash = $CandidateHash
        tools = @('alpha')
        probes = @([pscustomobject]@{
                id = 'one'
                tool = $Tool
                arguments = $Arguments
                request = $Arguments
                ok = $true
                error = $null
                result = [pscustomobject]@{ accepted = $true }
                durationMs = 1
            })
    }
}

function Assert-M1HostBindingRejected {
    param($Plan, $ReportA, $ReportB, [string]$Name, [string]$OutPath)
    $runner = {
        param($Scene, $Spec, $ReportPath)
        if ($Scene -eq 'A') { return $ReportA }
        return $ReportB
    }.GetNewClosure()
    Assert-M1FailClosed -Name $Name -Action {
        Invoke-AutoUpgradeHostToolAb -Plan $Plan -SceneRunner $runner -OutPath $OutPath
    }
}

function New-M1ToolReport {
    param(
        [string]$Tool = 'alpha',
        [string]$HashA = 'hash-a',
        [string]$HashB = 'hash-b'
    )
    $sceneA = [ordered]@{ hostIdentity = 'host-a'; candidateHash = $HashA }
    $sceneB = [ordered]@{ hostIdentity = 'host-b'; candidateHash = $HashB }
    return [ordered]@{
        schemaVersion = 1
        kind = 'tool-ab-v1'
        sceneA = $sceneA
        sceneB = $sceneB
        summary = [ordered]@{
            total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0
            preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0
        }
        probes = @([ordered]@{
                id = 'one'; tool = $Tool; classification = 'pass'; veto = $false
                warningReasons = @(); fixture = 'safe.txt'; durationMsA = 1; durationMsB = 1
                sceneA = $sceneA; sceneB = $sceneB
                arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
            })
    }
}

function New-M1EvidenceFixture {
    param([string]$Root)
    $homeDir = Join-Path $Root 'home'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $Root 'candidate'
    New-Item -ItemType Directory -Force -Path $live, (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir (Join-Path $homeDir 'auto-upgrade') -Profile demo `
        -LivePath $live -CandidatePath $candidate -Now '2026-10-28T12:00:00+08:00' -TxnId 'm1-closure'
    $record.candidateOwnershipFingerprint = Get-ProfileOwnershipFingerprint -ProfilePath $live
    $record.phase = 'promoted'
    $gate = [ordered]@{
        gate = 'web'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null; marker = $true
        url = 'http://127.0.0.1:1'; status = 200; durationMs = 1; error = $null
        hostExecutable = 'C:\fixture\dsh.cmd'
        hostProbe = [ordered]@{
            schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
            endpoint = 'http://127.0.0.1:1/rpc'; durationMs = 1; entryCount = 0; activeCount = 0
            entries = @(); error = $null
        }
    }
    return [pscustomobject]@{ home = $homeDir; live = $live; candidate = $candidate; record = $record; gate = $gate }
}

function Write-M1V5Evidence {
    param($Fixture, $ToolReport, [string]$AttemptId, [string]$Now)
    return Write-AutoUpgradePostcheckAttestation -Record $Fixture.record -DshHome $Fixture.home `
        -Gate $Fixture.gate -HostVersion '0.2.2-rc.2' -HostSource 'test' -AttemptId $AttemptId `
        -Now $Now -RequireHostProbe -RequireToolProbe -ToolProbe $ToolReport
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-m1-closure-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    # ------------------------------------------------------------ matrix: every malformed or unknown outcome fails closed
    $plan = New-M1Plan
    Assert-M1FailClosed -Name 'matrix: two empty errors are invalid evidence, not pass' -Action {
        Invoke-AutoUpgradeToolAbMatrix -Plan $plan -ProbeRunner {
            param($scene, $probe)
            return New-M1Outcome -Ok $false -Error $null
        }
    }
    Assert-M1FailClosed -Name 'matrix: different failures on A and B are invalid evidence, not pass' -Action {
        Invoke-AutoUpgradeToolAbMatrix -Plan $plan -ProbeRunner {
            param($scene, $probe)
            return New-M1Outcome -Ok $false -Error "failure-$($scene.hostIdentity)"
        }
    }
    $duplicatePlan = New-M1Plan -Probes @(
        [pscustomobject]@{ id = 'duplicate'; tool = 'alpha'; request = @{} },
        [pscustomobject]@{ id = 'duplicate'; tool = 'alpha'; request = @{} }
    )
    Assert-M1FailClosed -Name 'matrix: duplicate probe ids cannot overwrite outcomes' -Action {
        Invoke-AutoUpgradeToolAbMatrix -Plan $duplicatePlan -ProbeRunner {
            param($scene, $probe)
            return New-M1Outcome
        }
    }
    $emptyPlan = New-M1Plan -Probes @()
    Assert-M1FailClosed -Name 'matrix: an empty probe plan cannot produce a passed report' -Action {
        Invoke-AutoUpgradeToolAbMatrix -Plan $emptyPlan -ProbeRunner {
            param($scene, $probe)
            return New-M1Outcome
        }
    }
    Assert-M1FailClosed -Name 'matrix: outcomes without ok/error fields are invalid evidence' -Action {
        Invoke-AutoUpgradeToolAbMatrix -Plan $plan -ProbeRunner {
            param($scene, $probe)
            return @{ tools = @('alpha'); result = $null; durationMs = 0 }
        }
    }

    # ------------------------------------------------------------ host A/B: reports are bound to the original scene and exact probe plan
    $hostPlan = New-M1HostPlan
    $reportA = New-M1HostReport -Scene A -HostIdentity host-a -CandidateHash hash-a
    $reportB = New-M1HostReport -Scene B -HostIdentity host-b -CandidateHash hash-b
    Assert-M1HostBindingRejected -Plan $hostPlan -ReportA $reportB -ReportB $reportA `
        -Name 'host A/B: swapped scene identities are rejected' -OutPath (Join-Path $tmp 'host-scene.json')
    $wrongIdentity = New-M1HostReport -Scene A -HostIdentity wrong-host -CandidateHash hash-a
    Assert-M1HostBindingRejected -Plan $hostPlan -ReportA $wrongIdentity -ReportB $reportB `
        -Name 'host A/B: hostIdentity must match the plan, not rebuild it' -OutPath (Join-Path $tmp 'host-identity.json')
    $wrongHash = New-M1HostReport -Scene B -HostIdentity host-b -CandidateHash stale-hash
    Assert-M1HostBindingRejected -Plan $hostPlan -ReportA $reportA -ReportB $wrongHash `
        -Name 'host A/B: candidateHash must match the plan' -OutPath (Join-Path $tmp 'host-hash.json')
    $wrongTool = New-M1HostReport -Scene B -HostIdentity host-b -CandidateHash hash-b -Tool other-tool
    Assert-M1HostBindingRejected -Plan $hostPlan -ReportA $reportA -ReportB $wrongTool `
        -Name 'host A/B: probe tool must match the requested tool' -OutPath (Join-Path $tmp 'host-tool.json')
    $wrongArguments = New-M1HostReport -Scene B -HostIdentity host-b -CandidateHash hash-b `
        -Arguments ([ordered]@{ fixture = 'safe.txt'; mode = 'replaced' })
    Assert-M1HostBindingRejected -Plan $hostPlan -ReportA $reportA -ReportB $wrongArguments `
        -Name 'host A/B: probe arguments must match the requested arguments' -OutPath (Join-Path $tmp 'host-arguments.json')

    # A no-op fake host makes this test deterministic without starting DSH or an upgrade.
    # A pre-existing output must never be accepted as the new scene's report.
    $staleRoot = Join-Path $tmp 'stale-scene'
    $staleHome = Join-Path $staleRoot 'home'
    $staleProfile = Join-Path $staleHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $staleProfile | Out-Null
    $noop = Join-Path $staleRoot 'noop.cmd'
    Set-Content -LiteralPath $noop -Value "@echo off`r`nexit /b 0`r`n" -Encoding ascii
    $staleOut = Join-Path $staleRoot 'stale-report.json'
    $staleReport = New-M1HostReport -Scene A -HostIdentity host-a -CandidateHash hash-a
    [System.IO.File]::WriteAllText($staleOut, ($staleReport | ConvertTo-Json -Depth 20))
    Assert-M1Throws -Name 'host A/B: a stale OutPath is not accepted when the new host writes nothing' -Action {
        Invoke-AutoUpgradeHostProbeScene -DshCommand $noop -DshHome $staleHome -ProfilePath $staleProfile `
            -Scene A -HostIdentity host-a -CandidateHash hash-a `
            -Probes $hostPlan.probes -OutPath $staleOut -TimeoutSeconds 1
    }

    # ------------------------------------------------------------ suite v5 requires both live host and complete, internally consistent tool evidence
    $fixture = New-M1EvidenceFixture -Root (Join-Path $tmp 'evidence')
    $validTool = New-M1ToolReport
    $noHostGate = [ordered]@{}
    foreach ($key in $fixture.gate.Keys) { $noHostGate[$key] = $fixture.gate[$key] }
    $noHostGate.Remove('hostProbe')
    Assert-M1Throws -Name 'suite v5: RequireToolProbe also requires live host-RPC evidence' -Action {
        Write-AutoUpgradePostcheckAttestation -Record $fixture.record -DshHome $fixture.home `
            -Gate $noHostGate -HostVersion '0.2.2-rc.2' -HostSource 'test' -AttemptId 'no-host' `
            -Now '2026-10-28T12:01:00+08:00' -RequireToolProbe -ToolProbe $validTool
    }
    Assert-M1Throws -Name 'suite v5: RequireToolProbe without a tool report is rejected' -Action {
        Write-AutoUpgradePostcheckAttestation -Record $fixture.record -DshHome $fixture.home `
            -Gate $fixture.gate -HostVersion '0.2.2-rc.2' -HostSource 'test' -AttemptId 'no-tool' `
            -Now '2026-10-28T12:02:00+08:00' -RequireHostProbe -RequireToolProbe
    }
    $fakePassed = New-M1ToolReport
    $fakePassed.summary.regressions = 1
    $fakePassed.probes[0].classification = 'regression'
    Assert-M1Throws -Name 'suite v5: summary.passed cannot override a regression probe' -Action {
        Write-M1V5Evidence -Fixture $fixture -ToolReport $fakePassed -AttemptId 'fake-passed' -Now '2026-10-28T12:03:00+08:00'
    }
    $badCounts = New-M1ToolReport
    $badCounts.summary.warnings = 1
    Assert-M1Throws -Name 'suite v5: summary counts must be recomputed from probe classifications' -Action {
        Write-M1V5Evidence -Fixture $fixture -ToolReport $badCounts -AttemptId 'bad-counts' -Now '2026-10-28T12:04:00+08:00'
    }

    # Different tool plans and A/B candidate identities require different plan hashes.
    $baseReference = Write-M1V5Evidence -Fixture $fixture -ToolReport (New-M1ToolReport) `
        -AttemptId 'plan-base' -Now '2026-10-28T12:05:00+08:00'
    $baseDocument = Get-JsonFile -Path $baseReference.path
    $toolReference = Write-M1V5Evidence -Fixture $fixture -ToolReport (New-M1ToolReport -Tool replacement-tool) `
        -AttemptId 'plan-tool' -Now '2026-10-28T12:06:00+08:00'
    $toolDocument = Get-JsonFile -Path $toolReference.path
    Assert-True ([string]$baseDocument.probeSuite.planHash -cne [string]$toolDocument.probeSuite.planHash) `
        'suite v5: replacing the tool plan must change probeSuite.planHash'
    $hashReference = Write-M1V5Evidence -Fixture $fixture -ToolReport (New-M1ToolReport -HashB replaced-hash) `
        -AttemptId 'plan-hash' -Now '2026-10-28T12:07:00+08:00'
    $hashDocument = Get-JsonFile -Path $hashReference.path
    Assert-True ([string]$baseDocument.probeSuite.planHash -cne [string]$hashDocument.probeSuite.planHash) `
        'suite v5: replacing an A/B candidate identity must change probeSuite.planHash'

    # Replace raw tool evidence and repair both hashes, emulating a caller that can write
    # a complete attestation. Semantic plan binding must still reject the substitution.
    $replaceReference = Write-M1V5Evidence -Fixture $fixture -ToolReport (New-M1ToolReport) `
        -AttemptId 'report-base' -Now '2026-10-28T12:08:00+08:00'
    $fixture.record.attestations = @($replaceReference)
    $baselineCheck = Test-AutoUpgradePostcheckEvidence -Record $fixture.record
    Assert-True ($baselineCheck.ok) `
        "suite v5: unreplaced evidence is a valid baseline (problems: $($baselineCheck.problems -join '; '))"
    $replaceDocument = Get-JsonFile -Path $replaceReference.path
    $replaceRaw = Get-JsonFile -Path $replaceDocument.rawEvidencePath
    $replaceRaw.gate.toolProbe.probes[0].id = 'replacement-id'
    $replaceRaw.gate.toolProbe.probes[0].tool = 'replacement-tool'
    Write-TextAtomic -Path $replaceDocument.rawEvidencePath -Text ((ConvertTo-CanonicalJson -Value $replaceRaw) + "`n")
    $replaceDocument.rawEvidenceHash = Get-FileHashHex -Path $replaceDocument.rawEvidencePath
    Write-TextAtomic -Path $replaceReference.path -Text ((ConvertTo-CanonicalJson -Value $replaceDocument) + "`n")
    $replaceReference.sha256 = Get-FileHashHex -Path $replaceReference.path
    $fixture.record.attestations = @($replaceReference)
    $replacementCheck = Test-AutoUpgradePostcheckEvidence -Record $fixture.record
    Assert-True (-not $replacementCheck.ok) `
        "suite v5: same-total replacement tool evidence is rejected (problems: $($replacementCheck.problems -join '; '))"
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Output "FAIL: $($script:Failures.Count) / $script:Assertions assertions failed"
    $script:Failures | ForEach-Object { Write-Output " - $_" }
    exit 1
}
Write-Output "PASS: $script:Assertions assertions"
