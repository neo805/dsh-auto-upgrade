# Normal Web-host lifecycle closure using only a controlled local HTTP fixture.
# No real dsh executable, real upgrade, Desktop path or ambient production profile is used.
# Run: pwsh -File test/ps/WebHostLifecycle.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.LiveActivation.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.WebHostAdapter.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.HostProbe.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force -ErrorAction Stop
$cliPath = Join-Path $root 'scripts\Invoke-AutoUpgradeSupervisor.ps1'
$fakeHostPath = Join-Path $PSScriptRoot 'FakeWebHost.ps1'
$pwshPath = (Get-Command pwsh).Source

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-web-lifecycle-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$webToken = 'controlled-web-token-DO-NOT-LEAK'
# Deliberately not "web": a real host on this machine may be serving the production
# "web" profile, and such a host must stay foreign/untouchable rather than be
# mistaken for this test's fixture. Using a dedicated name keeps the suite hermetic.
$liftProfile = 'webhost-lc'
$webConfig = @'
- id: alpha-entry
  name: alpha-plugin
  loader: local
'@

function New-WebFixtureHome {
    param([Parameter(Mandatory = $true)][string]$Name, [bool]$FailProbe = $false, [bool]$StderrOnly = $false, [string]$StopAttemptFile)
    $fixtureHome = Join-Path $tmp $Name
    $profilePath = Join-Path $fixtureHome "profiles\$liftProfile"
    New-Item -ItemType Directory -Force -Path $profilePath | Out-Null
    Set-Content -LiteralPath (Join-Path $profilePath 'package.json') -Value '{"dsh":{"profile":{"bundles":["alpha-plugin"]}}}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $profilePath 'cordis.patch.yml') -Value '# original user patch' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $fixtureHome 'config.yml') -Value $webConfig -Encoding UTF8
    $control = @{
        token = $webToken
        failProbe = $FailProbe
        stderrOnly = $StderrOnly
        stopAttemptFile = $StopAttemptFile
        entries = @(@{ entryId = 'alpha-entry'; moduleName = 'alpha-plugin'; enabled = $true; fiberPhase = 'active' })
    }
    Set-Content -LiteralPath (Join-Path $fixtureHome 'fake-host-control.json') -Value ($control | ConvertTo-Json -Depth 8) -Encoding UTF8
    return [pscustomobject]@{ home = $fixtureHome; profilePath = $profilePath; configPath = (Join-Path $fixtureHome 'config.yml') }
}

function New-FakeCore {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Version, [Parameter(Mandatory = $true)][string]$ConfigPath, [Parameter(Mandatory = $true)][string]$fixtureHome)
    $bin = Join-Path $Path 'bin'
    New-Item -ItemType Directory -Force -Path $bin, (Join-Path $Path 'lib'), (Join-Path $Path 'node_modules') | Out-Null
    $manifest = [ordered]@{
        name = '@deepseek-ai/dsh'; version = $Version; bin = @{ dsh = 'bin.js' }
        engines = @{ node = '>=22.0.0 <25.0.0-0' }
    }
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Value ($manifest | ConvertTo-Json -Depth 5 -Compress) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $Path 'lib\index.js') -Value '// controlled core fixture' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $Path 'bin.js') -Value '// controlled dsh fixture' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $Path 'node_modules\.package-lock.json') -Value '{"lockfileVersion":3}' -Encoding UTF8
    $command = Join-Path $bin 'dsh.cmd'
    $lines = @(
        '@echo off',
        "set FAKE_CORE_VERSION=$Version",
        "echo $Version %* >> `"$fixtureHome\fake-host-invocations.log`"",
        'echo %* | findstr /C:"--dump-config" >nul',
        'if not errorlevel 1 (',
        "  type `"$ConfigPath`"",
        '  exit /b 0',
        ')',
        "`"$pwshPath`" -NoProfile -File `"$fakeHostPath`""
    )
    Set-Content -LiteralPath $command -Value ($lines -join "`r`n") -Encoding ASCII
    return $command
}

function New-WebHostDescriptor {
    param($Record, [string]$Version, [string]$Executable)
    $live = [string]$Record.livePath
    return [ordered]@{
        executable = $Executable
        version = $Version
        source = 'explicit-command'
        packageJson = Join-Path $live 'package.json'
        packageRoot = $live
        nodeModulesRoot = Split-Path -Parent (Split-Path -Parent $live)
        node = ''
        pnpm = ''
    }
}

function New-VerifiedWebTransaction {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$fixtureHome,
        [Parameter(Mandatory = $true)][string]$LiveCore,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$BaseVersion = '1.0.0-base',
        [string]$CandidateVersion = '2.0.0-candidate'
    )
    $dataDir = Join-Path $fixtureHome 'auto-upgrade-transaction'
    $candidateCore = Join-Path $dataDir "shadow\$Name\core\packageRoot"
    $liveCommand = New-FakeCore -Path $LiveCore -Version $BaseVersion -ConfigPath $ConfigPath -FixtureHome $fixtureHome
    $null = New-FakeCore -Path $candidateCore -Version $CandidateVersion -ConfigPath $ConfigPath -FixtureHome $fixtureHome
    $journal = Join-Path $dataDir 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $liftProfile -LivePath $LiveCore -CandidatePath $candidateCore `
        -Now '2026-11-15T00:00:00Z' -TxnId $Name -TargetKind 'core' -TargetPackageRoot $LiveCore
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $baseDescriptor = New-WebHostDescriptor -Record $record -Version $BaseVersion -Executable $liveCommand
    $promotionDescriptor = New-WebHostDescriptor -Record $record -Version $CandidateVersion -Executable $liveCommand
    $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $record
    $safeBase = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $baseDescriptor) `
        -DshHome (Split-Path -Parent $dataRoot)
    $baseIdentityDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeBase
    $safePromotion = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $promotionDescriptor) `
        -DshHome (Split-Path -Parent $dataRoot)
    $promotionIdentityDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safePromotion
    $baseContentFingerprint = [string](Get-ProfileContentFingerprint -ProfilePath $LiveCore).hash
    $sceneA = [ordered]@{ hostIdentity = $baseIdentityDigest; candidateHash = $baseContentFingerprint }
    $sceneB = [ordered]@{ hostIdentity = $promotionIdentityDigest; candidateHash = [string]$record.candidateContentFingerprint }
    $report = [ordered]@{
        schemaVersion = 3; txnId = $Name; profile = $liftProfile
        targetKind = 'core'; targetPackageRoot = $LiveCore
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        hostIdentity = $safeBase
        hostIdentityDigest = $baseIdentityDigest
        toolProbe = [ordered]@{
            schemaVersion = 2; kind = 'tool-ab-v2'; suiteVersion = 6; completed = $true
            sceneA = $sceneA; sceneB = $sceneB
            summary = [ordered]@{ total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0; preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0 }
            probes = @([ordered]@{
                id = 'controlled'; tool = 'markitdown'; classification = 'pass'; veto = $false
                warningReasons = @(); fixture = 'safe.txt'; durationMsA = 1; durationMsB = 1
                sceneA = $sceneA; sceneB = $sceneB
                arguments = [ordered]@{ fixture = 'safe.txt'; mode = 'original' }
                outcomes = [ordered]@{
                    A = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
                    B = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
                }
            })
        }
    }
    $report['toolProbeHash'] = Get-ShortHash -Text (ConvertTo-CanonicalJson -Value $report.toolProbe) -Length 64
    $reportPath = Join-Path $dataDir "reports\$Name-verification.json"
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    $record = Complete-AutoUpgradeVerification -Record $record -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath) -VerificationLevel 'verified' `
        -HostDescriptor $baseDescriptor -PromotionHostDescriptor $promotionDescriptor
    # Begin with a real promoted transaction. Its journal binds livePath, the original
    # candidatePath and quarantinePath; rollback never guesses a "previous" directory.
    Invoke-Promote -Record $record -JournalPath $journal -HostDescriptor $baseDescriptor
    $record = Read-TransactionRecord -Path ([string]$record.recordPath)
    $gate = [ordered]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0; note = $null
        url = 'http://127.0.0.1:1'; status = 200; marker = $true; durationMs = 1; error = $null
        hostExecutable = $liveCommand
        hostProbe = [ordered]@{
            schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'; endpoint = 'http://127.0.0.1:1'
            durationMs = 1; entryCount = 1; activeCount = 1; error = $null
            entries = @([ordered]@{ entryId = 'alpha-entry'; moduleName = 'alpha-plugin'; enabled = $true; fiberPhase = 'active' })
        }
    }
    $postcheck = Write-AutoUpgradePostcheckAttestation -Record $record -DshHome $fixtureHome -Gate $gate `
        -HostDescriptor $promotionDescriptor -AttemptId "$Name-postcheck" -Now '2026-11-15T00:10:00Z' `
        -RequireToolProbe -ToolProbe $report.toolProbe
    $record = Add-AutoUpgradeAttestationReference -Record $record -Reference $postcheck -JournalPath $journal
    return [pscustomobject]@{
        Name = $Name; Home = $fixtureHome; DataDir = $dataDir; Journal = $journal
        Record = $record; RecordPath = [string]$record.recordPath
        LiveCore = $LiveCore; LiveCommand = $liveCommand
        CandidateVersion = $CandidateVersion; BaseVersion = $BaseVersion
        CandidatePath = [string]$record.candidatePath; BaseQuarantinePath = [string]$record.quarantinePath
    }
}

function Read-FakeStarts {
    param([string]$fixtureHome)
    $path = Join-Path $fixtureHome 'fake-host-starts.jsonl'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @(Get-Content -LiteralPath $path | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Wait-WebJob {
    param([string]$JobPath, [int]$TimeoutSeconds = 45)
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([datetime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $JobPath) {
            try {
                $job = Get-Content -LiteralPath $JobPath -Raw | ConvertFrom-Json
                if ([bool]$job.terminal) { return $job }
            } catch { }
        }
        Start-Sleep -Milliseconds 200
    }
    if (Test-Path -LiteralPath $JobPath) { return (Get-Content -LiteralPath $JobPath -Raw | ConvertFrom-Json) }
    return $null
}

function Invoke-ControlledCandidateJob {
    param([string]$Name, $Transaction, [string]$ProfilePath)
    $queue = Join-Path $tmp "$Name-queue"
    $txn = [string]$Transaction.Record.txnId
    # The only core source of truth is the verified/promoted transaction record.
    # No FixtureProfile or CandidatePackageRoot bypass and no random previous-core path.
    $launch = Invoke-Script -Arguments @($cliPath, '-QueueRoot', $queue, '-TxnId', $txn, '-Profile', $liftProfile,
        '-TransactionRecordPath', $Transaction.RecordPath, '-ProfilePath', $ProfilePath,
        '-DshCommand', $Transaction.LiveCommand, '-Kind', 'live', '-TimeoutSeconds', '10', '-Start', '-Confirm')
    Assert-Equal 0 $launch.code "candidate $Name`: controlled supervisor accepts verified transaction input"
    $job = Wait-WebJob -JobPath (Join-Path $queue "queue\$txn\job.json")
    Assert-True ($null -ne $job) "candidate $Name`: durable job exists for transaction $txn"
    return $job
}

try {
    # Candidate selection starts from a real verified/promoted Transaction. The
    # controlled core that answers RPC must be the candidate bound by that journal.
    $candidateFixture = New-WebFixtureHome -Name 'candidate-home'
    $currentCore = Join-Path $tmp 'current-core-success'
    $candidateTransaction = New-VerifiedWebTransaction -Name 'CANDIDATE' -FixtureHome $candidateFixture.home -LiveCore $currentCore `
        -ConfigPath $candidateFixture.configPath -BaseVersion '1.0.0-old' -CandidateVersion '2.0.0-candidate'
    $candidateJob = Invoke-ControlledCandidateJob -Name 'CANDIDATE' -Transaction $candidateTransaction -ProfilePath $candidateFixture.profilePath
    if ($null -ne $candidateJob) {
        Assert-Equal 'committed' $candidateJob.state "candidate: healthy controlled activation is committed: $($candidateJob | ConvertTo-Json -Compress -Depth 12)"
    }
    $candidateStarts = @(Read-FakeStarts -FixtureHome $candidateFixture.home)
    Assert-True ($candidateStarts.Count -gt 0) 'candidate: controlled host actually started'
    Assert-True (@($candidateStarts | Where-Object { $_.version -eq '2.0.0-candidate' }).Count -gt 0) `
        'candidate: the transaction candidate, not an ambient/fixture core, serves the probe'
    $activeVersion = (Get-Content -LiteralPath (Join-Path $currentCore 'package.json') -Raw | ConvertFrom-Json).version
    Assert-Equal '2.0.0-candidate' $activeVersion 'candidate: active core package version is the candidate after commit'

    # Baseline failure starts from another real promoted transaction. Its journal's
    # quarantinePath is the only base source; no unreferenced previous-core directory
    # exists and production cannot guess a rollback path.
    $rollbackFixture = New-WebFixtureHome -Name 'rollback-home' -FailProbe $true
    $rollbackCurrent = Join-Path $tmp 'current-core-rollback'
    $rollbackTransaction = New-VerifiedWebTransaction -Name 'ROLLBACK' -FixtureHome $rollbackFixture.home -LiveCore $rollbackCurrent `
        -ConfigPath $rollbackFixture.configPath -BaseVersion '1.0.0-previous' -CandidateVersion '2.0.0-candidate'
    Assert-Equal '1.0.0-previous' ([string](Get-Content -LiteralPath (Join-Path $rollbackTransaction.BaseQuarantinePath 'package.json') -Raw | ConvertFrom-Json).version) `
        'rollback: verified transaction journal binds the base bytes in quarantinePath'
    $rollbackJob = Invoke-ControlledCandidateJob -Name 'ROLLBACK' -Transaction $rollbackTransaction -ProfilePath $rollbackFixture.profilePath
    if ($null -ne $rollbackJob) {
        # N9.1: a baseline whose post-rollback probe still fails must never be reported
        # as a successful rollback. The bytes may be restored, but the terminal state
        # requires attention (or the more specific rollback-failed).
        Assert-True (@('rollback-failed', 'attention') -contains [string]$rollbackJob.state) `
            "rollback: failed baseline probe is not a successful rollback (state=$($rollbackJob.state))"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$rollbackJob.error)) `
            'rollback: failed baseline probe retains an operator-facing error'
    }
    $rollbackVersion = (Get-Content -LiteralPath (Join-Path $rollbackCurrent 'package.json') -Raw | ConvertFrom-Json).version
    Assert-Equal '1.0.0-previous' $rollbackVersion 'rollback: journal-bound base core is restored, not only cordis.patch.yml'

    # A terminal committed result must leave the rollout-owned final normal host alive.
    # Independently attach RPC and compare the target enabled set with the committed set.
    $finalFixture = New-WebFixtureHome -Name 'final-home'
    $finalCore = Join-Path $tmp 'final-core'
    $finalCommand = New-FakeCore -Path $finalCore -Version '2.0.0-final' -ConfigPath $finalFixture.configPath -FixtureHome $finalFixture.home
    $finalAdapter = New-AutoUpgradeWebHostAdapter -DshCommand $finalCommand -DshHome $finalFixture.home -Profile $liftProfile `
        -ProfilePath $finalFixture.profilePath -ConfigText $webConfig -Bundles @('alpha-plugin') -TimeoutSeconds 10
    $finalResult = Invoke-AutoUpgradeLiveStagedActivation -ConfigText $webConfig -Bundles @('alpha-plugin') -BatchSize 1 `
        -CommitEnabledSet $finalAdapter.CommitEnabledSet -StopHost $finalAdapter.StopHost -StartHost $finalAdapter.StartHost `
        -ProbeHost $finalAdapter.ProbeHost -RollbackCore $finalAdapter.RollbackCore -DetectConcurrentHost $finalAdapter.DetectConcurrentHost
    Assert-Equal 'committed' $finalResult.terminal 'final host: controlled activation reaches committed'
    $finalStarts = @(Read-FakeStarts -FixtureHome $finalFixture.home)
    Assert-True ($finalStarts.Count -gt 0) 'final host: at least one owned process started'
    if ($finalStarts.Count -gt 0) {
        $finalProcess = $finalStarts[-1]
        $alive = $null -ne (Get-Process -Id ([int]$finalProcess.pid) -ErrorAction SilentlyContinue)
        Assert-True $alive 'final host: rollout-owned process remains alive after terminal commit'
        $finalUrl = "http://127.0.0.1:$([int]$finalProcess.port)/?token=$webToken"
        $rpc = Invoke-AutoUpgradeHostRpcProbe -Url $finalUrl -TimeoutSeconds 3
        Assert-True ([bool]$rpc.ok) 'final host: independent RPC succeeds against the surviving final PID/port'
        if ([bool]$rpc.ok) {
            $observed = @($rpc.entries | Where-Object { $_.moduleName -eq 'alpha-plugin' -and [bool]$_.enabled -and $_.fiberPhase -eq 'active' } | ForEach-Object { $_.moduleName } | Sort-Object -Unique)
            Assert-Equal 'alpha-plugin' ($observed -join ',') 'final host: RPC active target set exactly matches committed enabled set'
            Assert-Equal 'alpha-plugin' (@($finalResult.committedEnabledBundles) -join ',') 'final host: durable committed set is alpha only'
        }
    }

    # StartHost's returned/persistable evidence cannot contain the token URL. The URL
    # remains an in-memory probe detail, not a job/log field.
    $tokenFixture = New-WebFixtureHome -Name 'token-home'
    $tokenCore = Join-Path $tmp 'token-core'
    $tokenCommand = New-FakeCore -Path $tokenCore -Version '2.0.0-token' -ConfigPath $tokenFixture.configPath -FixtureHome $tokenFixture.home
    $tokenAdapter = New-AutoUpgradeWebHostAdapter -DshCommand $tokenCommand -DshHome $tokenFixture.home -Profile $liftProfile `
        -ProfilePath $tokenFixture.profilePath -ConfigText $webConfig -Bundles @('alpha-plugin') -TimeoutSeconds 10
    $tokenStart = & $tokenAdapter.StartHost @{ phase = 'token-check'; enabledBundles = @() }
    $tokenEvidence = $tokenStart | ConvertTo-Json -Compress -Depth 8
    Assert-True ([bool]$tokenStart.ok) 'redaction: controlled start succeeds'
    Assert-True ($tokenEvidence -notmatch [regex]::Escape($webToken)) 'redaction: StartHost result does not expose token/query credentials'
    Assert-True ($tokenEvidence -notmatch '(?i)[?&]token=|Cookie:|Bearer\s+') 'redaction: StartHost result has no token URL or header material'
    $null = & $tokenAdapter.StopHost @{ phase = 'token-cleanup' }

    # stderr diagnostics are redacted before they can be persisted as job.error.
    $stderrFixture = New-WebFixtureHome -Name 'stderr-home' -StderrOnly $true
    $stderrCore = Join-Path $tmp 'stderr-core'
    $stderrCommand = New-FakeCore -Path $stderrCore -Version '2.0.0-stderr' -ConfigPath $stderrFixture.configPath -FixtureHome $stderrFixture.home
    $stderrAdapter = New-AutoUpgradeWebHostAdapter -DshCommand $stderrCommand -DshHome $stderrFixture.home -Profile $liftProfile `
        -ProfilePath $stderrFixture.profilePath -ConfigText $webConfig -Bundles @('alpha-plugin') -TimeoutSeconds 10
    $stderrStart = & $stderrAdapter.StartHost @{ phase = 'stderr-check'; enabledBundles = @() }
    $stderrError = [string]$stderrStart.error
    Assert-True (-not [bool]$stderrStart.ok) 'redaction: stderr-only controlled host fails start'
    Assert-True ($stderrError -notmatch [regex]::Escape($webToken)) 'redaction: stderr token/cookie sentinel is removed'
    Assert-True ($stderrError -notmatch [regex]::Escape($stderrFixture.home)) 'redaction: user DSH_HOME absolute path is removed from stderr error'
    Assert-Match $stderrError '(?i)REDACTED|\$DSH_HOME|\$TEMP|\$HOME' 'redaction: error retains safe redaction markers for diagnosis'

    # Inject a controlled taskkill failure. The old owned process exits after the
    # attempt, but nonzero taskkill still means stop was not verified: no new commit/
    # start may follow. Only module-local Start-Process is mocked; real hosts above
    # and cleanup below remain controlled child processes.
    $stopFixture = New-WebFixtureHome -Name 'stop-home'
    $stopCore = Join-Path $tmp 'stop-core'
    $stopCommand = New-FakeCore -Path $stopCore -Version '2.0.0-stop' -ConfigPath $stopFixture.configPath -FixtureHome $stopFixture.home
    $stopAttempt = Join-Path $stopFixture.home 'taskkill-attempted'
    Set-Content -LiteralPath (Join-Path $stopFixture.home 'fake-host-control.json') -Value (@{
        token = $webToken; failProbe = $false; stderrOnly = $false; stopAttemptFile = $stopAttempt
        entries = @(@{ entryId = 'alpha-entry'; moduleName = 'alpha-plugin'; enabled = $true; fiberPhase = 'active' })
    } | ConvertTo-Json -Depth 8) -Encoding UTF8
    $stopAdapter = New-AutoUpgradeWebHostAdapter -DshCommand $stopCommand -DshHome $stopFixture.home -Profile $liftProfile `
        -ProfilePath $stopFixture.profilePath -ConfigText $webConfig -Bundles @('alpha-plugin') -TimeoutSeconds 10
    $preOwned = & $stopAdapter.StartHost @{ phase = 'pre-owned'; enabledBundles = @() }
    Assert-True ([bool]$preOwned.ok) 'stop failure: controlled pre-owned host started'
    # The pre-owned process belongs to this rollout, so preflight must not mask the
    # stop-failure scenario as a foreign-host refusal.
    $stopAdapter.DetectConcurrentHost = {
        param($Context)
        [pscustomobject]@{ detected = $true; foreign = $false; ownedByRollout = $true; commandLine = ''; startTime = ''; expectedCommandLine = ''; expectedStartTime = '' }
    }.GetNewClosure()
    $webModule = Get-Module AutoUpgrade.WebHostAdapter
    & $webModule {
        param($marker)
        $script:ControlledTaskkillMarker = $marker
        function script:Start-Process {
            [CmdletBinding()]
            param(
                [string]$FilePath, [object[]]$ArgumentList, [switch]$NoNewWindow, [switch]$Wait, [switch]$PassThru,
                [string]$RedirectStandardOutput, [string]$RedirectStandardError
            )
            if ([System.IO.Path]::GetFileName($FilePath) -ieq 'taskkill.exe') {
                Set-Content -LiteralPath $script:ControlledTaskkillMarker -Value 'nonzero taskkill fixture'
                return [pscustomobject]@{ ExitCode = 1 }
            }
            return Microsoft.PowerShell.Management\Start-Process @PSBoundParameters
        }
    } $stopAttempt
    try {
        $stopResult = Invoke-AutoUpgradeLiveStagedActivation -ConfigText $webConfig -Bundles @('alpha-plugin') -BatchSize 1 `
            -CommitEnabledSet $stopAdapter.CommitEnabledSet -StopHost $stopAdapter.StopHost -StartHost $stopAdapter.StartHost `
            -ProbeHost $stopAdapter.ProbeHost -RollbackCore $stopAdapter.RollbackCore -DetectConcurrentHost $stopAdapter.DetectConcurrentHost
    } finally {
        & $webModule { Remove-Item -Path Function:script:Start-Process -Force -ErrorAction SilentlyContinue }
    }
    Assert-File $stopAttempt 'nonzero taskkill fixture' 'stop failure: scenario actually reaches the controlled taskkill boundary'
    Assert-Equal 'attention' $stopResult.terminal 'stop failure: unverified stop freezes activation at ATTENTION'
    Assert-Equal 1 @(Read-FakeStarts -FixtureHome $stopFixture.home).Count 'stop failure: no replacement host starts after taskkill failure'
    Assert-Equal 0 @($stopResult.committedEnabledBundles).Count 'stop failure: no enabled set is committed after unverified stop'

    # Static/missing-parameter guards are the only acceptance checks in this unit run;
    # real Web acceptance requires an explicit -RealWeb and preserves evidence by default.
    $acceptancePath = Join-Path $root 'test\ps\WebLive.Acceptance.ps1'
    $acceptanceText = Get-Content -LiteralPath $acceptancePath -Raw
    Assert-Match $acceptanceText '(?m)committed-degraded' 'acceptance guard: committed-degraded is an explicit accepted terminal state'
    Assert-Match $acceptanceText '(?m)candidateVersion' 'acceptance guard: candidate version is verified'
    Assert-Match $acceptanceText '(?m)finalHost' 'acceptance guard: final host identity is verified'
    Assert-Match $acceptanceText '(?m)processId|workerPid' 'acceptance guard: final PID liveness is checked'
    Assert-Match $acceptanceText '(?m)Invoke-AutoUpgradeHostRpcProbe|\.rpc' 'acceptance guard: final RPC evidence is checked'
    Assert-Match $acceptanceText '(?m)CleanupRunRoot' 'acceptance guard: cleanup is opt-in so failure evidence survives'
    Assert-Match $acceptanceText '(?m)Stop-AcceptanceOwnedSupervisor' 'acceptance guard: hard deadline has identity-checked owned-process cleanup'
    Assert-Match $acceptanceText '(?m)targetNames' 'acceptance guard: RPC comparison excludes unrelated platform keep-list modules'
    $acceptanceGuard = Invoke-Script -Arguments @($acceptancePath)
    Assert-True ($acceptanceGuard.code -ne 0) 'acceptance guard: no arguments fails instead of prompting or running ambient Web'
    Assert-Match $acceptanceGuard.text '(?i)RealWeb|required|refus' 'acceptance guard: missing explicit RealWeb is explained'

    $guardRoot = Join-Path $tmp 'acceptance-non-core'
    $guardLive = Join-Path $guardRoot 'live-profile'
    $guardCandidate = Join-Path $guardRoot 'candidate-profile'
    New-Item -ItemType Directory -Force -Path $guardLive, $guardCandidate | Out-Null
    $nonCore = New-AutoUpgradeTransaction -DataDir (Join-Path $guardRoot 'data') -Profile 'webaccept' `
        -LivePath $guardLive -CandidatePath $guardCandidate -TxnId 'NON-CORE' -TargetKind 'profile' `
        -Now '2026-11-15T00:00:00Z'
    $oldAcceptanceFlag = $env:DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE
    try {
        $env:DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE = '1'
        $nonCoreGuard = Invoke-Script -Arguments @(
            $acceptancePath, '-RealWeb', '-AllowedRoot', $tmp, '-TransactionRecordPath', [string]$nonCore.recordPath, '-TimeoutSeconds', '1'
        )
    } finally {
        $env:DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE = $oldAcceptanceFlag
    }
    Assert-Equal 2 $nonCoreGuard.code 'acceptance guard: non-core transaction is rejected before any host launch'
    Assert-Match $nonCoreGuard.text '(?i)targetKind|core transaction|requires a core' 'acceptance guard: non-core rejection names the target-kind contract'
} catch {
    Assert-True $false "unhandled web-host-lifecycle test error: $($_.Exception.Message)`n$($_.ScriptStackTrace)"
} finally {
    # Only PIDs recorded by our controlled HTTP fixture are eligible for cleanup.
    $ownedStartFiles = @(Get-ChildItem -LiteralPath $tmp -Recurse -Filter 'fake-host-starts.jsonl' -File -ErrorAction SilentlyContinue)
    foreach ($file in $ownedStartFiles) {
        foreach ($line in @(Get-Content -LiteralPath $file.FullName -ErrorAction SilentlyContinue)) {
            try { $owned = $line | ConvertFrom-Json } catch { continue }
            Stop-Process -Id ([int]$owned.pid) -Force -ErrorAction SilentlyContinue
        }
    }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL web-host-lifecycle: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS web-host-lifecycle: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
