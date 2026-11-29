# Shared dependency-free assertion harness for the PowerShell test suite.
# Dot-source this file; do not execute it directly.

$script:Failures = [System.Collections.Generic.List[string]]::new()
$script:Assertions = 0

function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    $script:Assertions++
    $e = if ($null -eq $Expected) { '<null>' } else { [string]$Expected }
    $a = if ($null -eq $Actual) { '<null>' } else { [string]$Actual }
    if ($e -cne $a) { $script:Failures.Add("$Name`n  expected: $e`n  actual  : $a") }
}

function Assert-True {
    param([bool]$Condition, [string]$Name)
    $script:Assertions++
    if (-not $Condition) { $script:Failures.Add($Name) }
}

function Assert-Match {
    param([string]$Text, [string]$Pattern, [string]$Name)
    $script:Assertions++
    if ("$Text" -notmatch $Pattern) { $script:Failures.Add("$Name`n  pattern: $Pattern`n  text: $Text") }
}

function Assert-File {
    param([string]$Path, [AllowNull()][string]$Content, [string]$Name)
    $script:Assertions++
    if (-not (Test-Path -LiteralPath $Path)) { $script:Failures.Add("$Name (missing $Path)"); return }
    $actual = (Get-Content -LiteralPath $Path -Raw)
    if ($null -ne $actual) { $actual = $actual.TrimEnd("`r", "`n") }
    if ($null -ne $Content -and $actual -cne $Content) {
        $script:Failures.Add("$Name (content mismatch: got '$actual')")
    }
}

function ConvertTo-ProcessArgument {
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    if ($Value -match '[\s"]') { return '"' + ($Value -replace '"', '\"') + '"' }
    return $Value
}

function New-TestToolProbeMatrix {
    # Minimal, internally consistent pre-change tool A/B matrix for a staged transaction.
    # Callers embed it in the verification report so Promote/Commit can bind the candidate.
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$LivePath,
        [string]$HostIdentity = 'fixture-host',
        [switch]$V2
    )
    $hashA = 'fixture-live-content'
    if (Get-Command Get-ProfileInstallGraphFingerprint -ErrorAction SilentlyContinue) {
        $hashA = [string](Get-ProfileInstallGraphFingerprint -ProfilePath $LivePath).hash
    } elseif (Get-Command Get-ProfileContentFingerprint -ErrorAction SilentlyContinue) {
        $hashA = [string](Get-ProfileContentFingerprint -ProfilePath $LivePath).hash
    }
    $sceneA = [ordered]@{ hostIdentity = "$HostIdentity-a"; candidateHash = $hashA }
    $sceneB = [ordered]@{ hostIdentity = "$HostIdentity-b"; candidateHash = [string]$Record.candidateContentFingerprint }
    $probe = [ordered]@{
        id = 'fixture-smoke'; tool = 'markitdown'; classification = 'pass'; veto = $false
        warningReasons = @(); fixture = 'safe.txt'; durationMsA = 1; durationMsB = 1
        sceneA = $sceneA; sceneB = $sceneB; arguments = [ordered]@{ fixture = 'safe.txt' }
    }
    $summary = [ordered]@{
        total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0
        preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0
    }
    if ($V2) {
        $probe.outcomes = [ordered]@{
            A = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
            B = [ordered]@{ ok = $true; error = $null; resultShape = '{value=String}'; durationMs = 1 }
        }
        return [ordered]@{
            schemaVersion = 2; kind = 'tool-ab-v2'; suiteVersion = 6; completed = $true
            sceneA = $sceneA; sceneB = $sceneB; summary = $summary; probes = @($probe)
        }
    }
    return [ordered]@{
        schemaVersion = 1; kind = 'tool-ab-v1'; sceneA = $sceneA; sceneB = $sceneB
        summary = $summary
        probes = @($probe)
    }
}

function Get-TestReportToolProbe {
    param([Parameter(Mandatory = $true)]$Record)
    $path = [string]$Record.reportPath
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "verification report '$path' is missing"
    }
    $report = Get-JsonFile -Path $path
    $value = if ($report -is [System.Collections.IDictionary]) {
        if ($report.Contains('toolProbe')) { $report['toolProbe'] } else { $null }
    } else {
        $report.PSObject.Properties['toolProbe'].Value
    }
    if ($null -eq $value -or $value -is [string]) { throw 'verification report has no tool matrix' }
    return $value
}

function Invoke-Script {
    param([string[]]$Arguments)
    # Do not capture the child through a pipeline: a detached fake host can inherit
    # the pipe handle and keep Out-String waiting after the script has already exited.
    $token = [guid]::NewGuid().ToString('n')
    $outFile = Join-Path ([System.IO.Path]::GetTempPath()) "au-stdout-$token.txt"
    $errFile = Join-Path ([System.IO.Path]::GetTempPath()) "au-stderr-$token.txt"
    try {
        $argumentLine = (@('-NoProfile', '-File') + @($Arguments | ForEach-Object { ConvertTo-ProcessArgument ([string]$_) })) -join ' '
        $process = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList $argumentLine `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -NoNewWindow
        $process.WaitForExit()
        $stdout = if (Test-Path -LiteralPath $outFile) { Get-Content -LiteralPath $outFile -Raw } else { '' }
        $stderr = if (Test-Path -LiteralPath $errFile) { Get-Content -LiteralPath $errFile -Raw } else { '' }
        $output = (@($stdout, $stderr) -join '') -replace "`r`n", "`n"
        $lines = @($output.Trim() -split "`n")
        $jsonLine = $null
        for ($index = $lines.Count - 1; $index -ge 0; $index--) {
            try {
                $null = $lines[$index] | ConvertFrom-Json
                $jsonLine = $lines[$index]
                break
            } catch { }
        }
        return [pscustomobject]@{
            code = $process.ExitCode
            text = $output
            json = $jsonLine
        }
    }
    finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}
