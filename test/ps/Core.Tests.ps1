# Core function tests for dsh-auto-upgrade (dependency-free assertion harness).
# Run: pwsh -File test/ps/Core.Tests.ps1

$ErrorActionPreference = 'Stop'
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

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1'
if (-not (Test-Path $modulePath)) {
    Write-Host "FAIL: core module not found at $modulePath" -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force

# ---------------------------------------------------------------- canonical json
Assert-Equal '{"a":2,"b":1}' (ConvertTo-CanonicalJson -Value ([ordered]@{ b = 1; a = 2 })) 'canonical: sorted keys'
Assert-Equal '{"a":1,"b":2}' (ConvertTo-CanonicalJson -Value @{ b = 2; a = 1 }) 'canonical: hashtable sorted'
Assert-Equal '{"a":[1,"x",true,null],"z":{"y":1}}' (
    ConvertTo-CanonicalJson -Value ([ordered]@{ z = [ordered]@{ y = 1 }; a = @(1, 'x', $true, $null) })
) 'canonical: nested + array'
Assert-Equal '"he said \"hi\""' (ConvertTo-CanonicalJson -Value 'he said "hi"') 'canonical: quote escaping'
Assert-Equal '"a\nb"' (ConvertTo-CanonicalJson -Value "a`nb") 'canonical: newline escaping'
Assert-Equal '1.5' (ConvertTo-CanonicalJson -Value 1.5) 'canonical: decimal'
Assert-Equal '2' (ConvertTo-CanonicalJson -Value 2) 'canonical: integer'
Assert-Equal '[]' (ConvertTo-CanonicalJson -Value @()) 'canonical: empty array'
Assert-Equal '{}' (ConvertTo-CanonicalJson -Value @{}) 'canonical: empty object'

# ---------------------------------------------------------------- hashing
Assert-Equal 'e3b0c442' (Get-ShortHash -Text '' -Length 8) 'hash: empty string sha256 prefix'
$h1 = Get-ShortHash -Text 'abc'
$h2 = Get-ShortHash -Text 'abc'
Assert-Equal $h1 $h2 'hash: deterministic'
Assert-Equal 12 $h1.Length 'hash: default length 12'
Assert-True (($h1 -match '^[0-9a-f]+$')) 'hash: lowercase hex only'

# ---------------------------------------------------------------- semver
Assert-Equal 0 (Compare-SemVer -Left '0.2.1-rc.2' -Right '0.2.1-rc.2') 'semver: equal'
Assert-Equal -1 (Compare-SemVer -Left '0.2.1-rc.1' -Right '0.2.1-rc.2') 'semver: rc ordering'
Assert-Equal -1 (Compare-SemVer -Left '0.2.1-rc.2' -Right '0.2.1') 'semver: prerelease below release'
Assert-Equal -1 (Compare-SemVer -Left '0.2.1' -Right '0.3.0-0') 'semver: 0.3.0-0 is above 0.2.1'
Assert-Equal 1 (Compare-SemVer -Left '0.10.0' -Right '0.9.0') 'semver: numeric not lexical'
Assert-Equal -1 (Compare-SemVer -Left '0.2.0-rc.1' -Right '0.2.0-rc.10') 'semver: numeric prerelease'

# ---------------------------------------------------------------- ranges
Assert-True (Test-SemVerRange -Version '0.2.1-rc.2' -Range '>=0.2.0-rc.1 <0.3.0-0') 'range: in range'
Assert-True (-not (Test-SemVerRange -Version '0.3.0-rc.1' -Range '>=0.2.0-rc.1 <0.3.0-0')) 'range: upper bound excluded'
Assert-True (-not (Test-SemVerRange -Version '0.1.9' -Range '>=0.2.0-rc.1 <0.3.0-0')) 'range: lower bound excluded'
Assert-True (Test-SemVerRange -Version '0.2.5' -Range '^0.2.0') 'range: caret'
Assert-True (-not (Test-SemVerRange -Version '0.3.0' -Range '^0.2.0')) 'range: caret upper bound'
Assert-True (Test-SemVerRange -Version '1.2.3' -Range '*') 'range: wildcard'
Assert-True (Test-SemVerRange -Version '1.2.3' -Range '1.2.3') 'range: exact'
Assert-True (-not (Test-SemVerRange -Version '1.2.4' -Range '1.2.3')) 'range: exact mismatch'

# ---------------------------------------------------------------- spec kinds
Assert-Equal 'npm' (Get-PluginSpecKind -Spec '1.2.3') 'spec: bare version'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec '^0.2.0') 'spec: caret'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec 'latest') 'spec: dist tag'
Assert-Equal 'file' (Get-PluginSpecKind -Spec 'file:C:/x/y.tgz') 'spec: file'
Assert-Equal 'link' (Get-PluginSpecKind -Spec 'link:../pkg') 'spec: link'
Assert-Equal 'git' (Get-PluginSpecKind -Spec 'git+https://github.com/a/b.git') 'spec: git url'
Assert-Equal 'git' (Get-PluginSpecKind -Spec 'github:a/b#abc123') 'spec: github shorthand'
Assert-Equal 'unknown' (Get-PluginSpecKind -Spec '') 'spec: empty is unknown'

# ---------------------------------------------------------------- journal
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-test-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    $journal = Join-Path $tmp 'journal.jsonl'
    Add-JournalEntry -Path $journal -Phase 'SCANNING' -Target 'web' -Op 'scan.start' -Ok $true -Detail @{ n = 1 }
    Add-JournalEntry -Path $journal -Phase 'SCANNING' -Target 'web' -Op 'scan.end' -Ok $true
    $read = Read-Journal -Path $journal
    Assert-Equal 2 $read.entries.Count 'journal: two entries'
    Assert-Equal 1 $read.entries[0].seq 'journal: seq starts at 1'
    Assert-Equal 2 $read.entries[1].seq 'journal: seq increments'
    Assert-Equal 0 $read.corrupted 'journal: no corruption'
    Assert-Equal 'scan.end' $read.entries[1].op 'journal: op preserved'

    Add-Content -Path $journal -Value '{not json' -Encoding utf8
    $read2 = Read-Journal -Path $journal
    Assert-Equal 2 $read2.entries.Count 'journal: torn line does not drop entries'
    Assert-Equal 1 $read2.corrupted 'journal: torn line counted'

    $missing = Read-Journal -Path (Join-Path $tmp 'nope.jsonl')
    Assert-Equal 0 $missing.entries.Count 'journal: missing file yields empty'

    # ------------------------------------------------------------ lock
    $lockPath = Join-Path $tmp 'upgrade.lock'
    $lock = Enter-AutoUpgradeLock -Path $lockPath
    Assert-True ($null -ne $lock) 'lock: acquired'
    $second = Enter-AutoUpgradeLock -Path $lockPath
    Assert-True ($null -eq $second) 'lock: second acquire refused'
    Exit-AutoUpgradeLock -Lock $lock
    $third = Enter-AutoUpgradeLock -Path $lockPath
    Assert-True ($null -ne $third) 'lock: re-acquire after release'
    Exit-AutoUpgradeLock -Lock $third

    # ------------------------------------------------------------ atomic write
    $atomic = Join-Path $tmp 'state.json'
    Write-TextAtomic -Path $atomic -Text '{"a":1}'
    Assert-Equal '{"a":1}' (Get-Content -Path $atomic -Raw) 'atomic: content written'
    Write-TextAtomic -Path $atomic -Text '{"a":2}'
    Assert-Equal '{"a":2}' (Get-Content -Path $atomic -Raw) 'atomic: overwrite'
    Assert-True (-not (Test-Path "$atomic.tmp")) 'atomic: temp file cleaned'

    # ------------------------------------------------------------ snapshot id
    $sid = New-SnapshotId -Profile 'web' -Now '2026-10-18T21:00:00+08:00' -ManifestJson '{"a":1}'
    Assert-True ($sid -match '^web\.\d{14}-[0-9a-f]{8}$') "snapshot id shape: $sid"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- result
if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL core: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS core: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
