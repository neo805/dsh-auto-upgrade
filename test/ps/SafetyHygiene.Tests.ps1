# R12.1 pre-implementation tests for input, privacy and evidence-read hardening.
# Run: pwsh -File test/ps/SafetyHygiene.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$corePath = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$evidencePath = Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
Import-Module $corePath -Force
Import-Module $evidencePath -Force
$core = Get-Module AutoUpgrade.Core

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-safety-hygiene-' + [guid]::NewGuid().ToString('n'))
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

try {
    # ---------------------------------------------------------- raw JSON and header redaction
    $rawSecretCases = @(
        @{ Name = 'object'; Text = '{"apiKey":{"value":"dummy-object-sentinel"}}'; Sentinels = @('dummy-object-sentinel') }
        @{ Name = 'array'; Text = '[{"password":["dummy-array-sentinel"]}]'; Sentinels = @('dummy-array-sentinel') }
        @{ Name = 'nested'; Text = '{"outer":{"clientSecret":{"deep":"dummy-nested-sentinel"}}}'; Sentinels = @('dummy-nested-sentinel') }
        @{
            Name = 'headers'
            Text = '{"headers":{"X-API-Key":"dummy-header-api-key","X-Auth-Token":"dummy-header-auth-token"}}'
            Sentinels = @('dummy-header-api-key', 'dummy-header-auth-token')
        }
    )
    foreach ($case in $rawSecretCases) {
        $pattern = (@($case.Sentinels | ForEach-Object { [regex]::Escape($_) }) -join '|')
        $safeText = ConvertTo-AutoUpgradeSafeText -Text $case.Text
        $safeValue = ConvertTo-AutoUpgradeSafeValue -Value $case.Text
        Assert-True ($safeText -notmatch $pattern) "redaction-raw/$($case.Name): SafeText retains no dummy sentinel"
        Assert-True ($safeValue -notmatch $pattern) "redaction-raw/$($case.Name): SafeValue retains no dummy sentinel"
    }

    $ordinaryJson = '{"publicKey":"dummy-public-key","accessKeyId":"dummy-access-key-id","tokenCount":7}'
    foreach ($projection in @(
            @{ Name = 'SafeText'; Value = (ConvertTo-AutoUpgradeSafeText -Text $ordinaryJson) }
            @{ Name = 'SafeValue'; Value = (ConvertTo-AutoUpgradeSafeValue -Value $ordinaryJson) }
        )) {
        Assert-True ($projection.Value.Contains('dummy-public-key')) "redaction-allowlist/$($projection.Name): publicKey is preserved"
        Assert-True ($projection.Value.Contains('dummy-access-key-id')) "redaction-allowlist/$($projection.Name): accessKeyId is preserved"
        Assert-Match $projection.Value '"tokenCount"\s*:\s*7' "redaction-allowlist/$($projection.Name): tokenCount is preserved"
    }

    $structuredHeaders = ConvertTo-AutoUpgradeSafeValue -Value ([ordered]@{
            'X-API-Key' = 'dummy-structured-api-key'
            'X-Auth-Token' = 'dummy-structured-auth-token'
            publicKey = 'dummy-structured-public-key'
            accessKeyId = 'dummy-structured-access-key-id'
            tokenCount = 9
        })
    $structuredHeadersJson = ConvertTo-CanonicalJson -Value $structuredHeaders
    Assert-True ($structuredHeadersJson -notmatch 'dummy-structured-api-key|dummy-structured-auth-token') 'redaction-structured: both credential headers are removed'
    Assert-True ($structuredHeadersJson.Contains('dummy-structured-public-key')) 'redaction-structured: publicKey is preserved'
    Assert-True ($structuredHeadersJson.Contains('dummy-structured-access-key-id')) 'redaction-structured: accessKeyId is preserved'
    Assert-Match $structuredHeadersJson '"tokenCount":9' 'redaction-structured: tokenCount is preserved'

    # One real persistence landing is enough to prove the projection is reused, without a
    # second large CLI/report scenario. The journal itself lives under a temporary Home.
    $journalHome = Join-Path $tmp 'journal-home'
    $journalPath = Join-Path $journalHome 'auto-upgrade\journal.jsonl'
    $journalRaw = '{"credentials":{"token":["dummy-journal-array"]},"X-API-Key":"dummy-journal-header"}'
    Add-JournalEntry -Path $journalPath -Phase 'SCANNING' -Target 'demo' -Op 'test.r12-redaction' `
        -Detail ([ordered]@{ error = $journalRaw })
    $journalText = Get-Content -LiteralPath $journalPath -Raw
    Assert-True ($journalText -notmatch 'dummy-journal-array|dummy-journal-header') 'redaction-journal: raw JSON container/header sentinels are not persisted'

    # ---------------------------------------------------------- dependency-name path boundary
    # Track the module's actual JSON reads. A valid external package with a sentinel version
    # makes the old traversal observable both through `present` and through this read seam.
    & $core {
        $script:SafetyOriginalGetJsonFile = (Get-Item Function:Get-JsonFile).ScriptBlock
        $script:SafetyJsonReadPaths = [System.Collections.Generic.List[string]]::new()
        function script:Get-JsonFile {
            param([Parameter(Mandatory = $true)][string]$Path)
            $script:SafetyJsonReadPaths.Add([System.IO.Path]::GetFullPath($Path))
            & $script:SafetyOriginalGetJsonFile -Path $Path
        }
    }
    try {
        $installation = [pscustomobject]@{ packageRoot = $null; nodeModulesRoot = $null }
        $invalidCases = @(
            @{ Label = 'relative'; Name = '../outside'; ExternalKind = 'relative' }
            @{ Label = 'rooted'; Name = 'ROOTED'; ExternalKind = 'rooted' }
        )
        for ($i = 0; $i -lt $invalidCases.Count; $i++) {
            $case = $invalidCases[$i]
            $caseBase = Join-Path $tmp "dependency-$($case.Label)"
            $homeDir = Join-Path $caseBase 'home'
            $profileDir = Join-Path $homeDir 'profiles\demo'
            New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
            $externalDir = if ($case.ExternalKind -eq 'relative') {
                Join-Path $profileDir 'outside'
            } else {
                Join-Path $caseBase 'rooted-package'
            }
            $dependencyName = if ($case.ExternalKind -eq 'rooted') { $externalDir } else { $case.Name }
            New-Item -ItemType Directory -Force -Path $externalDir | Out-Null
            $externalPackage = Join-Path $externalDir 'package.json'
            [System.IO.File]::WriteAllText($externalPackage, '{"name":"outside-sentinel","version":"9.9.9-outside-sentinel"}', $utf8NoBom)
            $declared = [ordered]@{}
            $declared[$dependencyName] = '1.0.0'
            $manifest = [ordered]@{ name = 'demo'; dependencies = $declared }
            [System.IO.File]::WriteAllText((Join-Path $profileDir 'package.json'), (ConvertTo-Json -InputObject $manifest -Compress), $utf8NoBom)

            $deps = $null
            $dependencyError = $null
            try {
                $deps = @(Get-ProfileDependencies -DshHome $homeDir -Profile demo -Installation $installation)
            } catch {
                $dependencyError = $_.Exception.Message
            }
            $entry = if ($deps) { @($deps | Where-Object { $_.name -eq $dependencyName } | Select-Object -First 1)[0] } else { $null }
            $compat = if ($entry) { Test-PluginCompatibility -Dependency $entry -DshVersion '0.2.1-rc.2' } else { $null }
            $rejected = $dependencyError -match 'invalid package name|invalid-name'
            $classified = $null -ne $entry -and -not [bool]$entry.present -and
                $null -ne $compat -and $compat.gate -eq 'broken' -and $compat.unknownKind -eq 'invalid-name'
            Assert-True ($rejected -or $classified) "dependency-boundary/$($case.Label): invalid name is rejected or broken/invalid-name"
            Assert-True (-not ($null -ne $entry -and [bool]$entry.present)) "dependency-boundary/$($case.Label): external package is never present"
            $readPaths = @(& $core { $script:SafetyJsonReadPaths.ToArray() })
            $externalFullPath = [System.IO.Path]::GetFullPath($externalPackage)
            $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
            $externalReads = @($readPaths | Where-Object { [string]::Equals($_, $externalFullPath, $comparison) })
            Assert-Equal 0 $externalReads.Count "dependency-boundary/$($case.Label): external package.json is not read"
        }
    } finally {
        & $core {
            Set-Item -Path Function:script:Get-JsonFile -Value $script:SafetyOriginalGetJsonFile
            Remove-Variable SafetyOriginalGetJsonFile, SafetyJsonReadPaths -ErrorAction SilentlyContinue
        }
    }

    $validHome = Join-Path $tmp 'dependency-valid\home'
    $validProfile = Join-Path $validHome 'profiles\demo'
    $normalDir = Join-Path $validProfile 'node_modules\demo-plugin'
    $scopedDir = Join-Path $validProfile 'node_modules\@scope\demo-plugin'
    New-Item -ItemType Directory -Force -Path $normalDir, $scopedDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $validProfile 'package.json'), '{"name":"demo","dependencies":{"demo-plugin":"1.2.3","@scope/demo-plugin":"4.5.6"}}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $normalDir 'package.json'), '{"name":"demo-plugin","version":"1.2.3"}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $scopedDir 'package.json'), '{"name":"@scope/demo-plugin","version":"4.5.6"}', $utf8NoBom)
    $validDeps = @(Get-ProfileDependencies -DshHome $validHome -Profile demo -Installation $installation)
    $normalDep = @($validDeps | Where-Object { $_.name -eq 'demo-plugin' })[0]
    $scopedDep = @($validDeps | Where-Object { $_.name -eq '@scope/demo-plugin' })[0]
    Assert-Equal 2 $validDeps.Count 'dependency-valid: ordinary and scoped declarations are retained'
    Assert-Equal '1.2.3' $normalDep.installed 'dependency-valid: ordinary package still resolves'
    Assert-Equal '4.5.6' $scopedDep.installed 'dependency-valid: scoped package still resolves'
    Assert-True ([bool]$normalDep.present -and [bool]$scopedDep.present) 'dependency-valid: legal names remain present'

    # ---------------------------------------------------------- one identity read per attestation
    $evidenceHome = Join-Path $tmp 'evidence-home'
    $live = Join-Path $evidenceHome 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $live | Out-Null
    $allowlist = @(Get-AutoUpgradeManifestFileNames)
    Assert-Equal 7 $allowlist.Count 'attestation-identity: fixture covers the seven-file allowlist'
    foreach ($name in $allowlist) {
        [System.IO.File]::WriteAllText((Join-Path $live $name), "fixture-content:$name`n", $utf8NoBom)
    }
    $expectedIdentity = Get-ProfileIdentitySnapshot -ProfilePath $live
    New-Item -ItemType Directory -Force -Path (Join-Path $evidenceHome 'auto-upgrade\tx') | Out-Null
    $record = [pscustomobject]@{
        txnId = 'identity-once'; profile = 'demo'; phase = 'promoted'; livePath = $live
        recordPath = (Join-Path $evidenceHome 'auto-upgrade\tx\identity-once.json')
        candidateOwnershipFingerprint = $expectedIdentity.ownership
        baseOwnershipFingerprint = $expectedIdentity.ownership
        attestations = @()
    }
    $gate = [pscustomobject]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
        note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
        durationMs = 1; error = $null; hostExecutable = 'C:\fixture\dsh.cmd'
    }

    & $core {
        $script:SafetyOriginalGetFileHashHex = (Get-Item Function:Get-FileHashHex).ScriptBlock
        $script:SafetyHashReadPaths = [System.Collections.Generic.List[string]]::new()
        function script:Get-FileHashHex {
            param([Parameter(Mandatory = $true)][string]$Path)
            $script:SafetyHashReadPaths.Add([System.IO.Path]::GetFullPath($Path))
            & $script:SafetyOriginalGetFileHashHex -Path $Path
        }
    }
    $attestation = $null
    $attestationError = $null
    try {
        try {
            $attestation = Write-AutoUpgradePostcheckAttestation -Record $record -DshHome $evidenceHome `
                -Gate $gate -HostVersion '0.2.1-rc.2' -HostSource 'fixture' -AttemptId 'pc-safety' -Now '2026-10-28T12:00:00+08:00'
        } catch {
            $attestationError = $_.Exception.Message
        }
        $hashReadPaths = @(& $core { $script:SafetyHashReadPaths.ToArray() })
    } finally {
        & $core {
            Set-Item -Path Function:script:Get-FileHashHex -Value $script:SafetyOriginalGetFileHashHex
            Remove-Variable SafetyOriginalGetFileHashHex, SafetyHashReadPaths -ErrorAction SilentlyContinue
        }
    }
    Assert-Equal $null $attestationError 'attestation-identity: writer succeeds with all allowlist files'
    $livePrefix = [System.IO.Path]::GetFullPath($live).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $pathComparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    $profileHashCalls = @($hashReadPaths | Where-Object { $_.StartsWith($livePrefix, $pathComparison) })
    Assert-Equal 7 $profileHashCalls.Count 'attestation-identity: seven profile files are hashed exactly once'
    if ($attestation) {
        $attestationDocument = Get-JsonFile -Path $attestation.path
        Assert-Equal $expectedIdentity.manifest $attestationDocument.artifactIdentity.liveManifest 'attestation-identity: manifest-v1 vector is unchanged'
        Assert-Equal $expectedIdentity.ownership $attestationDocument.artifactIdentity.liveOwnership 'attestation-identity: ownership-v1 vector is unchanged'
    } else {
        Assert-True $false 'attestation-identity: manifest-v1 vector is unchanged'
        Assert-True $false 'attestation-identity: ownership-v1 vector is unchanged'
    }

    # ---------------------------------------------------------- malformed retention count in both Scan surfaces
    $scanHome = Join-Path $tmp 'scan-home'
    $scanProfile = Join-Path $scanHome 'profiles\demo'
    $malformedOne = Join-Path $scanHome 'auto-upgrade\snapshots\malformed-one'
    $malformedTwo = Join-Path $scanHome 'auto-upgrade\snapshots\malformed-two'
    New-Item -ItemType Directory -Force -Path $scanProfile, $malformedOne, $malformedTwo | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $scanProfile 'package.json'), '{"name":"demo","dependencies":{}}', $utf8NoBom)
    $scanRun = Invoke-Script @($scanScript, '-DshHome', $scanHome, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    Assert-Equal 0 $scanRun.code 'scan-retention: fixture scan succeeds'
    $scanSummary = $scanRun.json | ConvertFrom-Json
    $reportName = [System.IO.Path]::ChangeExtension([System.IO.Path]::GetFileName([string]$scanSummary.report), '.json')
    $reportPath = Join-Path $scanHome "auto-upgrade\reports\$reportName"
    $scanReport = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
    Assert-True ($scanSummary.PSObject.Properties.Name -contains 'retentionMalformedSkipped') 'scan-retention: CLI summary contains retentionMalformedSkipped'
    Assert-Equal 2 ([int]$scanSummary.retentionMalformedSkipped) 'scan-retention: CLI summary reports two malformed artifacts'
    Assert-True ($scanReport.PSObject.Properties.Name -contains 'retentionMalformedSkipped') 'scan-retention: report JSON contains retentionMalformedSkipped'
    Assert-Equal 2 ([int]$scanReport.retentionMalformedSkipped) 'scan-retention: report JSON reports two malformed artifacts'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL safety-hygiene: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS safety-hygiene: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
