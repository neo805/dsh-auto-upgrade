#requires -Version 7.0
<#
.SYNOPSIS
    Opt-in model-session acceptance for auto-upgrade scan or an approved apply transaction.

.DESCRIPTION
    This test is excluded from Run-All.ps1 (which only discovers *.Tests.ps1).
    It never starts, stops, or restarts a host. With -Confirm it attaches to an existing
    loopback Web host recorded in StartupLogPath, creates one model session, lists skills,
    optionally selects a model, sends one prompt, and requires new on-disk evidence.

    Without -Confirm it prints SKIP and exits 0 before reading paths or touching the network.
    With -Confirm, scan is read-only for profiles but writes the normal auto-upgrade evidence.
    Apply is a real, explicitly authorized transaction and must be run only with a dedicated
    fixture. Every apply assertion is mandatory, including tool-ab-v1 suite v5 evidence.
    The startup token and cookies are never printed or included in the report.
    The RPC session is only the model-delivery transport. For apply, the human's explicit
    -Confirm plus the controller-originated /dsh-auto-upgrade-apply user message is the
    authorization boundary; a model can never grant or expand its own approval.

.PARAMETER Confirm
    Required to perform any host access. For apply this confirms only the separately supplied,
    already verified transaction and expectations; it is not a blanket approval.

.PARAMETER Scenario
    scan: require a new successful scan JSON, Markdown report, and append-only journal entry.
    apply: require the requested transaction's new terminal state, suite v5 attestation,
           raw tool-ab-v1 evidence with a matching hash, and the expected package version.

.PARAMETER StartupLogPath
    Existing local log containing the last "dsh web: http://loopback:port/?token=..." line.

.PARAMETER DshHome
    Explicit DSH_HOME whose auto-upgrade evidence is in scope. The prompt must use this path.

.PARAMETER TransactionPath
    Apply only: an existing, human-verified transaction JSON. Only this transaction is allowed.

.PARAMETER ExpectedTransactionId
    Apply only: transaction id; also selects attestations/<id>/ and prevents ambiguous prompts.

.PARAMETER ExpectedTerminalState
    Apply only: committed or committed-degraded. Rolled-back and attention are always FAIL.

.PARAMETER ExpectedVersion
    Apply only: exact version that must be present when the expected terminal state is reached.

.PARAMETER ExpectedPackageJsonPath
    Apply only: exact package.json whose version is asserted (for example live core/package.json).

.EXAMPLE
    pwsh -File test/ps/WebSession.Acceptance.ps1
    # SKIP; no host access and no report.

.EXAMPLE
    pwsh -File test/ps/WebSession.Acceptance.ps1 -Confirm -Scenario scan `
      -StartupLogPath C:\fixtures\host-startup.log -DshHome C:\fixtures\scan-home
#>
[CmdletBinding()]
param(
    [ValidateSet('scan', 'apply')]
    [string]$Scenario = 'scan',

    [switch]$Confirm,

    [string]$StartupLogPath,
    [string]$DshHome,
    [string]$Cwd = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [string]$EvidenceRoot,
    [string]$ReportPath,

    [string]$Provider,
    [string]$Model,
    [string]$ReasoningEffort = 'auto',

    [ValidateRange(1, 1800)]
    [int]$TimeoutSeconds = 1800,

    [string]$TransactionPath,
    [string]$ExpectedTransactionId,
    [string]$ExpectedTerminalState,
    [string]$ExpectedVersion,
    [string]$ExpectedPackageJsonPath
)

$ErrorActionPreference = 'Stop'

if (-not $Confirm) {
    Write-Host 'SKIP: WebSession.Acceptance requires explicit -Confirm; no host was contacted.'
    exit 0
}

$script:Deadline = (Get-Date).AddSeconds($TimeoutSeconds)
$script:StartupToken = $null
$script:ApiRoot = $null
$script:WebSession = $null

function Get-ObjectProperty {
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Value) { return $null }
    $property = $Value.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Test-ObjectProperty {
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Name)
    return ($null -ne $Value -and $null -ne $Value.PSObject.Properties[$Name])
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string]$Path)
    return [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json -Depth 100
}

function Read-SharedText {
    <#
    .SYNOPSIS  Read a file another process is still writing.
    .DESCRIPTION  A host launched with redirected stdout keeps that handle open with an
                  unshared writer, so `[System.IO.File]::ReadAllText` fails while it runs.
                  Opening with FileShare.ReadWrite lets this harness attach to a live host.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $reader = [System.IO.StreamReader]::new($stream)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Get-FileState {
    param([Parameter(Mandatory)][string]$Path)
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    $item = Get-Item -LiteralPath $Path -Force
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $hash = [Convert]::ToHexString($sha.ComputeHash($stream)).ToLowerInvariant() }
        finally { $sha.Dispose() }
    }
    finally { $stream.Dispose() }
    return [pscustomobject]@{
        path = $Path
        length = [long]$item.Length
        lastWriteUtc = $item.LastWriteTimeUtc.ToString('o')
        sha256 = $hash
    }
}

function Get-DirectoryStates {
    param([Parameter(Mandatory)][string]$Path, [string]$Filter = '*.json')
    $states = @{}
    if (-not [System.IO.Directory]::Exists($Path)) { return $states }
    foreach ($item in @(Get-ChildItem -LiteralPath $Path -File -Filter $Filter)) {
        $states[$item.FullName] = Get-FileState -Path $item.FullName
    }
    return $states
}

function Test-IsNewPath {
    param([Parameter(Mandatory)][hashtable]$Before, [Parameter(Mandatory)][string]$Path)
    return -not $Before.ContainsKey($Path)
}

function Protect-SensitiveText {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    $text = [string]$Value
    if (-not [string]::IsNullOrEmpty($script:StartupToken)) {
        $text = $text.Replace($script:StartupToken, '<redacted-token>')
    }
    $text = [regex]::Replace($text, '(?i)([?&]token=)[^\s&]+', '$1<redacted>')
    $text = [regex]::Replace($text, '(?i)(authorization|cookie)\s*[:=]\s*[^\s,;]+', '$1=<redacted>')
    return $text
}

function ConvertTo-SafeValue {
    param(
        [AllowNull()][object]$Value,
        [int]$Depth = 5
    )
    if ($null -eq $Value) { return $null }
    if ($Depth -lt 0) { return '[depth-truncated]' }
    if ($Value -is [string]) {
        $text = Protect-SensitiveText $Value
        if ($text.Length -gt 2000) { return $text.Substring(0, 2000) + '[truncated]' }
        return $text
    }
    if ($Value -is [bool] -or $Value -is [byte] -or $Value -is [int16] -or
        $Value -is [int32] -or $Value -is [int64] -or $Value -is [single] -or
        $Value -is [double] -or $Value -is [decimal] -or $Value -is [guid]) {
        return $Value
    }
    if ($Value -is [datetime] -or $Value -is [datetimeoffset]) { return $Value.ToString('o') }
    if ($Value -is [System.Collections.IDictionary]) {
        $result = [ordered]@{}
        foreach ($key in $Value.Keys) {
            $name = [string]$key
            if ($name -match '(?i)(token|cookie|authorization|secret|api[-_]?key|password)') {
                $result[$name] = '<redacted>'
            }
            else { $result[$name] = ConvertTo-SafeValue -Value $Value[$key] -Depth ($Depth - 1) }
        }
        return $result
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = @($Value)
        $limit = [Math]::Min($items.Count, 100)
        $result = @()
        for ($index = 0; $index -lt $limit; $index++) {
            $result += ConvertTo-SafeValue -Value $items[$index] -Depth ($Depth - 1)
        }
        if ($items.Count -gt $limit) { $result += '[items-truncated]' }
        return $result
    }
    $properties = @($Value.PSObject.Properties)
    if ($properties.Count -gt 0 -and -not $Value.GetType().IsPrimitive) {
        $result = [ordered]@{}
        foreach ($property in $properties) {
            if ($property.Name -match '(?i)(token|cookie|authorization|secret|api[-_]?key|password)') {
                $result[$property.Name] = '<redacted>'
            }
            else {
                $result[$property.Name] = ConvertTo-SafeValue -Value $property.Value -Depth ($Depth - 1)
            }
        }
        return $result
    }
    return Protect-SensitiveText $Value
}

function ConvertTo-JsonText {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return 'null' }
    if ($null -eq $script:JsonOptions) { $script:JsonOptions = [System.Text.Json.JsonSerializerOptions]::new() }
    return [System.Text.Json.JsonSerializer]::Serialize($Value, $Value.GetType(), $script:JsonOptions)
}

function ConvertTo-PromptLiteral {
    param([AllowNull()][object]$Value)
    return [string]$Value
}

function Get-RemainingBudgetSeconds {
    $remaining = ($script:Deadline - (Get-Date)).TotalSeconds
    if ($remaining -lt 1) { throw 'Acceptance budget exhausted before the next RPC or poll.' }
    return [Math]::Min(1800, [int][Math]::Floor($remaining))
}

function New-RequestBody {
    param(
        [Parameter(Mandatory)][string]$RpcId,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][hashtable]$Arguments
    )
    $q = { param([AllowNull()][object]$v) ConvertTo-JsonText -Value $v }.GetNewClosure()
    $argsJson = & $q $Arguments
    return '{"type":"client-request","rpcId":' + (& $q $RpcId) +
        ',"method":' + (& $q $Method) + ',"payload":{"args":' + $argsJson + '}}'
}

function Invoke-AcceptanceRpc {
    param(
        [Parameter(Mandatory)][ValidateSet('session/create', 'skills/list', 'session/selectModel', 'session/prompt')]
        [string]$Endpoint,
        [Parameter(Mandatory)][hashtable]$Arguments
    )
    $rpcId = [guid]::NewGuid().ToString()
    $body = New-RequestBody -RpcId $rpcId -Method $Endpoint -Arguments $Arguments
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $response = Invoke-WebRequest `
            -Uri ($script:ApiRoot + '/api/' + $Endpoint) `
            -Method Post -WebSession $script:WebSession `
            -ContentType 'application/json' -Body $body `
            -TimeoutSec (Get-RemainingBudgetSeconds)
        $stopwatch.Stop()
        if ([int]$response.StatusCode -ne 200) {
            throw "RPC $Endpoint returned HTTP $([int]$response.StatusCode)."
        }
        $document = $response.Content | ConvertFrom-Json -Depth 100
        if ($document.rpcId -ne $rpcId) { throw "RPC $Endpoint returned a mismatched rpcId." }
        $result = Get-ObjectProperty -Value $document -Name 'result'
        if ($null -eq $result -or (Get-ObjectProperty -Value $result -Name 'ok') -ne $true) {
            $rpcError = Protect-SensitiveText (Get-ObjectProperty -Value $result -Name 'error')
            throw "RPC $Endpoint was not accepted: $rpcError"
        }
        return [pscustomobject]@{
            rpcId = $rpcId
            durationMs = [long]$stopwatch.ElapsedMilliseconds
            value = Get-ObjectProperty -Value $result -Name 'value'
        }
    }
    catch {
        $stopwatch.Stop()
        throw (Protect-SensitiveText $_.Exception.Message)
    }
}

function Wait-ForEvidence {
    param(
        [Parameter(Mandatory)][scriptblock]$Probe,
        [Parameter(Mandatory)][string]$Description
    )
    while ($true) {
        if ((Get-Date) -ge $script:Deadline) {
            throw "Timed out waiting for $Description within the hard total budget."
        }
        $value = & $Probe
        if ($null -ne $value -and $value -ne $false) { return $value }
        $remaining = ($script:Deadline - (Get-Date)).TotalSeconds
        if ($remaining -lt 1) { throw "Timed out waiting for $Description within the hard total budget." }
        Start-Sleep -Milliseconds ([Math]::Min(2000, [int][Math]::Floor($remaining * 1000)))
    }
}

function Get-ScanEvidence {
    param(
        [Parameter(Mandatory)][string]$ReportsPath,
        [Parameter(Mandatory)][string]$JournalPath,
        [Parameter(Mandatory)][hashtable]$BeforeReports,
        [AllowNull()][string]$BeforeJournalText
    )
    $afterReports = Get-DirectoryStates -Path $ReportsPath -Filter '*-scan.json'
    $newReports = @($afterReports.GetEnumerator() |
        Where-Object { Test-IsNewPath -Before $BeforeReports -Path $_.Key } |
        Sort-Object { $_.Value.lastWriteUtc })
    $journalText = if ([System.IO.File]::Exists($JournalPath)) {
        [System.IO.File]::ReadAllText($JournalPath)
    } else { $null }
    if ($null -ne $BeforeJournalText) {
        if ($null -eq $journalText -or -not $journalText.StartsWith($BeforeJournalText, [StringComparison]::Ordinal)) {
            throw 'Journal was rewritten instead of appended during scan acceptance.'
        }
    }
    $suffix = if ($null -eq $BeforeJournalText) { $journalText } else { $journalText.Substring($BeforeJournalText.Length) }
    $journalEntries = @()
    if (-not [string]::IsNullOrWhiteSpace($suffix)) {
        foreach ($line in @($suffix -split "\r?\n")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                try { $journalEntries += $line | ConvertFrom-Json -Depth 30 }
                catch { return $null } # A final append can still be in progress.
            }
        }
    }
    $scanEnds = @($journalEntries | Where-Object { (Get-ObjectProperty $_ 'op') -eq 'scan.end' })
    if (@($scanEnds | Where-Object { (Get-ObjectProperty $_ 'ok') -eq $false }).Count -gt 0) {
        throw 'A new scan.end journal entry reports failure.'
    }
    $successfulEnds = @($scanEnds | Where-Object {
        (Get-ObjectProperty $_ 'ok') -eq $true -and (Get-ObjectProperty $_ 'phase') -eq 'SCANNED'
    })
    if ($successfulEnds.Count -eq 0) { return $null }

    foreach ($entry in $newReports) {
        $reportPath = $entry.Key
        $markdownPath = [System.IO.Path]::ChangeExtension($reportPath, '.md')
        if (-not (Test-IsNewPath -Before $BeforeReports -Path $markdownPath)) {
            # Markdown is not in the JSON snapshot; creation is checked explicitly below.
        }
        if (-not [System.IO.File]::Exists($markdownPath)) { continue }
        if ($BeforeReports.ContainsKey($markdownPath)) { continue }
        try { $scan = Read-JsonFile -Path $reportPath }
        catch { continue }
        if ((Get-ObjectProperty $scan 'mode') -ne 'scan' -or
            (Get-ObjectProperty $scan 'ok') -ne $true -or
            (Get-ObjectProperty $scan 'status') -ne 'completed' -or
            (Get-ObjectProperty $scan 'phase') -ne 'SCANNED') { continue }
        $profileProperties = @((Get-ObjectProperty $scan 'profiles').PSObject.Properties)
        if ($profileProperties.Count -lt 1) { continue }
        return [ordered]@{
            kind = 'scan-v1'
            reportPath = $reportPath
            reportSha256 = $entry.Value.sha256
            markdownPath = $markdownPath
            markdownSha256 = (Get-FileState -Path $markdownPath).sha256
            journalPath = $JournalPath
            newScanEndCount = $successfulEnds.Count
            profileCount = $profileProperties.Count
            generatedAt = [string](Get-ObjectProperty $scan 'generatedAt')
            gatesOk = [bool](Get-ObjectProperty $scan 'gatesOk')
        }
    }
    return $null
}

function Test-RawToolEvidence {
    param(
        [Parameter(Mandatory)][object]$Attestation,
        [Parameter(Mandatory)][string]$AttestationPath,
        [Parameter(Mandatory)][string]$ExpectedTxnId
    )
    $rawPath = [string](Get-ObjectProperty $Attestation 'rawEvidencePath')
    if ([string]::IsNullOrWhiteSpace($rawPath)) { return $false }
    if (-not [System.IO.Path]::IsPathRooted($rawPath)) {
        $rawPath = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $AttestationPath) $rawPath))
    }
    $rawState = Get-FileState -Path $rawPath
    if ($null -eq $rawState -or $rawState.sha256 -ne [string](Get-ObjectProperty $Attestation 'rawEvidenceHash')) {
        return $false
    }
    try { $raw = Read-JsonFile -Path $rawPath }
    catch { return $false }
    if ([string](Get-ObjectProperty $raw 'txnId') -ne $ExpectedTxnId) { return $false }
    $gate = Get-ObjectProperty $raw 'gate'
    $probe = Get-ObjectProperty $gate 'toolProbe'
    if ([string](Get-ObjectProperty $probe 'kind') -ne 'tool-ab-v1') { return $false }
    $summary = Get-ObjectProperty $probe 'summary'
    if ((Get-ObjectProperty $summary 'passed') -ne $true -or
        (Get-ObjectProperty $summary 'veto') -ne $false -or
        [int](Get-ObjectProperty $summary 'total') -lt 1) { return $false }
    return $true
}

function Get-ApplyEvidence {
    param(
        [Parameter(Mandatory)][string]$TxnPath,
        [Parameter(Mandatory)][string]$ExpectedTxnId,
        [Parameter(Mandatory)][string]$ExpectedState,
        [Parameter(Mandatory)][string]$PackagePath,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$AttestationsPath,
        [AllowNull()][object]$BeforeTxnState,
        [Parameter(Mandatory)][hashtable]$BeforeAttestations
    )
    $currentTxnState = Get-FileState -Path $TxnPath
    if ($null -eq $currentTxnState) { throw 'Approved transaction file disappeared during apply acceptance.' }
    if ($null -ne $BeforeTxnState -and $currentTxnState.sha256 -eq $BeforeTxnState.sha256) { return $null }
    try { $txn = Read-JsonFile -Path $TxnPath }
    catch { return $null }
    if ([string](Get-ObjectProperty $txn 'txnId') -ne $ExpectedTxnId) {
        throw 'Transaction id differs from the explicitly approved transaction.'
    }
    $state = [string](Get-ObjectProperty $txn 'state')
    if ([string]::IsNullOrWhiteSpace($state)) { $state = [string](Get-ObjectProperty $txn 'phase') }
    $state = $state.ToLowerInvariant()
    $terminalStates = @('committed', 'committed-degraded', 'rolled-back', 'attention')
    if ($state -in $terminalStates -and $state -ne $ExpectedState) {
        throw "Observed terminal state '$state' instead of explicitly expected '$ExpectedState'."
    }
    if ($state -ne $ExpectedState) { return $null }
    if ((Test-ObjectProperty $txn 'terminal') -and (Get-ObjectProperty $txn 'terminal') -ne $true) {
        throw "Expected terminal state '$ExpectedState' has terminal!=true."
    }
    $packageState = Get-FileState -Path $PackagePath
    if ($null -eq $packageState) { throw 'Expected package.json is missing at terminal state.' }
    $package = Read-JsonFile -Path $PackagePath
    if ([string](Get-ObjectProperty $package 'version') -ne $Version) {
        throw "Terminal state reached but package version is not the explicitly expected '$Version'."
    }
    $livePath = [string](Get-ObjectProperty $txn 'livePath')
    if ([string]::IsNullOrWhiteSpace($livePath)) { throw 'Terminal transaction has no livePath for evidence binding.' }
    $livePath = [System.IO.Path]::GetFullPath($livePath)

    $afterAttestations = Get-DirectoryStates -Path $AttestationsPath -Filter '*.json'
    foreach ($entry in @($afterAttestations.GetEnumerator() | Sort-Object { $_.Value.lastWriteUtc })) {
        if (-not (Test-IsNewPath -Before $BeforeAttestations -Path $entry.Key)) { continue }
        if ($entry.Key.EndsWith('-raw.json', [StringComparison]::OrdinalIgnoreCase)) { continue }
        try { $attestation = Read-JsonFile -Path $entry.Key }
        catch { continue }
        if ([string](Get-ObjectProperty $attestation 'txnId') -ne $ExpectedTxnId) { continue }
        $suite = Get-ObjectProperty $attestation 'probeSuite'
        if ([string](Get-ObjectProperty $suite 'id') -ne 'tool-ab-v1' -or
            [int](Get-ObjectProperty $suite 'version') -ne 5 -or
            [string]::IsNullOrWhiteSpace([string](Get-ObjectProperty $suite 'planHash'))) { continue }
        $result = Get-ObjectProperty $attestation 'result'
        if ([string](Get-ObjectProperty $result 'status') -ne 'passed' -or
            [string](Get-ObjectProperty $result 'toolProbeStatus') -ne 'passed' -or
            [int](Get-ObjectProperty $result 'toolProbeTotal') -lt 1) { continue }
        $identity = Get-ObjectProperty $attestation 'artifactIdentity'
        $attestedLivePath = [string](Get-ObjectProperty $identity 'livePath')
        if ([string]::IsNullOrWhiteSpace($attestedLivePath) -or
            [System.IO.Path]::GetFullPath($attestedLivePath) -ne $livePath) { continue }
        if (-not (Test-RawToolEvidence -Attestation $attestation -AttestationPath $entry.Key -ExpectedTxnId $ExpectedTxnId)) {
            continue
        }
        $rawPath = [string](Get-ObjectProperty $attestation 'rawEvidencePath')
        if (-not [System.IO.Path]::IsPathRooted($rawPath)) {
            $rawPath = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $entry.Key) $rawPath))
        }
        return [ordered]@{
            kind = 'apply-v1'
            transactionPath = $TxnPath
            transactionSha256 = $currentTxnState.sha256
            transactionId = $ExpectedTxnId
            terminalState = $ExpectedState
            packageJsonPath = $PackagePath
            packageSha256 = $packageState.sha256
            version = $Version
            attestationPath = $entry.Key
            attestationSha256 = $entry.Value.sha256
            rawEvidencePath = $rawPath
            rawEvidenceSha256 = (Get-FileState -Path $rawPath).sha256
            probeSuite = [ordered]@{ id = 'tool-ab-v1'; version = 5 }
            toolProbeTotal = [int](Get-ObjectProperty $result 'toolProbeTotal')
        }
    }
    return $null
}

$startedAt = [DateTimeOffset]::Now
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
if (-not $PSBoundParameters.ContainsKey('ReportPath') -or [string]::IsNullOrWhiteSpace($ReportPath)) {
    $ReportPath = Join-Path ([System.IO.Path]::GetTempPath()) ("WebSession.Acceptance-{0}.json" -f $startedAt.ToString('yyyyMMdd-HHmmss-fff'))
}
$ReportPath = [System.IO.Path]::GetFullPath($ReportPath)
$report = [ordered]@{
    schemaVersion = 1
    kind = 'web-session-acceptance-v1'
    scenario = $Scenario
    passed = $false
    startedAt = $startedAt.ToString('o')
    finishedAt = $null
    durationMs = $null
    sessionId = $null
    modelSelection = $null
    skills = $null
    rpc = @()
    evidence = $null
    error = $null
}
$exitCode = 1

try {
    if ([string]::IsNullOrWhiteSpace($StartupLogPath)) { throw 'StartupLogPath is required with -Confirm.' }
    if ([string]::IsNullOrWhiteSpace($DshHome)) { throw 'DshHome is required with -Confirm.' }
    $StartupLogPath = (Resolve-Path -LiteralPath $StartupLogPath).Path
    if (-not [System.IO.File]::Exists($StartupLogPath)) { throw 'StartupLogPath must be an existing local log file.' }
    $DshHome = (Resolve-Path -LiteralPath $DshHome).Path
    if (-not [System.IO.Directory]::Exists($DshHome)) { throw 'DshHome must be an existing directory.' }
    $Cwd = (Resolve-Path -LiteralPath $Cwd).Path
    if (-not [System.IO.Directory]::Exists($Cwd)) { throw 'Cwd must be an existing directory.' }
    if (-not $PSBoundParameters.ContainsKey('EvidenceRoot') -or [string]::IsNullOrWhiteSpace($EvidenceRoot)) {
        $EvidenceRoot = Join-Path $DshHome 'auto-upgrade'
    }
    $EvidenceRoot = [System.IO.Path]::GetFullPath($EvidenceRoot)

    if ($PSBoundParameters.ContainsKey('Provider') -xor $PSBoundParameters.ContainsKey('Model')) {
        throw 'Provider and Model must be supplied together for session/selectModel.'
    }
    if (($PSBoundParameters.ContainsKey('Provider') -and [string]::IsNullOrWhiteSpace($Provider)) -or
        ($PSBoundParameters.ContainsKey('Model') -and [string]::IsNullOrWhiteSpace($Model))) {
        throw 'Provider and Model cannot be empty when model selection is requested.'
    }
    if ($PSBoundParameters.ContainsKey('ReasoningEffort') -and -not $PSBoundParameters.ContainsKey('Provider')) {
        throw 'ReasoningEffort requires explicit Provider and Model.'
    }
    if ($Scenario -eq 'scan') {
        foreach ($name in @('TransactionPath', 'ExpectedTransactionId', 'ExpectedTerminalState', 'ExpectedVersion', 'ExpectedPackageJsonPath')) {
            if ($PSBoundParameters.ContainsKey($name)) { throw "$name is valid only for apply acceptance." }
        }
    }

    $expectedApplyState = $null
    $attestationsPath = $null
    $beforeTxnState = $null
    $beforeAttestations = @{}
    if ($Scenario -eq 'apply') {
        foreach ($name in @('TransactionPath', 'ExpectedTransactionId', 'ExpectedTerminalState', 'ExpectedVersion', 'ExpectedPackageJsonPath')) {
            if ([string]::IsNullOrWhiteSpace([string](Get-Variable -Name $name -ValueOnly))) {
                throw "$name is required for apply acceptance; no terminal state is inferred."
            }
        }
        if ($ExpectedTransactionId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
            throw 'ExpectedTransactionId contains unsafe characters.'
        }
        $expectedApplyState = $ExpectedTerminalState.ToLowerInvariant()
        if ($expectedApplyState -notin @('committed', 'committed-degraded')) {
            throw 'ExpectedTerminalState must be committed or committed-degraded; rolled-back and attention always FAIL.'
        }
        $TransactionPath = (Resolve-Path -LiteralPath $TransactionPath).Path
        $ExpectedPackageJsonPath = [System.IO.Path]::GetFullPath($ExpectedPackageJsonPath)
        if ([System.IO.Path]::GetFileName($ExpectedPackageJsonPath) -ne 'package.json') {
            throw 'ExpectedPackageJsonPath must name package.json explicitly.'
        }
        if (-not [System.IO.File]::Exists($TransactionPath)) { throw 'TransactionPath must be an existing verified transaction.' }
        if (-not [System.IO.File]::Exists($ExpectedPackageJsonPath)) { throw 'ExpectedPackageJsonPath must identify an existing package.json.' }
        $initialTxn = Read-JsonFile -Path $TransactionPath
        if ([string](Get-ObjectProperty $initialTxn 'txnId') -ne $ExpectedTransactionId) {
            throw 'TransactionPath does not contain ExpectedTransactionId.'
        }
        $beforeTxnState = Get-FileState -Path $TransactionPath
        $attestationsPath = Join-Path (Join-Path $EvidenceRoot 'attestations') $ExpectedTransactionId
        $beforeAttestations = Get-DirectoryStates -Path $attestationsPath -Filter '*.json'
    }

    $startupMatches = [regex]::Matches(
        (Read-SharedText -Path $StartupLogPath),
        '(?m)^dsh web:\s*(?<url>http://(?:127\.0\.0\.1|localhost|\[::1\]):\d{1,5}/\?token=(?<token>[^\s&]+))\s*$'
    )
    if ($startupMatches.Count -eq 0) { throw 'No loopback dsh web startup URL was found in StartupLogPath.' }
    $startupMatch = $startupMatches[$startupMatches.Count - 1]
    $startupUri = [Uri]$startupMatch.Groups['url'].Value
    if ($startupUri.Scheme -ne 'http' -or $startupUri.Port -lt 1 -or $startupUri.Port -gt 65535) {
        throw 'Startup URL is not a valid loopback HTTP endpoint.'
    }
    $script:StartupToken = $startupMatch.Groups['token'].Value
    $script:ApiRoot = $startupUri.Scheme + '://' + $startupUri.Authority
    $script:WebSession = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
    # The host mints a random HttpOnly cookie name on the token URL (for current DSH
    # builds it is not a fixed `dsh_token`), so bootstrap the cookie from that URL
    # instead of guessing a header. The 303 redirect is the expected hand-off.
    try {
        $null = Invoke-WebRequest -Uri $startupUri -WebSession $script:WebSession -MaximumRedirection 0 -SkipHttpErrorCheck
    }
    catch {
        if ($script:WebSession.Cookies.Count -lt 1) { throw }
    }
    if ($script:WebSession.Cookies.Count -lt 1) { throw 'The startup URL did not mint an HTTP session cookie.' }

    $create = Invoke-AcceptanceRpc -Endpoint 'session/create' -Arguments @{ request = @{ cwd = $Cwd } }
    $sessionId = [string](Get-ObjectProperty $create.value 'sessionId')
    if ([string]::IsNullOrWhiteSpace($sessionId)) { throw 'session/create returned no sessionId.' }
    if ($script:WebSession.Cookies.Count -lt 1) { throw 'The RPC session did not negotiate an HTTP cookie.' }
    $report.sessionId = $sessionId
    $report.rpc += [ordered]@{
        endpoint = 'session/create'; rpcId = $create.rpcId; ok = $true
        durationMs = $create.durationMs; sessionId = $sessionId
    }

    $skillsResult = Invoke-AcceptanceRpc -Endpoint 'skills/list' -Arguments @{ request = @{ sessionId = $sessionId } }
    $skillArray = @(Get-ObjectProperty $skillsResult.value 'skills')
    if ($skillArray.Count -eq 0 -and $skillsResult.value -is [System.Array]) { $skillArray = @($skillsResult.value) }
    $requiredSkills = @()
    foreach ($name in @('dsh-auto-upgrade', 'dsh-auto-upgrade-apply')) {
        $matches = @($skillArray | Where-Object { [string](Get-ObjectProperty $_ 'name') -eq $name })
        if ($matches.Count -ne 1) { throw "skills/list must contain exactly one '$name' skill." }
        $skill = $matches[0]
        if ($name -eq 'dsh-auto-upgrade-apply' -and (Get-ObjectProperty $skill 'modelInvocable') -ne $false) {
            throw 'dsh-auto-upgrade-apply must remain modelInvocable=false.'
        }
        $requiredSkills += [ordered]@{
            name = $name
            modelInvocable = [bool](Get-ObjectProperty $skill 'modelInvocable')
        }
    }
    $report.skills = [ordered]@{ total = $skillArray.Count; required = $requiredSkills }
    $report.rpc += [ordered]@{
        endpoint = 'skills/list'; rpcId = $skillsResult.rpcId; ok = $true
        durationMs = $skillsResult.durationMs; summary = $report.skills
    }

    if ($PSBoundParameters.ContainsKey('Provider')) {
        $selection = Invoke-AcceptanceRpc -Endpoint 'session/selectModel' -Arguments @{
            sessionId = $sessionId; provider = $Provider; model = $Model; reasoningEffort = $ReasoningEffort
        }
        $report.modelSelection = [ordered]@{ provider = $Provider; model = $Model; reasoningEffort = $ReasoningEffort }
        $report.rpc += [ordered]@{
            endpoint = 'session/selectModel'; rpcId = $selection.rpcId; ok = $true
            durationMs = $selection.durationMs; summary = $report.modelSelection
        }
    }

    $requestId = [guid]::NewGuid().ToString()
    if ($Scenario -eq 'scan') {
        $reportsPath = Join-Path $EvidenceRoot 'reports'
        $journalPath = Join-Path $EvidenceRoot 'journal.jsonl'
        $beforeReports = Get-DirectoryStates -Path $reportsPath -Filter '*-scan.json'
        # Include any pre-existing Markdown paths so an old sidecar cannot satisfy the test.
        if ([System.IO.Directory]::Exists($reportsPath)) {
            foreach ($item in @(Get-ChildItem -LiteralPath $reportsPath -File -Filter '*-scan.md')) {
                $beforeReports[$item.FullName] = Get-FileState -Path $item.FullName
            }
        }
        $beforeJournalText = if ([System.IO.File]::Exists($journalPath)) {
            [System.IO.File]::ReadAllText($journalPath)
        } else { $null }
        $dshHomeLiteral = ConvertTo-PromptLiteral $DshHome
        $promptText = @"
/dsh-auto-upgrade
This is an explicitly human-approved scan acceptance. Use only DSH_HOME $dshHomeLiteral and run the normal local scan runbook once with -DshHome $dshHomeLiteral and without -Online. Do not install, switch, or restore anything; do not touch Desktop; do not use another evidence root. Return the new scan JSON/Markdown paths and the scan summary after the files and journal entry are actually written.
"@
    }
    else {
        $txnIdLiteral = ConvertTo-PromptLiteral $ExpectedTransactionId
        $txnPathLiteral = ConvertTo-PromptLiteral $TransactionPath
        $stateLiteral = ConvertTo-PromptLiteral $expectedApplyState
        $packagePathLiteral = ConvertTo-PromptLiteral $ExpectedPackageJsonPath
        $versionLiteral = ConvertTo-PromptLiteral $ExpectedVersion
        $promptText = @"
/dsh-auto-upgrade-apply
This is explicit human authorization for only transaction $txnIdLiteral at $txnPathLiteral. Follow the apply runbook for that transaction only. The explicitly expected successful terminal state is $stateLiteral, and $packagePathLiteral must finally contain version $versionLiteral. Perform only the necessary approved Postcheck/Commit steps for this transaction. Do not touch any other transaction or package, do not start or operate Desktop, never bypass a gate, and never manufacture a failure or evidence to fit the expectation. Require genuine tool-ab-v1 suite version 5 evidence. Rolled-back or attention is a failed acceptance, not a successful expected outcome. If the requested outcome cannot be reached safely, stop and report instead of claiming success.
"@
    }

    $prompt = Invoke-AcceptanceRpc -Endpoint 'session/prompt' -Arguments @{
        request = @{
            requestId = $requestId
            sessionId = $sessionId
            mode = 'queue'
            content = @(@{ type = 'text'; text = $promptText })
        }
    }
    $promptSummary = ConvertTo-SafeValue -Value $prompt.value -Depth 5
    $report.rpc += [ordered]@{
        endpoint = 'session/prompt'; rpcId = $prompt.rpcId; requestId = $requestId; ok = $true
        durationMs = $prompt.durationMs; summary = $promptSummary
    }

    if ($Scenario -eq 'scan') {
        $report.evidence = Wait-ForEvidence -Description 'new successful scan reports and append-only scan.end journal evidence' -Probe {
            Get-ScanEvidence -ReportsPath $reportsPath -JournalPath $journalPath `
                -BeforeReports $beforeReports -BeforeJournalText $beforeJournalText
        }
    }
    else {
        $report.evidence = Wait-ForEvidence -Description 'expected apply terminal state, new tool-ab-v1 suite v5 evidence, and expected package version' -Probe {
            Get-ApplyEvidence -TxnPath $TransactionPath -ExpectedTxnId $ExpectedTransactionId `
                -ExpectedState $expectedApplyState -PackagePath $ExpectedPackageJsonPath -Version $ExpectedVersion `
                -AttestationsPath $attestationsPath -BeforeTxnState $beforeTxnState -BeforeAttestations $beforeAttestations
        }
    }
    $report.passed = $true
    $exitCode = 0
}
catch {
    $report.error = Protect-SensitiveText $_.Exception.Message
    $exitCode = 1
}
finally {
    $stopwatch.Stop()
    $report.finishedAt = [DateTimeOffset]::Now.ToString('o')
    $report.durationMs = [long]$stopwatch.ElapsedMilliseconds
    $reportDirectory = Split-Path -Parent $ReportPath
    if (-not [System.IO.Directory]::Exists($reportDirectory)) {
        [void][System.IO.Directory]::CreateDirectory($reportDirectory)
    }
    $json = Protect-SensitiveText ($report | ConvertTo-Json -Depth 20)
    [System.IO.File]::WriteAllText($ReportPath, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    if ($report.passed) {
        Write-Host (Protect-SensitiveText "PASS: $Scenario model-session acceptance; report: $ReportPath")
    }
    else {
        Write-Host (Protect-SensitiveText "FAIL: $($report.error); report: $ReportPath")
    }
}

exit $exitCode
