# R14: snapshot integrity must reject malformed manifests instead of zero-check success.
# Run: pwsh -File test/ps/SnapshotManifest.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-snapshot-manifest-' + [guid]::NewGuid().ToString('n'))

function New-SnapshotManifestCase {
    param([Parameter(Mandatory = $true)][string]$Name, [AllowNull()]$Document, [string]$RawJson)
    $dir = Join-Path $tmp $Name
    New-Item -ItemType Directory -Force -Path (Join-Path $dir 'files') | Out-Null
    $json = if (-not [string]::IsNullOrWhiteSpace($RawJson)) { $RawJson } else { (ConvertTo-CanonicalJson -Value $Document) + "`n" }
    Set-Content -LiteralPath (Join-Path $dir 'manifest.json') -Value $json -Encoding utf8
    return $dir
}

function Assert-SnapshotManifestRejected {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][string]$Directory)
    $error = $null
    $integrity = $null
    try { $integrity = Test-SnapshotIntegrity -SnapshotDir $Directory } catch { $error = $_.Exception.Message }
    Assert-Equal $null $error "snapshot-manifest/$Name`: malformed evidence returns a result instead of throwing"
    Assert-True ($null -ne $integrity -and -not [bool]$integrity.ok) "snapshot-manifest/$Name`: malformed evidence is not healthy"
    if ($null -ne $integrity) {
        Assert-True (@($integrity.mismatches).Count -gt 0) "snapshot-manifest/$Name`: refusal explains the structural problem"
    } else {
        Assert-True $false "snapshot-manifest/$Name`: refusal explains the structural problem"
    }
}

try {
    Assert-SnapshotManifestRejected -Name 'missing-files' -Directory (New-SnapshotManifestCase -Name 'missing-files' -Document ([ordered]@{}))
    Assert-SnapshotManifestRejected -Name 'null-files' -Directory (New-SnapshotManifestCase -Name 'null-files' -Document ([ordered]@{ files = $null }))
    Assert-SnapshotManifestRejected -Name 'scalar-files' -Directory (New-SnapshotManifestCase -Name 'scalar-files' -Document ([ordered]@{ files = 'not-an-array' }))
    Assert-SnapshotManifestRejected -Name 'object-files' -Directory (New-SnapshotManifestCase -Name 'object-files' -Document ([ordered]@{ files = [ordered]@{ path = 'package.json' } }))
    Assert-SnapshotManifestRejected -Name 'missing-path' -Directory (New-SnapshotManifestCase -Name 'missing-path' -Document ([ordered]@{ files = @([ordered]@{ hash = ('a' * 64); stored = $false }) }))
    Assert-SnapshotManifestRejected -Name 'missing-hash' -Directory (New-SnapshotManifestCase -Name 'missing-hash' -Document ([ordered]@{ files = @([ordered]@{ path = 'package.json'; stored = $false }) }))
    Assert-SnapshotManifestRejected -Name 'malformed-hash' -Directory (New-SnapshotManifestCase -Name 'malformed-hash' -Document ([ordered]@{ files = @([ordered]@{ path = 'package.json'; hash = 'not-sha256'; stored = $false }) }))
    Assert-SnapshotManifestRejected -Name 'broken-json' -Directory (New-SnapshotManifestCase -Name 'broken-json' -RawJson '{"files":[')

    $stringStored = New-SnapshotManifestCase -Name 'string-stored' -Document ([ordered]@{ files = @() })
    $storedPath = Join-Path $stringStored 'files\package.json'
    Set-Content -LiteralPath $storedPath -Value '{"name":"demo"}' -Encoding utf8
    $storedHash = Get-FileHashHex -Path $storedPath
    Set-Content -LiteralPath (Join-Path $stringStored 'manifest.json') -Value ((ConvertTo-CanonicalJson -Value ([ordered]@{
            files = @([ordered]@{ path = 'package.json'; hash = $storedHash; stored = 'false' })
        })) + "`n") -Encoding utf8
    Assert-SnapshotManifestRejected -Name 'string-stored' -Directory $stringStored

    # Valid empty and hash-only manifests remain legal; strict shape checks must not reject them.
    $empty = Test-SnapshotIntegrity -SnapshotDir (New-SnapshotManifestCase -Name 'empty' -Document ([ordered]@{ files = @() }))
    Assert-Equal $true ([bool]$empty.ok) 'snapshot-manifest/control: an empty allowlist is valid'
    Assert-Equal 0 ([int]$empty.checked) 'snapshot-manifest/control: empty allowlist checks zero files'

    $hashOnly = Test-SnapshotIntegrity -SnapshotDir (New-SnapshotManifestCase -Name 'hash-only' -Document ([ordered]@{
            files = @([ordered]@{ path = 'package.json'; hash = ('a' * 64); stored = $false })
        }))
    Assert-Equal $true ([bool]$hashOnly.ok) 'snapshot-manifest/control: a real Boolean hash-only entry is valid'
    Assert-Equal 1 ([int]$hashOnly.hashOnly) 'snapshot-manifest/control: hash-only entry is counted'

    $normalDir = New-SnapshotManifestCase -Name 'normal' -Document ([ordered]@{ files = @() })
    $normalPath = Join-Path $normalDir 'files\package.json'
    Set-Content -LiteralPath $normalPath -Value '{"name":"demo"}' -Encoding utf8
    $normalHash = Get-FileHashHex -Path $normalPath
    Set-Content -LiteralPath (Join-Path $normalDir 'manifest.json') -Value ((ConvertTo-CanonicalJson -Value ([ordered]@{
            files = @([ordered]@{ path = 'package.json'; hash = $normalHash; stored = $true })
        })) + "`n") -Encoding utf8
    Assert-Equal $true ([bool](Test-SnapshotIntegrity -SnapshotDir $normalDir).ok) 'snapshot-manifest/control: valid stored evidence passes'
    Add-Content -LiteralPath $normalPath -Value 'tampered' -Encoding utf8
    Assert-Equal $false ([bool](Test-SnapshotIntegrity -SnapshotDir $normalDir).ok) 'snapshot-manifest/control: content tampering still fails'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL snapshot-manifest: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS snapshot-manifest: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
