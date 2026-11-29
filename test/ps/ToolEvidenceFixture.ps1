# Shared N1 fixture: a deterministic pre-change tool A/B report and CLI binding checks.
# Dot-source after TestHarness.ps1 and AutoUpgrade.Core.psm1.

function Get-TestSceneAHash {
    # sceneA names the live *install graph*; content hashes went stale whenever the running
    # host rewrote settings.yaml / .effort-router/state.json between plan and probe.
    param([Parameter(Mandatory = $true)][string]$LivePath)
    if (Get-Command Get-ProfileInstallGraphFingerprint -ErrorAction SilentlyContinue) {
        return [string](Get-ProfileInstallGraphFingerprint -ProfilePath $LivePath).hash
    }
    return [string](Get-ProfileContentFingerprint -ProfilePath $LivePath).hash
}

function New-TestToolAbEvidence {
    <#
    .SYNOPSIS  Write a deterministic pre-change tool A/B report for a transaction.
    .DESCRIPTION  Current production mints tool-ab-v2 for core and for every transaction that
                  names a plugin, so the shared fixture defaults to v2. -LegacyV1 stays available
                  for the read-only legacy paths that must keep accepting old receipts.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$LivePath,
        [Parameter(Mandatory = $true)][string]$CandidatePath,
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$HostIdentity = 'fixture-host',
        [switch]$LegacyV1
    )
    $safeName = [regex]::Replace($Name, '[^A-Za-z0-9_.-]', '-')
    $path = Join-Path $DshHome "auto-upgrade\fixtures\$safeName-tool-ab.json"
    $hashA = Get-TestSceneAHash -LivePath $LivePath
    $hashB = (Get-ProfileContentFingerprint -ProfilePath $CandidatePath).hash
    $hostA = Get-ShortHash -Text "A|$HostIdentity" -Length 64
    $hostB = Get-ShortHash -Text "B|$HostIdentity" -Length 64
    $sceneA = [ordered]@{ hostIdentity = $hostA; candidateHash = $hashA }
    $sceneB = [ordered]@{ hostIdentity = $hostB; candidateHash = $hashB }
    $arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
    if ($LegacyV1) {
        $report = [ordered]@{
            schemaVersion = 1
            kind = 'tool-ab-v1'
            completed = $true
            transport = 'deterministic-pre-change-fixture'
            sceneA = $sceneA
            sceneB = $sceneB
            durationWarningMs = 1000
            officialAbsorptionMap = [ordered]@{}
            summary = [ordered]@{
                total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0
                preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0
            }
            probes = @([ordered]@{
                    id = 'pre-change-smoke'; tool = 'alpha'; classification = 'pass'; veto = $false
                    warningReasons = @(); fixture = 'safe.txt'; durationMsA = 1; durationMsB = 1
                    sceneA = $sceneA; sceneB = $sceneB
                    arguments = $arguments
                    request = $arguments
                })
        }
    } else {
        # v2 freezes recomputable A/B outcomes instead of the claim, so the report must be
        # internally consistent: equal shapes, equal durations, and a derived 'pass'.
        $report = [ordered]@{
            schemaVersion = 2
            kind = 'tool-ab-v2'
            completed = $true
            transport = 'deterministic-pre-change-fixture'
            sceneA = $sceneA
            sceneB = $sceneB
            durationWarningMs = 1000
            officialAbsorptionMap = [ordered]@{}
            summary = [ordered]@{
                total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0
                preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0
            }
            probes = @([ordered]@{
                    id = 'pre-change-smoke'; tool = 'alpha'; classification = 'pass'; veto = $false
                    warningReasons = @(); fixture = 'safe.txt'
                    sceneA = $sceneA; sceneB = $sceneB
                    arguments = $arguments
                    request = $arguments
                    outcomes = [ordered]@{
                        A = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
                        B = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
                    }
                })
        }
    }
    Write-TextAtomic -Path $path -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    return [pscustomobject]@{
        Path = $path
        Report = $report
        Hash = Get-FileHashHex -Path $path
        HashA = $hashA
        HashB = $hashB
    }
}

function Get-TestArgumentValue {
    param([string[]]$Arguments, [string]$Name)
    for ($index = 0; $index -lt $Arguments.Count - 1; $index++) {
        if ($Arguments[$index] -ceq $Name) { return $Arguments[$index + 1] }
    }
    return $null
}

function Test-TestVerificationToolBinding {
    param($Report, $ToolEvidence)
    # Get-JsonFile returns an IDictionary; PSObject.Properties does not expose its keys.
    if ($Report -is [System.Collections.IDictionary]) {
        if (-not $Report.Contains('toolProbe') -or -not $Report.Contains('toolProbeHash')) { return $false }
        $probeValue = $Report['toolProbe']
        $hashValue = $Report['toolProbeHash']
    } else {
        $probeProperty = $Report.PSObject.Properties['toolProbe']
        $hashProperty = $Report.PSObject.Properties['toolProbeHash']
        if ($null -eq $probeProperty -or $null -eq $hashProperty) { return $false }
        $probeValue = $probeProperty.Value
        $hashValue = $hashProperty.Value
    }
    if ($null -eq $probeValue -or $probeValue -is [string]) { return $false }
    if ([string]$hashValue -cne $ToolEvidence.Hash) { return $false }
    return [string]$probeValue.kind -ceq [string]$ToolEvidence.Report.kind -and
        [string]$probeValue.sceneA.candidateHash -ceq $ToolEvidence.HashA -and
        [string]$probeValue.sceneB.candidateHash -ceq $ToolEvidence.HashB
}

function Assert-TestPostcheckToolEvidence {
    param([string[]]$Arguments, $Run, [string]$Name, $ToolEvidence)
    if ($Run.code -ne 0 -or $Arguments -notcontains '-Postcheck') { return }
    $homeDir = Get-TestArgumentValue -Arguments $Arguments -Name '-DshHome'
    $txnId = Get-TestArgumentValue -Arguments $Arguments -Name '-TxnId'
    if ([string]::IsNullOrWhiteSpace($homeDir) -or [string]::IsNullOrWhiteSpace($txnId)) { return }
    $expectedSuite = if ($null -ne $ToolEvidence) { [string]$ToolEvidence.Report.kind } else { 'tool-ab-v2' }
    $expectedVersion = if ($expectedSuite -ceq 'tool-ab-v2') { 6 } else { 5 }
    $record = Read-TransactionRecord -Path (Join-Path $homeDir "auto-upgrade\tx\$txnId.json")
    $reference = @($record.attestations | Where-Object { [string]$_.scene -eq 'live-candidate' })[-1]
    Assert-Equal $expectedSuite ([string]$reference.suiteId) "NEXT-STAGE: $Name persists $expectedSuite instead of boot-only evidence"
    $document = Get-JsonFile -Path $reference.path
    Assert-Equal $expectedVersion ([int]$document.probeSuite.version) "NEXT-STAGE: $Name uses postcheck suite v$expectedVersion"
}

function Invoke-ToolEvidenceScript {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)]$ToolEvidence,
        [Parameter(Mandatory = $true)][string]$Name
    )
    $scriptPath = $Arguments[0]
    $scriptLeaf = Split-Path -Leaf $scriptPath
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
    $supportsToolProbe = $null -ne $ast.ParamBlock -and
        @($ast.ParamBlock.Parameters.Name.VariablePath.UserPath) -contains 'ToolProbePath'
    if (-not $supportsToolProbe) {
        if ($null -eq $script:ToolEvidenceCapabilityNotices) {
            $script:ToolEvidenceCapabilityNotices = @{}
        }
        if (-not $script:ToolEvidenceCapabilityNotices.ContainsKey($scriptPath)) {
            $script:ToolEvidenceCapabilityNotices[$scriptPath] = $true
            Assert-True $false "NEXT-STAGE: $scriptLeaf accepts -ToolProbePath for pre-change A/B evidence"
        }
        # Keep executing the old workflow so unrelated identity/revert/idempotency assertions
        # still distinguish N1 failures from fixture regressions. The capability assertion above
        # remains red until the production entry point consumes the report.
        $run = Invoke-Script $Arguments
    } else {
        $run = Invoke-Script (@($Arguments) + @('-ToolProbePath', $ToolEvidence.Path))
    }

    if ($scriptLeaf -eq 'Invoke-AutoUpgradeVerify.ps1' -or $scriptLeaf -eq 'Invoke-AutoUpgradeRevert.ps1') {
        $summary = $run.json | ConvertFrom-Json
        $verified = $run.code -eq 0 -or ($run.code -eq 1 -and [string]$summary.phase -eq 'verified')
        if ($verified) {
            $homeDir = Get-TestArgumentValue -Arguments $Arguments -Name '-DshHome'
            if ($scriptLeaf -eq 'Invoke-AutoUpgradeVerify.ps1') {
                $leaf = [System.IO.Path]::GetFileName([string]$summary.reportJson)
                if ([string]::IsNullOrWhiteSpace($leaf)) { return $run }
                $reportPath = Join-Path $homeDir "auto-upgrade\reports\$leaf"
            } else {
                $recordPath = Join-Path $homeDir "auto-upgrade\tx\$([string]$summary.txnId).json"
                $record = Get-JsonFile -Path $recordPath
                $reportPath = [string]$record.reportPath
            }
            if (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { return $run }
            $verification = Get-JsonFile -Path $reportPath
            Assert-True (Test-TestVerificationToolBinding -Report $verification -ToolEvidence $ToolEvidence) `
                "NEXT-STAGE: $Name binds the exact pre-change A/B report during Verify"
        }
    }
    Assert-TestPostcheckToolEvidence -Arguments $Arguments -Run $run -Name $Name -ToolEvidence $ToolEvidence
    return $run
}
