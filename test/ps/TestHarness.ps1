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

function Invoke-Script {
    param([string[]]$Arguments)
    $output = & pwsh -NoProfile -File @Arguments 2>&1 | Out-String
    return [pscustomobject]@{
        code = $LASTEXITCODE
        text = $output
        json = ($output.Trim() -split "`n" | Select-Object -Last 1)
    }
}
