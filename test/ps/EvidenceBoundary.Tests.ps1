# R13 evidence executable binding and attestation-retention ownership tests.
# Run: pwsh -File test/ps/EvidenceBoundary.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-evidence-boundary-' + [guid]::NewGuid().ToString('n'))

function New-EvidenceBoundaryRecord {
    param([Parameter(Mandatory = $true)][string]$DshHome, [string]$TxnId = 'evidence')
    $data = Join-Path $DshHome 'auto-upgrade'
    $live = Join-Path $DshHome 'profiles\demo'
    $candidate = Join-Path $data "shadow\$TxnId\home\profiles\demo"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-30T00:00:00.000+00:00' -TxnId $TxnId
    # The writer sees the current live profile. Bind that same ownership to the candidate scene
    # so the valid-control attestation can pass every non-host validation as well.
    $record.candidateOwnershipFingerprint = $record.baseOwnershipFingerprint
    $record.candidateManifestFingerprint = $record.baseManifestFingerprint
    $record.phase = 'promoted'
    Write-TextAtomic -Path $record.recordPath -Text ((ConvertTo-CanonicalJson -Value $record) + "`n")
    return $record
}

function New-EvidenceHostDescriptor {
    param([Parameter(Mandatory = $true)][string]$Executable)
    return [pscustomobject]@{
        executable = $Executable; version = '0.2.1-rc.2'; source = 'fixture'
        packageJson = 'C:\fixture\dsh\package.json'; packageRoot = 'C:\fixture\dsh'
        nodeModulesRoot = 'C:\fixture'; node = 'C:\fixture\node.exe'; pnpm = 'C:\fixture\pnpm.mjs'
    }
}

function New-EvidenceGate {
    param([Parameter(Mandatory = $true)][string]$Executable)
    return [pscustomobject]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
        note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
        durationMs = 1; error = $null; stdoutTail = $null; stderrTail = $null
        hostExecutable = $Executable
    }
}

try {
    $hostA = 'C:\fixture\host-a\dsh.cmd'
    $hostB = 'C:\fixture\host-b\dsh.cmd'
    $descriptorA = New-EvidenceHostDescriptor -Executable $hostA

    # A direct writer call must not describe a probe launched at B as though it ran at A.
    $mismatchHome = Join-Path $tmp 'host-mismatch-home'
    $mismatchRecord = New-EvidenceBoundaryRecord -DshHome $mismatchHome -TxnId 'host-mismatch'
    $mismatchError = $null
    try {
        $null = Write-AutoUpgradePostcheckAttestation -Record $mismatchRecord -DshHome $mismatchHome `
            -Gate (New-EvidenceGate -Executable $hostB) -HostDescriptor $descriptorA -AttemptId 'pc-host-mismatch'
    } catch {
        $mismatchError = $_.Exception.Message
    }
    Assert-True ($null -ne $mismatchError) 'evidence-host/writer: Gate-B plus descriptor-A is rejected'
    Assert-Match ([string]$mismatchError) 'host|executable' 'evidence-host/writer: mismatch is named'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $mismatchHome 'auto-upgrade\attestations') -Recurse -File -ErrorAction SilentlyContinue).Count `
        'evidence-host/writer: refusal happens before any evidence file is written'

    # Start with a fully valid control, then coherently re-hash a raw Gate mismatch. The
    # validator must reject the semantic host drift even when every file hash is current.
    $validHome = Join-Path $tmp 'host-valid-home'
    $validRecord = New-EvidenceBoundaryRecord -DshHome $validHome -TxnId 'host-valid'
    $validReference = Write-AutoUpgradePostcheckAttestation -Record $validRecord -DshHome $validHome `
        -Gate (New-EvidenceGate -Executable $hostA) -HostDescriptor $descriptorA -AttemptId 'pc-host-valid'
    $validRecord = Add-AutoUpgradeAttestationReference -Record $validRecord -Reference $validReference `
        -JournalPath (Join-Path $validHome 'auto-upgrade\journal.jsonl')
    $validHealth = Test-AutoUpgradePostcheckEvidence -Record $validRecord -HostDescriptor $descriptorA
    Assert-True $validHealth.ok "evidence-host/control: matching executable evidence is valid ($($validHealth.problems -join '; '))"

    $mainDocument = Get-JsonFile -Path $validReference.path
    $rawDocument = Get-JsonFile -Path $mainDocument.rawEvidencePath
    $rawDocument['gate']['hostExecutable'] = $hostB
    Write-TextAtomic -Path ([string]$mainDocument.rawEvidencePath) -Text ((ConvertTo-CanonicalJson -Value $rawDocument) + "`n")
    $mainDocument['rawEvidenceHash'] = Get-FileHashHex -Path ([string]$mainDocument.rawEvidencePath)
    Write-TextAtomic -Path ([string]$validReference.path) -Text ((ConvertTo-CanonicalJson -Value $mainDocument) + "`n")
    $validRecord.attestations[0]['sha256'] = Get-FileHashHex -Path ([string]$validReference.path)
    $driftHealth = Test-AutoUpgradePostcheckEvidence -Record $validRecord -HostDescriptor $descriptorA
    Assert-True (-not $driftHealth.ok) 'evidence-host/validator: coherent raw Gate mismatch is invalid'
    Assert-Match ($driftHealth.problems -join ';') 'hostExecutable|executable' 'evidence-host/validator: mismatch is named'

    # The public .ps1 shim and the actually launched .cmd shim are one canonical executable
    # identity; evidence must record the latter without rejecting this legal invocation form.
    $shimHost = Join-Path $tmp 'shim-host'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\fixtures\fake-host') -Destination $shimHost -Recurse
    $ps1 = Join-Path $shimHost 'bin\dsh.ps1'
    $cmd = Join-Path $shimHost 'bin\dsh.cmd'
    Set-Content -LiteralPath $ps1 -Value '# test shim; Resolve-DshCommand selects the sibling .cmd' -Encoding utf8
    $shimDescriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $tmp -DshCommand $ps1
    Assert-Equal $cmd ([string]$shimDescriptor.executable) 'evidence-host/shim: descriptor canonicalizes .ps1 to its executable shim'
    $shimHome = Join-Path $tmp 'shim-evidence-home'
    $shimRecord = New-EvidenceBoundaryRecord -DshHome $shimHome -TxnId 'shim-evidence'
    $shimError = $null
    $shimReference = $null
    try {
        $shimReference = Write-AutoUpgradePostcheckAttestation -Record $shimRecord -DshHome $shimHome `
            -Gate (New-EvidenceGate -Executable $cmd) -HostDescriptor $shimDescriptor -AttemptId 'pc-shim'
    } catch {
        $shimError = $_.Exception.Message
    }
    Assert-Equal $null $shimError 'evidence-host/shim: legal .ps1 invocation writes matching evidence'
    if ($shimReference) {
        Assert-Equal $cmd ([string](Get-JsonFile -Path $shimReference.path).hostDescriptor.executable) `
            'evidence-host/shim: attestation records the actual .cmd executable'
    } else {
        Assert-True $false 'evidence-host/shim: attestation records the actual .cmd executable'
    }

    # A terminal record's embedded txnId owns its attestation directory. The tx filename is
    # not a second ownership authority; a genuine unrelated orphan remains collectible.
    $retentionHome = Join-Path $tmp 'retention-home'
    $data = Join-Path $retentionHome 'auto-upgrade'
    $txDir = Join-Path $data 'tx'
    $ownedDir = Join-Path $data 'attestations\victim'
    $orphanDir = Join-Path $data 'attestations\orphan'
    New-Item -ItemType Directory -Force -Path $txDir, $ownedDir, $orphanDir | Out-Null
    $aliasRecord = [ordered]@{
        schemaVersion = 5; txnId = 'victim'; profile = 'demo'; phase = 'committed'
        createdAt = '2026-10-30T00:00:00.000+00:00'
    }
    Write-TextAtomic -Path (Join-Path $txDir 'alias.json') -Text ((ConvertTo-CanonicalJson -Value $aliasRecord) + "`n")
    Set-Content -LiteralPath (Join-Path $ownedDir 'evidence.json') -Value '{"owned":true}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $orphanDir 'evidence.json') -Value '{"orphan":true}' -Encoding utf8
    $retention = Invoke-AutoUpgradeRetention -DshHome $retentionHome -JournalPath (Join-Path $data 'journal.jsonl')
    Assert-True (Test-Path -LiteralPath (Join-Path $ownedDir 'evidence.json') -PathType Leaf) `
        'attestation-retention: filename/txnId mismatch cannot delete the record-owned evidence'
    Assert-True (-not (Test-Path -LiteralPath $orphanDir)) 'attestation-retention: a genuine orphan is still removed'
    Assert-Equal 1 ([int]$retention.deleted) 'attestation-retention: only the genuine orphan is deleted'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL evidence-boundary: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS evidence-boundary: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
