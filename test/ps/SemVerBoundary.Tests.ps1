# R14: malformed split comparators must fail closed without rejecting legal whitespace.
# Run: pwsh -File test/ps/SemVerBoundary.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1') -Force

function Test-RangeThrows {
    param([string]$Version, [string]$Range)
    try {
        $null = Test-SemVerRange -Version $Version -Range $Range
        return $false
    } catch {
        return $true
    }
}

try {
    Assert-True (Test-RangeThrows -Version '1.5.0' -Range '> = 1.2.3') 'semver/split-comparator: greater-than split before equals is malformed'
    Assert-True (Test-RangeThrows -Version '1.5.0' -Range '< = 2.0.0') 'semver/split-comparator: less-than split before equals is malformed'
    Assert-True (Test-RangeThrows -Version '1.5.0' -Range '> =1.2.3') 'semver/split-comparator: split operator remains invalid without space before the operand'
    Assert-True (Test-RangeThrows -Version '1.5.0' -Range '< =2.0.0') 'semver/split-comparator: split less-than operator remains invalid without space before the operand'

    Assert-Equal $true (Test-SemVerRange -Version '1.5.0' -Range '>= 1.2.3') 'semver/legal-whitespace: >= with operand whitespace remains valid'
    Assert-Equal $true (Test-SemVerRange -Version '1.5.0' -Range '<= 2.0.0') 'semver/legal-whitespace: <= with operand whitespace remains valid'
    Assert-Equal $true (Test-SemVerRange -Version '1.5.0' -Range '> 1.2.3') 'semver/legal-whitespace: > with operand whitespace remains valid'
    Assert-Equal $true (Test-SemVerRange -Version '1.5.0' -Range '< 2.0.0') 'semver/legal-whitespace: < with operand whitespace remains valid'
    Assert-Equal $true (Test-SemVerRange -Version '1.5.0' -Range '^ 1.2.3') 'semver/legal-whitespace: caret with operand whitespace remains valid'
    Assert-Equal $true (Test-SemVerRange -Version '1.2.5' -Range '~ 1.2.3') 'semver/legal-whitespace: tilde with operand whitespace remains valid'

    $malformed = [pscustomobject]@{
        name = 'demo'; present = $true; installed = '1.0.0'; engines = '> = 1.2.3'; peers = @()
    }
    $badCompat = Test-PluginCompatibility -Dependency $malformed -DshVersion '1.5.0'
    Assert-Equal 'unknown' ([string]$badCompat.gate) 'semver/compatibility: malformed engines never classify as ok'
    Assert-Equal 'invalid-range' ([string]$badCompat.unknownKind) 'semver/compatibility: malformed engines are invalid-range'
    Assert-Match ($badCompat.reasons -join ';') 'cannot be evaluated|unparsable|semver' 'semver/compatibility: the parse failure remains visible'

    $valid = [pscustomobject]@{
        name = 'demo'; present = $true; installed = '1.0.0'; engines = '>= 1.2.3'; peers = @()
    }
    $goodCompat = Test-PluginCompatibility -Dependency $valid -DshVersion '1.5.0'
    Assert-Equal 'ok' ([string]$goodCompat.gate) 'semver/compatibility: legal comparator whitespace remains ok'
} finally {
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL semver-boundary: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS semver-boundary: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
