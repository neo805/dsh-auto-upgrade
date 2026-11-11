# Core function tests for dsh-auto-upgrade (dependency-free assertion harness).
# Run: pwsh -File test/ps/Core.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

function Get-RangeResult {
    param([string]$Version, [string]$Range)
    try { return Test-SemVerRange -Version $Version -Range $Range } catch { return '__THREW__' }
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
Assert-Equal '42' (ConvertTo-CanonicalJson -Value ([uint16]42)) 'canonical: uint16 stays a JSON number'
Assert-Equal '255' (ConvertTo-CanonicalJson -Value ([byte]255)) 'canonical: byte stays a JSON number'
Assert-Equal '79228162514264337593543950335' (
    ConvertTo-CanonicalJson -Value ([decimal]::MaxValue)
) 'canonical: decimal maximum keeps full precision'
foreach ($nonFinite in @([double]::NaN, [double]::PositiveInfinity, [single]::NegativeInfinity)) {
    $nonFiniteError = $null
    try { $null = ConvertTo-CanonicalJson -Value $nonFinite } catch { $nonFiniteError = $_.Exception.Message }
    Assert-True ($null -ne $nonFiniteError) "canonical: non-finite '$nonFinite' is rejected instead of emitting invalid JSON"
}
Assert-Equal '[]' (ConvertTo-CanonicalJson -Value @()) 'canonical: empty array'
Assert-Equal '{}' (ConvertTo-CanonicalJson -Value @{}) 'canonical: empty object'

# ---------------------------------------------------------------- safe projection
$safeShape = ConvertTo-AutoUpgradeSafeValue -Value ([ordered]@{ empty = @(); one = @('x'); two = @('a', 'b') })
Assert-Equal '{"empty":[],"one":["x"],"two":["a","b"]}' (ConvertTo-CanonicalJson -Value $safeShape) 'safe-value: empty and single-item arrays stay arrays'
$userinfoSafe = ConvertTo-AutoUpgradeSafeText -Text 'https://user:demo-secret@example.invalid/repo.git'
Assert-True ($userinfoSafe -notmatch 'demo-secret|user:') 'redaction: URL userinfo credentials are removed'
Assert-Match $userinfoSafe '\[REDACTED\]@example\.invalid/repo\.git' 'redaction: URL host remains useful'
$spacedUserSafe = ConvertTo-AutoUpgradeSafeText -Text 'C:\Users\John Doe\private\demo.tgz'
Assert-True ($spacedUserSafe -notmatch 'John Doe|Doe\\private') 'redaction: spaced foreign user path is fully removed'
Assert-Match $spacedUserSafe '\$HOME\\private\\demo\.tgz' 'redaction: path suffix remains readable'
$forwardUserSafe = ConvertTo-AutoUpgradeSafeText -Text 'file:C:/Users/John Doe/private/demo.tgz'
Assert-True ($forwardUserSafe -notmatch 'John Doe|Doe/private') 'redaction: forward-slash spaced user path is fully removed'
Assert-Match $forwardUserSafe '\$HOME/private/demo\.tgz' 'redaction: forward-slash suffix remains readable'
$endUserSafe = ConvertTo-AutoUpgradeSafeText -Text 'failed at C:\Users\John Doe'
Assert-True ($endUserSafe -notmatch 'John Doe|Doe') 'redaction: spaced user path at end of text is fully removed'
$endUnixSafe = ConvertTo-AutoUpgradeSafeText -Text 'failed at /home/Jane Doe'
Assert-True ($endUnixSafe -notmatch 'Jane Doe|Doe') 'redaction: Unix spaced user path at end of text is fully removed'
$structuredSecret = ConvertTo-AutoUpgradeSafeValue -Value ([ordered]@{
        token = 'top-secret'; nested = [ordered]@{ clientSecret = 'nested-secret' }
        list = @([ordered]@{ password = 'list-secret' }); json = '{"token":"json-secret"}'
    })
$structuredJson = ConvertTo-CanonicalJson -Value $structuredSecret
Assert-True ($structuredJson -notmatch 'top-secret|nested-secret|list-secret|json-secret') 'redaction: structured credential values are removed'
Assert-True ([bool](Test-AutoUpgradeSensitiveKey -Name 'clientSecret')) 'redaction: camelCase credential key is recognised'
Assert-True ([bool](Test-AutoUpgradeSensitiveKey -Name 'sessionToken')) 'redaction: sessionToken is recognised'
Assert-True ([bool](Test-AutoUpgradeSensitiveKey -Name 'privateKey')) 'redaction: privateKey is recognised'
Assert-True ([bool](Test-AutoUpgradeSensitiveKey -Name 'secretAccessKey')) 'redaction: secretAccessKey is recognised'
Assert-True ([bool](Test-AutoUpgradeSensitiveKey -Name 'passphrase')) 'redaction: passphrase is recognised'
Assert-True (-not [bool](Test-AutoUpgradeSensitiveKey -Name 'publicKey')) 'redaction: publicKey is not treated as a secret'
Assert-True (-not [bool](Test-AutoUpgradeSensitiveKey -Name 'tokenCount')) 'redaction: ordinary key is not over-redacted'
$extendedStructuredSecret = ConvertTo-AutoUpgradeSafeValue -Value ([ordered]@{
        sessionToken = 'dummy-session-token'
        privateKey = 'dummy-private-key'
        nested = [ordered]@{ secretAccessKey = 'dummy-secret-access-key'; passphrase = 'dummy-passphrase' }
    })
$extendedStructuredJson = ConvertTo-CanonicalJson -Value $extendedStructuredSecret
Assert-True ($extendedStructuredJson -notmatch 'dummy-session-token|dummy-private-key|dummy-secret-access-key|dummy-passphrase') 'redaction: extended structured credential keys are removed'
$compositeSecretCases = @(
    @{ Text = '{"accessToken":"dummy-access-token"}'; Secret = 'dummy-access-token'; Name = 'quoted accessToken' }
    @{ Text = '{"clientSecret":"dummy-client-secret"}'; Secret = 'dummy-client-secret'; Name = 'quoted clientSecret' }
    @{ Text = '{"refresh_token":"dummy-refresh-token"}'; Secret = 'dummy-refresh-token'; Name = 'quoted refresh_token' }
    @{ Text = '{"sessionToken":"dummy-session-json-token"}'; Secret = 'dummy-session-json-token'; Name = 'quoted sessionToken' }
    @{ Text = '{"privateKey":"dummy-private-json-key"}'; Secret = 'dummy-private-json-key'; Name = 'quoted privateKey' }
    @{ Text = 'accessToken=dummy-assignment-token'; Secret = 'dummy-assignment-token'; Name = 'assigned accessToken' }
    @{ Text = 'sessionToken=dummy-session-assignment'; Secret = 'dummy-session-assignment'; Name = 'assigned sessionToken' }
    @{ Text = 'https://example.invalid/cb?sessionToken=dummy-query-session&x=1'; Secret = 'dummy-query-session'; Name = 'query sessionToken' }
    @{ Text = 'https://example.invalid/?access_token=dummy-query-token&x=1'; Secret = 'dummy-query-token'; Name = 'query access_token' }
    @{ Text = 'client_secret: dummy-colon-secret'; Secret = 'dummy-colon-secret'; Name = 'colon client_secret' }
)
foreach ($case in $compositeSecretCases) {
    $safeText = ConvertTo-AutoUpgradeSafeText -Text $case.Text
    Assert-True ($safeText -notmatch [regex]::Escape($case.Secret)) "redaction: $($case.Name) value is removed"
    Assert-Match $safeText '\[REDACTED\]' "redaction: $($case.Name) leaves a marker"
}
$ordinaryText = ConvertTo-AutoUpgradeSafeText -Text 'tokenCount=42'
Assert-Match $ordinaryText '42' 'redaction: ordinary tokenCount text is preserved'
$queryTail = ConvertTo-AutoUpgradeSafeText -Text 'https://example.invalid/?access_token=dummy-query-token&x=1'
Assert-Match $queryTail '&x=1' 'redaction: unrelated query parameters survive'

$jsonScalarSecretCases = @(
    @{ Text = '{"token":123456}'; Secret = '123456'; Name = 'numeric token' }
    @{ Text = 'prefix {"clientSecret":987654} suffix'; Secret = '987654'; Name = 'embedded numeric clientSecret' }
    @{ Text = '{"refresh_token":true}'; Secret = '"refresh_token":true'; Name = 'boolean refresh_token' }
    @{ Text = '{"password":null}'; Secret = '"password":null'; Name = 'null password' }
)
foreach ($case in $jsonScalarSecretCases) {
    $safeText = ConvertTo-AutoUpgradeSafeText -Text $case.Text
    Assert-True ($safeText -notmatch [regex]::Escape($case.Secret)) "redaction: $($case.Name) value is removed"
    Assert-Match $safeText '"\[REDACTED\]"' "redaction: $($case.Name) leaves a JSON string marker"
}
$unixSpacedSuffix = ConvertTo-AutoUpgradeSafeText -Text '/home/Jane Doe/private/demo.tgz'
Assert-True ($unixSpacedSuffix -notmatch 'Jane Doe|Doe/private') 'redaction: Unix spaced user path with suffix is fully removed'
Assert-Match $unixSpacedSuffix '^\$HOME/private/demo\.tgz$' 'redaction: Unix spaced path keeps the suffix and separator'
$unixSpacedFile = ConvertTo-AutoUpgradeSafeText -Text 'file:/Users/Jane Doe/private/demo.tgz'
Assert-True ($unixSpacedFile -notmatch 'Jane Doe|Doe/private') 'redaction: Unix file URI spaced path is fully removed'
Assert-Match $unixSpacedFile '^file:\$HOME/private/demo\.tgz$' 'redaction: Unix file URI keeps its prefix'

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
Assert-True (Test-SemVerRange -Version '0.2.0-rc.1' -Range '>=0.2.0-rc.1 <0.3.0-0') 'range: exact minimum prerelease is included'
Assert-True (-not (Test-SemVerRange -Version '0.2.0-rc.0' -Range '>=0.2.0-rc.1 <0.3.0-0')) 'range: one prerelease below minimum is excluded'
Assert-True (Test-SemVerRange -Version '0.2.2-alpha.2' -Range '>=0.2.0-rc.1 <0.3.0-0') 'range: later DSH alpha satisfies the declared host interval'
Assert-True (Test-SemVerRange -Version '0.2.2-rc.1' -Range '>=0.2.0-rc.1 <0.3.0-0') 'range: DSH 0.2.2 rc satisfies the declared host interval'
Assert-True (Test-SemVerRange -Version '0.2.1' -Range '>=0.2.0-rc.1 <0.3.0-0') 'range: stable releases inside the interval remain supported'
Assert-True (Test-SemVerRange -Version '0.2.5' -Range '^0.2.0') 'range: caret'
Assert-True (-not (Test-SemVerRange -Version '0.3.0' -Range '^0.2.0')) 'range: caret upper bound'
Assert-True (Test-SemVerRange -Version '1.2.3' -Range '*') 'range: wildcard'
Assert-True (Test-SemVerRange -Version '1.2.3' -Range '1.2.3') 'range: exact'
Assert-True (-not (Test-SemVerRange -Version '1.2.4' -Range '1.2.3')) 'range: exact mismatch'
Assert-True (Get-RangeResult '0.2.1-rc.2' '~0.2.0') 'range: tilde includes patch'
Assert-True (-not (Get-RangeResult '0.3.1-rc.1' '~0.2.0')) 'range: tilde upper bound'
Assert-True (Get-RangeResult '0.2.1-rc.2' '0.2.x') 'range: x-range includes patch'
Assert-True (Get-RangeResult '0.2.0-rc.1' '0.2.x') 'range: x-range includes lower-bound prerelease'
Assert-True (Get-RangeResult '1.2.0-rc.1' '~1.2') 'range: partial tilde includes lower-bound prerelease'
Assert-True (-not (Get-RangeResult '0.3.1-rc.1' '0.2.x')) 'range: x-range upper bound'
Assert-True (Get-RangeResult '2.3.5' '1.2 - 2.3') 'range: hyphen partial upper'
Assert-True (-not (Get-RangeResult '2.4.0-rc.1' '1.2 - 2.3')) 'range: hyphen excludes next line prerelease'
$partialComparatorCases = @(
    @{ Range = '>=1.2'; Included = @('1.2.0', '1.2.3', '1.2.9', '1.3.0', '1.9.9', '2.0.0'); Excluded = @('1.1.9') }
    @{ Range = '>1.2'; Included = @('1.3.0', '1.9.9', '2.0.0'); Excluded = @('1.1.9', '1.2.0', '1.2.3', '1.2.9') }
    @{ Range = '<=1.2'; Included = @('1.1.9', '1.2.0', '1.2.3', '1.2.9'); Excluded = @('1.3.0', '1.9.9', '2.0.0') }
    @{ Range = '<1.2'; Included = @('1.1.9'); Excluded = @('1.2.0', '1.2.3', '1.3.0', '2.0.0') }
    @{ Range = '>=1'; Included = @('1.1.9', '1.2.0', '1.3.0', '1.9.9', '2.0.0'); Excluded = @() }
    @{ Range = '>1'; Included = @('2.0.0'); Excluded = @('1.1.9', '1.2.9', '1.9.9') }
    @{ Range = '<=1'; Included = @('1.1.9', '1.2.0', '1.3.0', '1.9.9'); Excluded = @('2.0.0') }
    @{ Range = '<1'; Included = @(); Excluded = @('1.0.0', '1.1.9', '2.0.0') }
)
foreach ($case in $partialComparatorCases) {
    foreach ($version in $case.Included) {
        Assert-Equal $true (Get-RangeResult $version $case.Range) "range-partial: $version satisfies $($case.Range)"
    }
    foreach ($version in $case.Excluded) {
        Assert-Equal $false (Get-RangeResult $version $case.Range) "range-partial: $version does not satisfy $($case.Range)"
    }
}
Assert-Equal $true (Get-RangeResult '1.2.0-rc.1' '>=1.2') 'range-partial-prerelease: >=1.2 includes the lower release prerelease'
Assert-Equal $true (Get-RangeResult '1.3.0-rc.1' '>1.2') 'range-partial-prerelease: >1.2 starts below the next release'
Assert-Equal $false (Get-RangeResult '1.3.0-rc.1' '<=1.2') 'range-partial-prerelease: <=1.2 stops below the next release'
Assert-Equal $false (Get-RangeResult '1.2.0-rc.1' '<1.2') 'range-partial-prerelease: <1.2 excludes the lower release prerelease'
Assert-Equal $true (Get-RangeResult '1.0.0-rc.1' '>=1') 'range-partial-prerelease: >=1 starts at the lower release prerelease'
Assert-Equal $true (Get-RangeResult '2.0.0-rc.1' '>1') 'range-partial-prerelease: >1 starts below the next major release'
Assert-Equal $false (Get-RangeResult '1.0.0-rc.1' '<1') 'range-partial-prerelease: <1 excludes the release prerelease'
Assert-True (Get-RangeResult '1.2.3' '>=1.2.3 <2.0.0 || >=3.0.0') 'range: OR alternatives'
Assert-True (Get-RangeResult '3.1.0' '>=1.2.3 <2.0.0 || >=3.0.0') 'range: second OR alternative'
Assert-Equal '__THREW__' (Get-RangeResult '0.2.1-rc.2' 'not-a-range') 'range: invalid input is rejected, not accepted'

# Full versions must be as strict as range parsing.
foreach ($invalidVersion in @('01.0.0', '1.0.0-01', '1.0.0-alpha..1', '1.0.0-', '1.0.0+meta..1')) {
    Assert-Equal $null (ConvertTo-SemVer -Version $invalidVersion) "semver-strict: rejects '$invalidVersion'"
}
Assert-True ($null -ne (ConvertTo-SemVer -Version '1.0.0-alpha.1+build.2')) 'semver-strict: valid prerelease/build remains accepted'
$longPreLeft = '1.0.0-123456789012345678901234567890'
$longPreRight = '1.0.0-123456789012345678901234567889'
$longCompare = try { Compare-SemVer -Left $longPreLeft -Right $longPreRight } catch { "threw: $($_.Exception.Message)" }
Assert-Equal 1 $longCompare 'semver-strict: long numeric prerelease compares without int64 overflow'

# compatibility must fail closed when a declaration cannot be evaluated
$badRange = Test-PluginCompatibility -Dependency ([pscustomobject]@{ present = $true; engines = 'not-a-range'; peers = @() }) -DshVersion '0.2.1-rc.2'
Assert-Equal 'unknown' $badRange.gate 'compat: invalid range is unknown'
Assert-Equal 'invalid-range' $badRange.unknownKind 'compat: invalid range has a specific unknown kind'
Assert-True ($badRange.reasons.Count -gt 0) 'compat: invalid range explains why unknown'
$undeclared = Test-PluginCompatibility -Dependency ([pscustomobject]@{ present = $true; engines = $null; peers = @() }) -DshVersion '0.2.1-rc.2'
Assert-Equal 'no-declaration' $undeclared.unknownKind 'compat: no declaration has its own unknown kind'
$hostUnknown = Test-PluginCompatibility -Dependency ([pscustomobject]@{ present = $true; engines = '^0.2.0'; peers = @() }) -DshVersion $null
Assert-Equal 'host-unknown' $hostUnknown.unknownKind 'compat: missing host has its own unknown kind'
$unresolvedPeer = Test-PluginCompatibility -Dependency ([pscustomobject]@{
        present = $true; engines = $null; peers = @([pscustomobject]@{ name = '@deepseek-ai/dsh-missing'; range = '*'; resolved = $null })
    }) -DshVersion '0.2.1-rc.2'
Assert-Equal 'peer-unresolved' $unresolvedPeer.unknownKind 'compat: unresolved peer has its own unknown kind'
$tildeMismatch = Test-PluginCompatibility -Dependency ([pscustomobject]@{ present = $true; engines = '~0.2.0'; peers = @() }) -DshVersion '0.3.1-rc.1'
Assert-Equal 'version-mismatch' $tildeMismatch.gate 'compat: supported tilde range is evaluated'

# ---------------------------------------------------------------- spec kinds
Assert-Equal 'npm' (Get-PluginSpecKind -Spec '1.2.3') 'spec: bare version'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec '^0.2.0') 'spec: caret'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec '1.2.x') 'spec: x-range'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec '1.x') 'spec: partial x-range'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec '1.2.3 - 2.0.0') 'spec: hyphen range'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec 'latest') 'spec: dist tag'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec 'stable') 'spec: custom npm dist tag'
Assert-Equal 'npm' (Get-PluginSpecKind -Spec 'team-lts.2026') 'spec: dotted team dist tag'
Assert-Equal 'file' (Get-PluginSpecKind -Spec 'file:C:/x/y.tgz') 'spec: file'
Assert-Equal 'unknown' (Get-PluginSpecKind -Spec './local/path') 'spec: unsupported relative path stays unknown'
Assert-Equal 'unknown' (Get-PluginSpecKind -Spec 'bad tag') 'spec: invalid whitespace token stays unknown'
Assert-Equal 'link' (Get-PluginSpecKind -Spec 'link:../pkg') 'spec: link'
Assert-Equal 'git' (Get-PluginSpecKind -Spec 'git+https://github.com/a/b.git') 'spec: git url'
Assert-Equal 'git' (Get-PluginSpecKind -Spec 'github:a/b#abc123') 'spec: github shorthand'
Assert-Equal 'unknown' (Get-PluginSpecKind -Spec '') 'spec: empty is unknown'

# ------------------------------------------------------- redaction ordering
# TEMP is normally below USERPROFILE on Windows. The more specific TEMP
# projection must win over HOME, in both native and forward-slash forms.
$oldTemp = $env:TEMP
$oldTmp = $env:TMP
try {
    $userProfile = [Environment]::GetFolderPath('UserProfile')
    $tempRoot = Join-Path $userProfile 'AppData\Local\Temp'
    $env:TEMP = $tempRoot
    $env:TMP = $tempRoot
    $native = ConvertTo-AutoUpgradeSafeText -Text (Join-Path $tempRoot 'child\secret.txt') -DshHome 'C:\dsh-home'
    $forward = ConvertTo-AutoUpgradeSafeText -Text (($tempRoot -replace '\\', '/') + '/child/secret.txt') -DshHome 'C:\dsh-home'
    Assert-Equal '$TEMP\child\secret.txt' $native 'redaction: TEMP below USERPROFILE is not degraded to HOME'
    Assert-Equal '$TEMP/child/secret.txt' $forward 'redaction: TEMP replacement also covers forward-slash diagnostics'
    Assert-True (-not ($native -like '*$HOME*')) 'redaction: native TEMP path does not leak through HOME'
    Assert-True (-not ($forward -like '*$HOME*')) 'redaction: forward TEMP path does not leak through HOME'
}
finally {
    $env:TEMP = $oldTemp
    $env:TMP = $oldTmp
}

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

    $damagedJournal = Join-Path $tmp 'damaged.jsonl'
    Set-Content -LiteralPath $damagedJournal -Value @('{"seq":5,"op":"old"}', '{"op":"missing-seq"}', '{torn') -Encoding utf8
    Add-JournalEntry -Path $damagedJournal -Phase 'SCANNING' -Target 'web' -Op 'after-damage' -Ok $true
    $afterDamage = Read-Journal -Path $damagedJournal
    Assert-Equal 6 $afterDamage.entries[-1].seq 'journal: append uses maximum valid seq after damage'
    $sparseJournal = Join-Path $tmp 'sparse.jsonl'
    Set-Content -LiteralPath $sparseJournal -Value @('{"seq":10,"op":"ten"}', '{"seq":3,"op":"three"}') -Encoding utf8
    Add-JournalEntry -Path $sparseJournal -Phase 'SCANNING' -Target 'web' -Op 'sparse' -Ok $true
    $afterSparse = Read-Journal -Path $sparseJournal
    Assert-Equal 11 $afterSparse.entries[-1].seq 'journal: append follows the highest historical seq'

    $nonNumericJournal = Join-Path $tmp 'nonseq.jsonl'
    Set-Content -LiteralPath $nonNumericJournal -Value @('{"seq":1,"op":"ok"}', '{"seq":"abc","op":"bad"}') -Encoding utf8
    $nonNumericError = $null
    try { $nonNumericRead = Read-Journal -Path $nonNumericJournal } catch { $nonNumericError = $_.Exception.Message }
    Assert-Equal $null $nonNumericError 'journal: non-numeric seq is not fatal'
    if ($null -eq $nonNumericError) {
        Assert-Equal 1 $nonNumericRead.entries.Count 'journal: valid rows survive a bad seq'
        Assert-Equal 1 $nonNumericRead.corrupted 'journal: non-numeric seq is counted as corruption'
    }

    $batchJournal = Join-Path $tmp 'batch.jsonl'
    $batchError = $null
    try {
        $null = Add-JournalEntries -Path $batchJournal -Entries @(
            [ordered]@{ Phase = 'RETENTION'; Target = 'snapshot'; Op = 'retention.delete'; Ok = $true; Detail = @{ n = 1 } }
            [ordered]@{ Phase = 'RETENTION'; Target = 'snapshot'; Op = 'retention.delete'; Ok = $false; Detail = @{ n = 2 } }
            [ordered]@{ Phase = 'RETENTION'; Target = 'snapshot'; Op = 'retention.delete'; Ok = $true; Detail = @{ n = 3 } }
        )
    } catch { $batchError = $_.Exception.Message }
    Assert-Equal $null $batchError 'journal: batch append is available'
    if ($null -eq $batchError) {
        $batchRead = Read-Journal -Path $batchJournal
        Assert-Equal 3 $batchRead.entries.Count 'journal: batch writes every entry'
        Assert-Equal 1 $batchRead.entries[0].seq 'journal: batch starts at one'
        Assert-Equal 3 $batchRead.entries[2].seq 'journal: batch assigns contiguous seq values'
        Assert-Equal $false $batchRead.entries[1].ok 'journal: batch preserves result status'
    }

    $secureHome = Join-Path $tmp 'secure-home'
    $secureJournal = Join-Path $secureHome 'auto-upgrade\journal.jsonl'
    Add-JournalEntry -Path $secureJournal -Phase 'CANDIDATE' -Target 'web' -Op 'test.secret' -Ok $false `
        -Detail @{ error = "password=journal-dummy-secret under $secureHome\shadow" }
    $secureText = Get-Content -LiteralPath $secureJournal -Raw
    Assert-True ($secureText -notmatch 'journal-dummy-secret') 'journal: credential values are redacted'
    Assert-Match $secureText '\[REDACTED\]' 'journal: redaction marker is persisted'
    Assert-True ($secureText -notmatch [regex]::Escape($secureHome)) 'journal: DSH_HOME is replaced'
    Assert-Match $secureText '\$DSH_HOME' 'journal: placeholder is persisted'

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
    Assert-True ($sid -match '^web\.\d{17}-[0-9a-f]{8}$') "snapshot id uses UTC milliseconds: $sid"
    $sidFold1 = New-SnapshotId -Profile 'web' -Now '2026-11-01T01:15:00-07:00' -ManifestJson '{"a":1}'
    $sidFold2 = New-SnapshotId -Profile 'web' -Now '2026-11-01T01:15:00-08:00' -ManifestJson '{"a":1}'
    Assert-True ($sidFold1 -ne $sidFold2) 'snapshot id: DST fold instants do not collide'

    # ------------------------------------------------------------ deterministic candidate content
    $fingerprintDir = Join-Path $tmp 'fingerprint-culture'
    New-Item -ItemType Directory -Force -Path $fingerprintDir | Out-Null
    Set-Content -LiteralPath (Join-Path $fingerprintDir 'z.txt') -Value 'z' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $fingerprintDir 'ä.txt') -Value 'a-umlaut' -Encoding utf8
    $savedCulture = [System.Globalization.CultureInfo]::CurrentCulture
    try {
        [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('en-US')
        $fpEn = Get-ProfileContentFingerprint -ProfilePath $fingerprintDir
        [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('sv-SE')
        $fpSv = Get-ProfileContentFingerprint -ProfilePath $fingerprintDir
    } finally {
        [System.Globalization.CultureInfo]::CurrentCulture = $savedCulture
    }
    Assert-Equal $fpEn.hash $fpSv.hash 'fingerprint: candidate content hash is culture-independent'
    Assert-Equal 2 $fpEn.fileCount 'fingerprint: candidate file count'
    $profileContent = Get-ProfileContentFingerprint -ProfilePath $fingerprintDir
    Assert-Equal 'candidate-content-v2' ([string]$profileContent.algorithm) 'fingerprint: candidate content algorithm is v2'

    # ------------------------------------------------------------ portable host resolution
    # A scan of a portable home must use that home's runtime, not an unrelated global install.
    $portableHome = Join-Path $tmp 'portable-home'
    $portableHost = Join-Path $portableHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node\node_modules'
    $portableDsh = Join-Path $portableHost '@deepseek-ai\dsh'
    $portablePeer = Join-Path $portableHost '@deepseek-ai\dsh-fixture-peer'
    $profileDir = Join-Path $portableHome 'profiles\demo'
    $pluginDir = Join-Path $profileDir 'node_modules\demo-plugin'
    New-Item -ItemType Directory -Force -Path $portableDsh, $portablePeer, $pluginDir | Out-Null
    Set-Content -LiteralPath (Join-Path $portableDsh 'package.json') -Value '{"name":"@deepseek-ai/dsh","version":"9.9.9"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $portablePeer 'package.json') -Value '{"name":"@deepseek-ai/dsh-fixture-peer","version":"9.9.9"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $profileDir 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $pluginDir 'package.json') -Value '{"name":"demo-plugin","version":"1.0.0","peerDependencies":{"@deepseek-ai/dsh-fixture-peer":"*"}}' -Encoding utf8

    $resolved = Get-DshVersion -DshHome $portableHome
    Assert-Equal '9.9.9' $resolved.version 'host: portable runtime wins over ambient global install'
    $deps = @(Get-ProfileDependencies -DshHome $portableHome -Profile demo)
    Assert-Equal 1 $deps.Count 'host: fixture dependency found'
    Assert-Equal '9.9.9' $deps[0].peers[0].resolved 'host: peer resolves from the portable runtime'
    $installation = Get-DshInstallation -DshHome $portableHome
    $depsWithInstallation = @(Get-ProfileDependencies -DshHome $portableHome -Profile demo -Installation $installation)
    Assert-Equal '9.9.9' $depsWithInstallation[0].peers[0].resolved 'host: caller-supplied installation descriptor is reused'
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
