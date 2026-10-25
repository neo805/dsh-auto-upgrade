# Guard mutation checks: deleting a critical guard must make a focused test fail.
# This is intentionally slower than the other suites but proves the tests are not vacuous.
# Run: pwsh -File test/ps/Mutation.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$sourceRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-mutation-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

function Invoke-MutationTest {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$TestFile,
        [Parameter(Mandatory = $true)][hashtable[]]$Replacements,
        [Parameter(Mandatory = $true)][string]$FailurePattern
    )
    $root = Join-Path $tmp $Name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'scripts') -Destination $root -Recurse
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'test') -Destination $root -Recurse
    foreach ($replacement in $Replacements) {
        $path = Join-Path $root $replacement.File
        $text = [System.IO.File]::ReadAllText($path)
        if (-not $text.Contains($replacement.Old)) {
            throw "mutation '$Name' could not find the guard in $($replacement.File)"
        }
        $text = $text.Replace($replacement.Old, $replacement.New)
        [System.IO.File]::WriteAllText($path, $text)
    }
    $testPath = Join-Path $root (Join-Path 'test\ps' $TestFile)
    $output = & pwsh -NoProfile -File $testPath 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert-True ($code -ne 0) "mutation/${Name}: guarded test turns red"
    Assert-Match $output $FailurePattern "mutation/${Name}: failure is in the expected suite"
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}

try {
    Invoke-MutationTest -Name 'lifecycle-active' -TestFile 'Lifecycle.Tests.ps1' -FailurePattern 'FAIL lifecycle:' -Replacements @(
        @{
            File = 'scripts\Invoke-AutoUpgradeVerify.ps1'
            Old  = 'if (@($lifecycle.problems).Count -gt 0) {'
            New  = 'if ($false) {'
        }
    )

    Invoke-MutationTest -Name 'postcheck-hard-gate' -TestFile 'Evidence.Tests.ps1' -FailurePattern 'FAIL evidence:' -Replacements @(
        @{
            File = 'scripts\Invoke-AutoUpgradeSwitch.ps1'
            Old  = @'
if (-not $health.ok) {
                Write-Result ([ordered]@{
                        ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                        status = 'postcheck-required'
                        error = "Commit requires passed postcheck evidence: $(@($health.problems) -join '; ')"
                    }) 2
            }
'@
            New  = ''
        },
        @{
            File = 'scripts\lib\AutoUpgrade.Transaction.psm1'
            Old  = @'
$health = Test-AutoUpgradePostcheckEvidence -Record $Record
    if (-not $health.ok) {
        throw "commit: postcheck health evidence is not valid: $(@($health.problems) -join '; ')"
    }
'@
            New  = ''
        }
    )

    Invoke-MutationTest -Name 'revert-source-identity' -TestFile 'Revert.Tests.ps1' -FailurePattern 'FAIL revert:' -Replacements @(
        @{
            File = 'scripts\lib\AutoUpgrade.Transaction.psm1'
            Old  = @'
if (-not $ownership.quarantineMatchesBaseOwnership) {
                $problems.Add('source quarantine no longer matches the source base ownership')
            }
'@
            New  = ''
        }
    )

    Invoke-MutationTest -Name 'text-credential-redaction' -TestFile 'Core.Tests.ps1' -FailurePattern 'FAIL core:' -Replacements @(
        @{
            File = 'scripts\lib\AutoUpgrade.Core.psm1'
            Old  = @'
    if ($compact -match '^(?:access|refresh|id|auth|client|api)?token$') { return $true }
'@
            New  = ''
        }
    )
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL mutation: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS mutation: $($script:Assertions) assertions" -ForegroundColor Green
exit 0