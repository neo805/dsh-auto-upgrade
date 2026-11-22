# R12.3 host identity and postcheck evidence freshness contract tests.
# Run: pwsh -File test/ps/HostIdentity.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$evidenceModulePath = Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$readinessModulePath = Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'

Import-Module $coreModule -Force
Import-Module $evidenceModulePath -Force
Import-Module $transactionModule -Force
Import-Module $readinessModulePath -Force
. (Join-Path $PSScriptRoot 'ToolEvidenceFixture.ps1')

function New-PortableHostFixture {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()][string]$Version
    )

    $homePath = Join-Path $BasePath $Name
    $dependencies = Join-Path $homePath 'dsh-runtimes\dsh-primary-runtime\dependencies'
    $nodeHome = Join-Path $dependencies 'node'
    $nodeModulesRoot = Join-Path $nodeHome 'node_modules'
    $packageRoot = Join-Path $nodeModulesRoot '@deepseek-ai\dsh'
    $packageJson = Join-Path $packageRoot 'package.json'
    $binDir = Join-Path $nodeModulesRoot '.bin'
    $executable = Join-Path $binDir $(if ($IsWindows) { 'dsh.cmd' } else { 'dsh' })
    $node = Join-Path $nodeHome $(if ($IsWindows) { 'node.exe' } else { 'node' })
    $pnpm = Join-Path $dependencies 'pnpm\bin\pnpm.mjs'
    New-Item -ItemType Directory -Force -Path $packageRoot, $binDir, (Split-Path -Parent $pnpm) | Out-Null

    $manifest = [ordered]@{ name = '@deepseek-ai/dsh' }
    if (-not [string]::IsNullOrWhiteSpace($Version)) { $manifest['version'] = $Version }
    Set-Content -LiteralPath $packageJson -Value ($manifest | ConvertTo-Json -Compress) -Encoding utf8
    if ($IsWindows) {
        Set-Content -LiteralPath $executable -Value "@echo off`r`nexit /b 0`r`n" -Encoding ascii
    } else {
        Set-Content -LiteralPath $executable -Value "#!/bin/sh`nexit 0`n" -Encoding utf8
    }
    Set-Content -LiteralPath $node -Value '' -Encoding ascii
    Set-Content -LiteralPath $pnpm -Value '// pnpm placeholder' -Encoding utf8

    return [pscustomobject]@{
        home            = $homePath
        executable      = $executable
        version         = $Version
        source          = 'portable-runtime'
        packageJson     = $packageJson
        packageRoot     = $packageRoot
        nodeModulesRoot = $nodeModulesRoot
        node            = $node
        pnpm            = $pnpm
    }
}

function New-PromotedHostRecord {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$DshHome,
        $ToolEvidence = $null
    )

    $dataDir = Join-Path $DshHome 'auto-upgrade'
    $live = Join-Path $DshHome "profiles\$Name"
    $txnId = "r123-$Name"
    $candidate = Join-Path $dataDir "shadow\$txnId\home\profiles\$Name"
    $journal = Join-Path $dataDir 'journal.jsonl'
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"base","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"candidate","version":"1.1.0"}' -Encoding utf8

    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Name -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-28T09:00:00+08:00' -TxnId $txnId
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $reportPath = Join-Path $dataDir "reports\$Name-verification.json"
    $verification = [ordered]@{
        schemaVersion = 3; txnId = $record.txnId; profile = $record.profile
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
    }
    if ($null -ne $ToolEvidence) {
        $verification['toolProbe'] = $ToolEvidence.Report
        $verification['toolProbeHash'] = $ToolEvidence.Hash
    } else {
        $verification['toolProbe'] = New-TestToolProbeMatrix -Record $record -LivePath $live
    }
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $verification) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal `
        -ReadyToPromote $true -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath) `
        -VerificationLevel 'verified'
    Invoke-Promote -Record $record -JournalPath $journal
    return $record
}

function Write-HostAttestation {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$HostDescriptor,
        [Parameter(Mandatory = $true)][string]$Now,
        [string]$AttemptId = 'pc-host-fixture',
        $ToolEvidence = $null
    )

    $gate = [pscustomobject]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
        note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
        durationMs = 1; error = $null; stdoutTail = $null; stderrTail = $null
        hostExecutable = [string]$HostDescriptor.executable
    }
    if ($null -ne $ToolEvidence) {
        $gate | Add-Member -NotePropertyName hostProbe -NotePropertyValue ([ordered]@{
            schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
            endpoint = 'http://127.0.0.1:1/rpc'; durationMs = 1; entryCount = 0; activeCount = 0
            entries = @(); error = $null
        })
        return Write-AutoUpgradePostcheckAttestation -Record $Record -DshHome $DshHome `
            -Gate $gate -HostDescriptor $HostDescriptor -AttemptId $AttemptId -Now $Now `
            -RequireHostProbe -RequireToolProbe -ToolProbe $ToolEvidence.Report
    }
    return Write-AutoUpgradePostcheckAttestation -Record $Record -DshHome $DshHome `
        -Gate $gate -HostDescriptor $HostDescriptor -AttemptId $AttemptId -Now $Now
}

function New-AttestedHostScenario {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$HostDescriptor,
        [bool]$WithToolEvidence = $true
    )

    $toolEvidence = $null
    if ($WithToolEvidence) {
        $live = Join-Path $DshHome "profiles\$Name"
        $candidate = Join-Path $DshHome "auto-upgrade\shadow\r123-$Name\home\profiles\$Name"
        New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"base","version":"1.0.0"}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"candidate","version":"1.1.0"}' -Encoding utf8
        # This fixture is a profile-shaped transaction with no target descriptor, so the
        # production rule requires the legacy tool-ab-v1 suite; a v2 probe here would make
        # Commit demand v1 while the attestation reports v2. Plugin/core shapes are covered
        # by the N10 evidence suites.
        $toolEvidence = New-TestToolAbEvidence -DshHome $DshHome -LivePath $live -CandidatePath $candidate `
            -Name "host-$Name" -HostIdentity ([string]$HostDescriptor.executable) -LegacyV1
    }
    $record = New-PromotedHostRecord -Name $Name -DshHome $DshHome -ToolEvidence $toolEvidence
    $reference = Write-HostAttestation -Record $record -DshHome $DshHome `
        -HostDescriptor $HostDescriptor -Now '2026-10-28T10:00:00+08:00' -ToolEvidence $toolEvidence
    $journal = Join-Path (Join-Path $DshHome 'auto-upgrade') 'journal.jsonl'
    $record = Add-AutoUpgradeAttestationReference -Record $record -Reference $reference -JournalPath $journal
    return [pscustomobject]@{ Record = $record; Reference = $reference }
}

function Save-HostRecord {
    param([Parameter(Mandatory = $true)]$Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Update-HostAttestationDocument {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)]$Reference,
        [Parameter(Mandatory = $true)]$Document
    )

    Write-TextAtomic -Path $Reference.path -Text ((ConvertTo-CanonicalJson -Value $Document) + "`n")
    $updated = [ordered]@{}
    foreach ($key in $Reference.Keys) { $updated[$key] = $Reference[$key] }
    $updated['sha256'] = Get-FileHashHex -Path $Reference.path
    $Record.attestations = @($updated)
    Save-HostRecord -Record $Record
    return $Record
}

function Update-HostRawAndAttestation {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)]$Reference,
        [Parameter(Mandatory = $true)]$Document,
        [Parameter(Mandatory = $true)]$RawDocument
    )

    Write-TextAtomic -Path $Document.rawEvidencePath -Text ((ConvertTo-CanonicalJson -Value $RawDocument) + "`n")
    $Document['rawEvidenceHash'] = Get-FileHashHex -Path $Document.rawEvidencePath
    return Update-HostAttestationDocument -Record $Record -Reference $Reference -Document $Document
}

function Copy-HostDescriptor {
    param(
        [Parameter(Mandatory = $true)]$Descriptor,
        [Parameter(Mandatory = $true)][hashtable]$Overrides
    )

    $copy = [ordered]@{}
    foreach ($property in $Descriptor.PSObject.Properties) { $copy[$property.Name] = $property.Value }
    foreach ($entry in $Overrides.GetEnumerator()) { $copy[$entry.Key] = $entry.Value }
    return $copy
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-host-identity-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    $resolverCommand = Get-Command Resolve-AutoUpgradeHostDescriptor -CommandType Function -ErrorAction SilentlyContinue
    $writerCommand = Get-Command Write-AutoUpgradePostcheckAttestation -CommandType Function -ErrorAction Stop
    $validatorCommand = Get-Command Test-AutoUpgradePostcheckEvidence -CommandType Function -ErrorAction Stop

    Assert-True ($null -ne $resolverCommand) '功能缺失: Resolve-AutoUpgradeHostDescriptor 公共函数不存在'
    foreach ($parameterName in @('DshHome', 'DshCommand', 'PnpmCommand')) {
        Assert-True ($null -ne $resolverCommand -and $resolverCommand.Parameters.ContainsKey($parameterName)) `
            "功能缺失: Resolve-AutoUpgradeHostDescriptor 缺少 -$parameterName 参数"
    }
    Assert-True $writerCommand.Parameters.ContainsKey('HostDescriptor') `
        '功能缺失: Write-AutoUpgradePostcheckAttestation 缺少 -HostDescriptor 参数'
    Assert-True $validatorCommand.Parameters.ContainsKey('HostDescriptor') `
        '功能缺失: Test-AutoUpgradePostcheckEvidence 缺少 -HostDescriptor 参数'

    $suiteVersion = & (Get-Module AutoUpgrade.Evidence) { $script:PostcheckSuiteVersion }
    Assert-Equal 4 $suiteVersion 'evidence-suite: T3 postcheck suite 必须升级为 v4'

    $resolverReady = $null -ne $resolverCommand
    foreach ($parameterName in @('DshHome', 'DshCommand', 'PnpmCommand')) {
        $resolverReady = $resolverReady -and $resolverCommand.Parameters.ContainsKey($parameterName)
    }
    $evidenceReady = $resolverReady -and $writerCommand.Parameters.ContainsKey('HostDescriptor') -and
        $validatorCommand.Parameters.ContainsKey('HostDescriptor')

    $hostA = New-PortableHostFixture -BasePath $tmp -Name 'host-a' -Version '12.3.1'
    $hostB = New-PortableHostFixture -BasePath $tmp -Name 'host-b' -Version '12.3.2'

    if ($resolverReady) {
        # Home A is valid ambient context, but an explicit executable belonging to B must select only B.
        $descriptorA = Resolve-AutoUpgradeHostDescriptor -DshHome $hostA.home -DshCommand $hostA.executable
        $descriptorB = Resolve-AutoUpgradeHostDescriptor -DshHome $hostA.home -DshCommand $hostB.executable
        Assert-Equal $hostB.executable ([string]$descriptorB.executable) 'host-descriptor: explicit B executable wins over home A'
        Assert-Equal $hostB.version ([string]$descriptorB.version) 'host-descriptor: version comes from B package.json'
        Assert-Equal $hostB.source ([string]$descriptorB.source) 'host-descriptor: source describes B portable installation'
        Assert-Equal $hostB.packageJson ([string]$descriptorB.packageJson) 'host-descriptor: packageJson belongs to B'
        Assert-Equal $hostB.packageRoot ([string]$descriptorB.packageRoot) 'host-descriptor: packageRoot belongs to B'
        Assert-Equal $hostB.nodeModulesRoot ([string]$descriptorB.nodeModulesRoot) 'host-descriptor: nodeModulesRoot belongs to B'
        Assert-Equal $hostB.node ([string]$descriptorB.node) 'host-descriptor: node is not borrowed from A'
        Assert-Equal $hostB.pnpm ([string]$descriptorB.pnpm) 'host-descriptor: pnpm is not borrowed from A'

        # A valid home A must never rescue an explicit command whose own package version is absent.
        $broken = New-PortableHostFixture -BasePath $tmp -Name 'host-broken' -Version $null
        $brokenDescriptor = $null
        $brokenError = $null
        try {
            $brokenDescriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $hostA.home -DshCommand $broken.executable
        } catch {
            $brokenError = $_.Exception.Message
        }
        Assert-True ($null -ne $brokenError) 'host-descriptor: explicit host without an owning version fails closed'
        Assert-Equal $null $brokenDescriptor 'host-descriptor: failed explicit resolution never falls back to ambient A'
    }

    # An explicit host that cannot be resolved must fail before Scan/Verify publish any
    # business artifact. Ambient resolution is only a fallback when no command was supplied.
    $boundaryHome = Join-Path $tmp 'explicit-host-boundary'
    $boundaryLive = Join-Path $boundaryHome 'profiles\demo'
    $boundaryCandidate = Join-Path $tmp 'explicit-host-candidate'
    New-Item -ItemType Directory -Force -Path $boundaryLive, (Join-Path $boundaryCandidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $boundaryLive 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $boundaryLive 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $boundaryCandidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $boundaryCandidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8
    $missingExplicit = Join-Path $tmp 'missing-explicit-dsh.cmd'

    $scanBoundary = Invoke-Script @($scanScript, '-DshHome', $boundaryHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $missingExplicit)
    $scanBoundaryJson = $null
    try { $scanBoundaryJson = $scanBoundary.json | ConvertFrom-Json } catch { }
    Assert-True ($scanBoundary.code -ne 0) 'explicit-host/scan: missing explicit command is a failure'
    Assert-Equal $false ([bool]$scanBoundaryJson.ok) 'explicit-host/scan: result is not ok'
    Assert-Equal 'host-descriptor-invalid' ([string]$scanBoundaryJson.status) 'explicit-host/scan: structured host status is returned'
    Assert-Equal 'HOST_BINDING_INVALID' ([string]$scanBoundaryJson.reasonCode) 'explicit-host/scan: reason code is stable'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $boundaryHome 'auto-upgrade\reports'))) `
        'explicit-host/scan: no report is published for an unresolvable explicit host'

    $verifyBoundary = Invoke-Script @($verifyScript, '-DshHome', $boundaryHome, '-Profile', 'demo', '-Plugin', 'demo-plugin', `
            '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $boundaryCandidate, '-NoBoot', '-DshCommand', $missingExplicit)
    $verifyBoundaryJson = $null
    try { $verifyBoundaryJson = $verifyBoundary.json | ConvertFrom-Json } catch { }
    Assert-True ($verifyBoundary.code -ne 0) 'explicit-host/verify: missing explicit command is a failure'
    Assert-Equal $false ([bool]$verifyBoundaryJson.ok) 'explicit-host/verify: result is not ok'
    Assert-Equal 'host-descriptor-invalid' ([string]$verifyBoundaryJson.status) 'explicit-host/verify: structured host status is returned'
    Assert-Equal 'HOST_BINDING_INVALID' ([string]$verifyBoundaryJson.reasonCode) 'explicit-host/verify: reason code is stable'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $boundaryHome 'auto-upgrade\tx') -File -Filter '*.json' -ErrorAction SilentlyContinue).Count `
        'explicit-host/verify: no transaction is created for an unresolvable explicit host'

    if ($evidenceReady) {
        # Same executable, installation and ownership remain a valid passing attestation.
        # Each scenario owns a separate data home so one promoted case cannot become the
        # "multiple non-terminal transactions" owner of another case.
        $normalHome = Join-Path $tmp 'normal-home'
        $normal = New-AttestedHostScenario -Name 'normal' -DshHome $normalHome -HostDescriptor $descriptorA
        $normalDocument = Get-JsonFile -Path $normal.Reference.path
        Assert-Equal 5 ([int]$normalDocument.probeSuite.version) 'NEXT-STAGE: positive host identity fixture emits suite v5'
        Assert-Equal $hostA.packageRoot ([string]$normalDocument.hostDescriptor.packageRoot) `
            'evidence-normal: complete descriptor packageRoot is persisted'
        $normalHealth = Test-AutoUpgradePostcheckEvidence -Record $normal.Record -HostDescriptor $descriptorA
        Assert-True $normalHealth.ok "evidence-normal: same-installation evidence passes: $($normalHealth.problems -join '; ')"
        $missingAttemptGate = [pscustomobject]@{
            gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
            note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
            durationMs = 1; error = $null; stdoutTail = $null; stderrTail = $null
            hostExecutable = [string]$descriptorA.executable
        }
        $missingAttemptError = $null
        try {
            $null = Write-AutoUpgradePostcheckAttestation -Record $normal.Record -DshHome $normalHome `
                -Gate $missingAttemptGate -HostDescriptor $descriptorA -Now '2026-10-28T10:00:09+08:00'
        } catch {
            $missingAttemptError = $_.Exception.Message
        }
        Assert-Match ([string]$missingAttemptError) 'attemptId|attempt' `
            'evidence-normal: writer refuses v3 candidate evidence without an attempt binding'
        $normalReady = Get-AutoUpgradeReadiness -Action COMMIT -DshHome $normalHome -Record $normal.Record `
            -HostDescriptor $descriptorA -ApplyAuthorized $true
        Assert-Equal 'ready' ([string]$normalReady.decision) `
            "evidence-normal: readiness accepts the attested host (reason $([string]$normalReady.reasonCode), missing $(@($normalReady.missingEvidence) -join ','))"
        $foreignReady = Get-AutoUpgradeReadiness -Action COMMIT -DshHome $normalHome -Record $normal.Record `
            -HostDescriptor $descriptorB -ApplyAuthorized $true
        Assert-True ([string]$foreignReady.decision -ne 'ready') 'evidence-normal: readiness rejects a different current host'
        Assert-True ([string]$foreignReady.reasonCode -in @('POSTCHECK_REQUIRED', 'HOST_BINDING_INVALID')) `
            'evidence-normal: host mismatch returns a stable refresh/host reason'
        $normalCommit = Invoke-Script @($switchScript, '-DshHome', $normalHome, '-TxnId', $normal.Record.txnId, `
                '-Commit', '-DshCommand', $hostA.executable)
        Assert-Equal 0 $normalCommit.code 'evidence-normal: same-installation evidence permits Commit'
        Assert-Equal 'committed' (Read-TransactionRecord -Path $normal.Record.recordPath).phase `
            'evidence-normal: valid Commit reaches committed'

        $bootOnlyHome = Join-Path $tmp 'boot-only-home'
        $bootOnly = New-AttestedHostScenario -Name 'boot-only' -DshHome $bootOnlyHome `
            -HostDescriptor $descriptorA -WithToolEvidence $false
        $bootOnlyCommit = Invoke-Script @($switchScript, '-DshHome', $bootOnlyHome, '-TxnId', $bootOnly.Record.txnId, `
                '-Commit', '-DshCommand', $hostA.executable)
        Assert-Equal 2 $bootOnlyCommit.code 'NEXT-STAGE: boot-only attestation cannot authorize Commit'
        Assert-Equal 'promoted' (Read-TransactionRecord -Path $bootOnly.Record.recordPath).phase `
            'NEXT-STAGE: refused boot-only Commit leaves the transaction recoverable'

        # Re-hash both documents so this is a semantic host-mixing test, not a file-hash test.
        $mixedHome = Join-Path $tmp 'mixed-home'
        $mixed = New-AttestedHostScenario -Name 'mixed' -DshHome $mixedHome -HostDescriptor $descriptorA
        $mixedDocument = Get-JsonFile -Path $mixed.Reference.path
        $mixedRaw = Get-JsonFile -Path $mixedDocument.rawEvidencePath
        foreach ($document in @($mixedDocument, $mixedRaw)) {
            $document['hostDescriptor']['version'] = $hostB.version
            $document['hostDescriptor']['source'] = $hostB.source
        }
        $mixed.Record = Update-HostRawAndAttestation -Record $mixed.Record -Reference $mixed.Reference `
            -Document $mixedDocument -RawDocument $mixedRaw
        $mixedHealth = Test-AutoUpgradePostcheckEvidence -Record $mixed.Record -HostDescriptor $descriptorA
        Assert-True (-not $mixedHealth.ok) 'evidence-host-mix: host-A executable plus host-B version/source is invalid'
        Assert-Match ($mixedHealth.problems -join ';') 'host|planHash|source|version' `
            'evidence-host-mix: host binding problem is named'
        $mixedCommit = Invoke-Script @($switchScript, '-DshHome', $mixedHome, '-TxnId', $mixed.Record.txnId, `
                '-Commit', '-DshCommand', $hostA.executable)
        Assert-Equal 2 $mixedCommit.code 'evidence-host-mix: mixed-host evidence blocks Commit'
        Assert-Equal 'promoted' (Read-TransactionRecord -Path $mixed.Record.recordPath).phase `
            'evidence-host-mix: refused Commit leaves transaction promoted'

        # Source is part of raw/main identity equality even when executable/version still agree.
        $rawSourceHome = Join-Path $tmp 'rawsource-home'
        $rawSource = New-AttestedHostScenario -Name 'rawsource' -DshHome $rawSourceHome -HostDescriptor $descriptorA
        $rawSourceDocument = Get-JsonFile -Path $rawSource.Reference.path
        $rawSourceRaw = Get-JsonFile -Path $rawSourceDocument.rawEvidencePath
        $rawSourceRaw['hostDescriptor']['source'] = 'raw-main-source-mismatch'
        $rawSource.Record = Update-HostRawAndAttestation -Record $rawSource.Record -Reference $rawSource.Reference `
            -Document $rawSourceDocument -RawDocument $rawSourceRaw
        $rawSourceHealth = Test-AutoUpgradePostcheckEvidence -Record $rawSource.Record -HostDescriptor $descriptorA
        Assert-True (-not $rawSourceHealth.ok) 'evidence-raw-source: raw/main source disagreement is invalid'
        Assert-Match ($rawSourceHealth.problems -join ';') 'raw.*source|source.*raw|hostDescriptor\.source' `
            'evidence-raw-source: source mismatch is named'

        # A fresh validator and the real Commit entry point must both reject a different current host.
        $foreignHome = Join-Path $tmp 'foreign-home'
        $foreign = New-AttestedHostScenario -Name 'foreign' -DshHome $foreignHome -HostDescriptor $descriptorA
        $foreignHealth = Test-AutoUpgradePostcheckEvidence -Record $foreign.Record -HostDescriptor $descriptorB
        Assert-True (-not $foreignHealth.ok) 'evidence-current-host: attested A does not match current B'
        Assert-Match ($foreignHealth.problems -join ';') 'host|executable|version|source|packageRoot' `
            'evidence-current-host: current host mismatch is named'
        $foreignCommit = Invoke-Script @($switchScript, '-DshHome', $foreignHome, '-TxnId', $foreign.Record.txnId, `
                '-Commit', '-DshCommand', $hostB.executable)
        Assert-Equal 2 $foreignCommit.code 'evidence-current-host: different current host refuses Commit eligibility'
        Assert-Equal 'promoted' (Read-TransactionRecord -Path $foreign.Record.recordPath).phase `
            'evidence-current-host: foreign-host refusal leaves transaction promoted'

        # Keep exe and live ownership fixed: each newly bound field must independently affect planHash.
        $planHome = Join-Path $tmp 'plan-home'
        $plan = New-AttestedHostScenario -Name 'plan' -DshHome $planHome -HostDescriptor $descriptorA -WithToolEvidence $false
        $planDocument = Get-JsonFile -Path $plan.Reference.path
        $baselinePlanHash = [string]$planDocument.probeSuite.planHash
        Assert-Equal 3 ([int]$planDocument.probeSuite.version) 'evidence-plan: plan uses suite v3'

        $versionDescriptor = Copy-HostDescriptor -Descriptor $descriptorA -Overrides @{ version = '99.0.0' }
        $versionReference = Write-HostAttestation -Record $plan.Record -DshHome $planHome `
            -HostDescriptor $versionDescriptor -Now '2026-10-28T10:00:01+08:00'
        $versionPlanHash = [string](Get-JsonFile -Path $versionReference.path).probeSuite.planHash
        Assert-True ($versionPlanHash -cne $baselinePlanHash) 'evidence-plan: version changes planHash with exe/ownership fixed'

        $sourceDescriptor = Copy-HostDescriptor -Descriptor $descriptorA -Overrides @{ source = 'changed-source' }
        $sourceReference = Write-HostAttestation -Record $plan.Record -DshHome $planHome `
            -HostDescriptor $sourceDescriptor -Now '2026-10-28T10:00:02+08:00'
        $sourcePlanHash = [string](Get-JsonFile -Path $sourceReference.path).probeSuite.planHash
        Assert-True ($sourcePlanHash -cne $baselinePlanHash) 'evidence-plan: source changes planHash with exe/ownership fixed'

        $rootDescriptor = Copy-HostDescriptor -Descriptor $descriptorA -Overrides @{ packageRoot = $hostB.packageRoot }
        $rootReference = Write-HostAttestation -Record $plan.Record -DshHome $planHome `
            -HostDescriptor $rootDescriptor -Now '2026-10-28T10:00:03+08:00'
        $rootPlanHash = [string](Get-JsonFile -Path $rootReference.path).probeSuite.planHash
        Assert-True ($rootPlanHash -cne $baselinePlanHash) 'evidence-plan: packageRoot changes planHash with exe/ownership fixed'
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL host-identity: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS host-identity: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
