# R13 input-boundary regressions: composite credential text and YAML document markers.
# Run: pwsh -File test/ps/InputBoundary.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Gates.psm1') -Force
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-input-boundary-' + [guid]::NewGuid().ToString('n'))

try {
    # Generic assignment must not redact only the first token and leave the credential tail.
    # Embedded JSON must use the same quoted-key grammar and sensitive-key decision as full JSON.
    $cases = @(
        @{ Name = 'authorization'; Text = 'Authorization: Bearer dummy-authorization-secret'; Sentinels = @('dummy-authorization-secret') }
        @{ Name = 'proxy-authorization'; Text = 'Proxy-Authorization: Basic dummy-proxy-secret'; Sentinels = @('dummy-proxy-secret') }
        @{ Name = 'cookie'; Text = 'Cookie: session=dummy-cookie-first; refresh=dummy-cookie-second'; Sentinels = @('dummy-cookie-first', 'dummy-cookie-second') }
        @{ Name = 'set-cookie'; Text = 'Set-Cookie: session=dummy-set-cookie-first; refresh=dummy-set-cookie-second'; Sentinels = @('dummy-set-cookie-first', 'dummy-set-cookie-second') }
        @{ Name = 'embedded-spaced-key'; Text = 'prefix {"api key":"dummy-spaced-json-secret"} suffix'; Sentinels = @('dummy-spaced-json-secret') }
        @{ Name = 'embedded-escaped-key'; Text = ('prefix {"api' + ([char]92) + 'u004bey":"dummy-escaped-json-secret"} suffix'); Sentinels = @('dummy-escaped-json-secret') }
    )
    foreach ($case in $cases) {
        $safe = ConvertTo-AutoUpgradeSafeText -Text $case.Text
        foreach ($sentinel in $case.Sentinels) {
            Assert-True ($safe -notmatch [regex]::Escape($sentinel)) "redaction/$($case.Name): credential sentinel '$sentinel' is absent"
        }
        Assert-Match $safe '\[REDACTED\]' "redaction/$($case.Name): replacement is explicit"
    }

    $multiline = "Authorization: Bearer dummy-multiline-secret`nordinary=keep-this-line"
    $safeMultiline = ConvertTo-AutoUpgradeSafeText -Text $multiline
    Assert-True ($safeMultiline -notmatch 'dummy-multiline-secret') 'redaction/multiline: header value is fully redacted'
    Assert-Match $safeMultiline 'ordinary=keep-this-line' 'redaction/multiline: the following line is preserved'

    $ordinary = 'tokenCount=42; publicKey=dummy-public-key'
    $safeOrdinary = ConvertTo-AutoUpgradeSafeText -Text $ordinary
    Assert-Match $safeOrdinary 'tokenCount=42' 'redaction/control: tokenCount remains readable'
    Assert-Match $safeOrdinary 'dummy-public-key' 'redaction/control: publicKey remains readable'

    # Prove at least one real persistence landing, not only the pure projection.
    $journal = Join-Path $tmp 'auto-upgrade\journal.jsonl'
    $raw = ($cases.Text -join "`n") + "`nordinary=keep-this-line"
    Add-JournalEntry -Path $journal -Phase 'SCANNING' -Target 'demo' -Op 'test.r13-input' -Detail @{ error = $raw }
    $journalText = Get-Content -LiteralPath $journal -Raw
    foreach ($case in $cases) {
        foreach ($sentinel in $case.Sentinels) {
            Assert-True ($journalText -notmatch [regex]::Escape($sentinel)) "redaction-journal/$($case.Name): sentinel '$sentinel' is not persisted"
        }
    }
    Assert-Match $journalText 'ordinary=keep-this-line' 'redaction-journal: unrelated text survives'

    # A single document-start marker is valid; the same marker after sequence content starts
    # a second document and must fail even though later lines look like a valid sequence.
    $env:FAKE_DUMP_OUTPUT = 'document-start'
    try {
        $documentStart = Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp
    } finally {
        Remove-Item Env:FAKE_DUMP_OUTPUT -ErrorAction SilentlyContinue
    }
    Assert-True $documentStart.ok "dump/document-start: one leading marker remains valid ($($documentStart.error))"

    $env:FAKE_DUMP_OUTPUT = 'two-documents-after-content'
    try {
        $centralMarker = Invoke-DumpGate -DshCommand $stub -Profile demo -DshHome $tmp
    } finally {
        Remove-Item Env:FAKE_DUMP_OUTPUT -ErrorAction SilentlyContinue
    }
    Assert-True (-not $centralMarker.ok) 'dump/central-marker: sequence content followed by --- is rejected'
    Assert-Match ([string]$centralMarker.error) 'second document' 'dump/central-marker: failure names the second document'
} finally {
    Remove-Item Env:FAKE_DUMP_OUTPUT -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL input-boundary: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS input-boundary: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
