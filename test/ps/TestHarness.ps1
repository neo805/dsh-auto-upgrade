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
