#Requires -Version 7.4
# N8 efficiency contracts: streaming journal I/O, bounded SemVer parsing, and
# chunk-invariant managed capture. No assertion in this file uses wall-clock speed.
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$corePath = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$gatesPath = Join-Path $root 'scripts\lib\AutoUpgrade.Gates.psm1'
Import-Module $corePath -Force
Import-Module $gatesPath -Force
$coreModule = Get-Module AutoUpgrade.Core | Select-Object -First 1
$work = Join-Path ([System.IO.Path]::GetTempPath()) "au-efficiency-next-$([guid]::NewGuid().ToString('n'))"
$null = New-Item -ItemType Directory -Force -Path $work
$utf8 = [System.Text.UTF8Encoding]::new($false)

# The audit module is the real Core module with only its BCL reader types replaced.
# Reader and parser events prove interleaving: ReadLines wrapped in @() still fails,
# even though it avoids ReadAllLines, because every read precedes every parse.
$auditSource = @'
namespace EfficiencyNextAudit {
    using System;
    using System.Collections.Generic;
    using System.IO;
    using System.Text;

    public static class JournalFile {
        public static int WholeFileReads;
        public static List<string> Events = new List<string>();

        public static void Reset() {
            WholeFileReads = 0;
            Events.Clear();
        }

        public static string[] ReadAllLines(string path) {
            WholeFileReads++;
            Events.Add("whole");
            return File.ReadAllLines(path);
        }

        public static string[] ReadAllLines(string path, Encoding encoding) {
            WholeFileReads++;
            Events.Add("whole");
            return File.ReadAllLines(path, encoding);
        }

        public static string ReadAllText(string path, Encoding encoding) {
            WholeFileReads++;
            Events.Add("whole");
            return File.ReadAllText(path, encoding);
        }

        public static IEnumerable<string> ReadLines(string path) {
            return Iterate(path, Encoding.UTF8);
        }

        public static IEnumerable<string> ReadLines(string path, Encoding encoding) {
            return Iterate(path, encoding);
        }

        private static IEnumerable<string> Iterate(string path, Encoding encoding) {
            Events.Add("open");
            using (var reader = new JournalStreamReader(path, encoding)) {
                string line;
                while ((line = reader.ReadLine()) != null) {
                    yield return line;
                }
            }
        }

        public static StreamReader OpenText(string path) {
            Events.Add("open");
            return new JournalStreamReader(path, Encoding.UTF8);
        }

        public static FileStream OpenRead(string path) {
            Events.Add("open");
            return File.OpenRead(path);
        }

        public static FileStream Open(string path, FileMode mode, FileAccess access, FileShare share) {
            Events.Add("open");
            return File.Open(path, mode, access, share);
        }
    }

    public sealed class JournalStreamReader : StreamReader {
        public JournalStreamReader(string path) : base(path) { }
        public JournalStreamReader(string path, Encoding encoding) : base(path, encoding) { }
        public JournalStreamReader(Stream stream) : base(stream) { }
        public JournalStreamReader(Stream stream, Encoding encoding) : base(stream, encoding) { }
        public JournalStreamReader(Stream stream, Encoding encoding, bool detectEncodingFromByteOrderMarks, int bufferSize)
            : base(stream, encoding, detectEncodingFromByteOrderMarks, bufferSize) { }

        public override string ReadLine() {
            var line = base.ReadLine();
            if (line != null) { JournalFile.Events.Add("read"); }
            return line;
        }

        public override string ReadToEnd() {
            JournalFile.WholeFileReads++;
            JournalFile.Events.Add("whole");
            return base.ReadToEnd();
        }
    }
}
'@
Add-Type -TypeDefinition $auditSource -Language CSharp

function Assert-JournalStreaming {
    param(
        [Parameter(Mandatory = $true)]$Module,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet('next', 'read')][string]$Operation
    )
    [EfficiencyNextAudit.JournalFile]::Reset()
    $null = & $Module {
        param($JournalPath, $JournalOperation)
        # Keep the mock in the same module invocation scope as the function under test.
        function ConvertFrom-Json {
            [CmdletBinding()]
            param(
                [Parameter(ValueFromPipeline = $true)]$InputObject,
                [switch]$AsHashtable
            )
            process {
                [EfficiencyNextAudit.JournalFile]::Events.Add('parse')
                if ($AsHashtable) {
                    Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $InputObject -AsHashtable
                } else {
                    Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $InputObject
                }
            }
        }
        if ($JournalOperation -eq 'next') {
            Get-NextJournalSequence -Path $JournalPath
        } else {
            Read-Journal -Path $JournalPath
        }
    } $Path $Operation
    $events = @([EfficiencyNextAudit.JournalFile]::Events.ToArray())
    $reads = @($events | Where-Object { $_ -eq 'read' }).Count
    $firstParse = [Array]::IndexOf($events, 'parse')
    $readsBeforeParse = 0
    if ($firstParse -ge 0) {
        $readsBeforeParse = @($events[0..$firstParse] | Where-Object { $_ -eq 'read' }).Count
    }
    Assert-Equal 0 ([EfficiencyNextAudit.JournalFile]::WholeFileReads) "journal-stream-${Operation}: ReadAllLines/ReadAllText/ReadToEnd is never used"
    Assert-True ($reads -gt 0) "journal-stream-${Operation}: an auditable line reader is used (events: $($events -join ','))"
    Assert-True ($firstParse -ge 0) "journal-stream-${Operation}: JSON records are parsed through the instrumented pipeline"
    Assert-True ($readsBeforeParse -gt 0 -and $readsBeforeParse -le 2) "journal-stream-${Operation}: parsing starts after at most a small reader lookahead, not after the whole file"
    Assert-True ($readsBeforeParse -lt $reads) "journal-stream-${Operation}: the complete file is not materialized before the first record is consumed"
}

function Split-TextByWidths {
    param([Parameter(Mandatory = $true)][string]$Text, [Parameter(Mandatory = $true)][int[]]$Widths)
    $chunks = [System.Collections.Generic.List[string]]::new()
    $offset = 0
    $index = 0
    while ($offset -lt $Text.Length) {
        $width = [Math]::Min($Widths[$index % $Widths.Count], $Text.Length - $offset)
        $chunks.Add($Text.Substring($offset, $width))
        $offset += $width
        $index++
    }
    return $chunks.ToArray()
}

$script:AuditGatesModule = $null
function New-ManagedCaptureFixture {
    param([ValidateSet('boot', 'dump')][string]$Mode = 'boot')
    $yaml = if ($Mode -eq 'dump') {
        & $script:AuditGatesModule { New-YamlSequenceState }
    } else {
        $null
    }
    return [pscustomobject]@{
        State = @{
            Mode               = $Mode
            StdoutTail         = ''
            StderrTail         = ''
            StdoutLineCarry    = ''
            StderrLineCarry    = ''
            StdoutWarningCarry = ''
            StderrWarningCarry = ''
            CaptureLimitChars  = 8192
            Warnings           = 0
            Fatal              = $null
            Url                = $null
            CaptureError       = $null
            SkippedBundles     = [System.Collections.Generic.List[object]]::new()
            YamlState          = $yaml
        }
    }
}

function Invoke-ManagedTextChunks {
    param($Managed, [string]$Name, [string[]]$Chunks)
    & $script:AuditGatesModule {
        param($FixtureManaged, $FixtureName, $FixtureChunks)
        foreach ($chunk in $FixtureChunks) {
            Add-ManagedText -Managed $FixtureManaged -Name $FixtureName -Text $chunk
        }
    } $Managed $Name $Chunks
}

function Get-ManagedCaptureSnapshot {
    param($Managed, [string]$Name)
    $state = $Managed.State
    $yaml = $state.YamlState
    return ([pscustomobject]@{
        Tail         = [string]$state["${Name}Tail"]
        LineCarry    = [string]$state["${Name}LineCarry"]
        WarningCarry = [string]$state["${Name}WarningCarry"]
        Warnings     = [int]$state.Warnings
        CaptureError = $state.CaptureError
        Fatal        = $state.Fatal
        Url          = $state.Url
        Yaml         = if ($null -eq $yaml) { $null } else {
            [pscustomobject]@{
                ok           = [bool]$yaml.ok
                reason       = $yaml.reason
                itemCount    = [int]$yaml.itemCount
                seenContent  = [bool]$yaml.seenContent
                documentSeen = [bool]$yaml.documentSeen
            }
        }
        Skipped      = @($state.SkippedBundles | ForEach-Object { "$($_.stream):$($_.name)" })
    } | ConvertTo-Json -Depth 6 -Compress)
}

try {
    $journalPath = Join-Path $work 'sparse.jsonl'
    [System.IO.File]::WriteAllLines($journalPath, [string[]]@(
        '{"seq":9,"op":"nine","detail":"keep"}',
        '{"seq":2,"op":"torn-prefix"',
        '{"op":"seq-less"}',
        '{"seq":"not-a-number","op":"non-numeric"}',
        '{"seq":2,"op":"two"}'
    ), $utf8)
    $seqLessPath = Join-Path $work 'seq-less.jsonl'
    [System.IO.File]::WriteAllLines($seqLessPath, [string[]]@(
        '{"op":"one"}',
        '',
        'torn',
        '{"seq":null,"op":"null-seq"}',
        '{"seq":"NaN","op":"bad-seq"}'
    ), $utf8)

    Assert-Equal 10 (& $coreModule { param($Path) Get-NextJournalSequence -Path $Path } $journalPath) 'journal-next: sparse append uses the maximum valid sequence, not tail order'
    Assert-Equal 5 (& $coreModule { param($Path) Get-NextJournalSequence -Path $Path } $seqLessPath) 'journal-next: seq-less/torn/non-numeric non-empty records retain legacy sequence semantics'
    Assert-Equal 1 (& $coreModule { param($Path) Get-NextJournalSequence -Path $Path } (Join-Path $work 'missing.jsonl')) 'journal-next: missing journal starts at one'

    $replayed = Read-Journal -Path $journalPath
    Assert-Equal 3 $replayed.corrupted 'journal-read: torn, seq-less, and non-numeric records are all counted as corrupted'
    Assert-Equal '2,9' (@($replayed.entries | ForEach-Object { $_.seq }) -join ',') 'journal-read: sparse valid entries retain numeric sequence ordering'
    Assert-Equal 'two,nine' (@($replayed.entries | ForEach-Object { $_.op }) -join ',') 'journal-read: valid record payloads survive streaming replay'

    $null = Add-JournalEntry -Path $journalPath -Phase 'efficiency' -Target 'fixture' -Op 'append-after-sparse' -Detail @{ safe = $true }
    $afterAppend = Read-Journal -Path $journalPath
    Assert-Equal '2,9,10' (@($afterAppend.entries | ForEach-Object { $_.seq }) -join ',') 'journal-append: append after a low-sequence tail continues from the historical maximum'
    Assert-Equal 3 $afterAppend.corrupted 'journal-append: adding a valid record does not hide pre-existing corruption'

    # Count conversion per Test-SemVerRange invocation. Clearing the audit between two
    # identical calls makes a process-global memoization cache fail the second call.
    foreach ($iteration in 1..2) {
        $parseAudit = & $coreModule {
            $originalConvert = (Get-Item -LiteralPath Function:ConvertTo-SemVer).ScriptBlock
            $counts = @{}
            function ConvertTo-SemVer {
                param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Version)
                if (-not $counts.ContainsKey($Version)) { $counts[$Version] = 0 }
                $counts[$Version]++
                & $originalConvert -Version $Version
            }
            $result = Test-SemVerRange -Version '1.5.0' -Range '>=1.0.0 <2.0.0'
            [pscustomobject]@{ Result = $result; Counts = $counts }
        }
        Assert-True $parseAudit.Result "semver-parse-${iteration}: range result remains true"
        Assert-Equal 1 $parseAudit.Counts['1.5.0'] "semver-parse-${iteration}: the candidate operand is parsed once across repeated comparators"
        Assert-Equal 1 $parseAudit.Counts['1.0.0'] "semver-parse-${iteration}: the lower comparator operand is parsed once"
        Assert-Equal 1 $parseAudit.Counts['2.0.0'] "semver-parse-${iteration}: the upper comparator operand is parsed once"
    }

    Assert-Equal 1 (Compare-SemVer -Left '0.1.5-agent.10' -Right '0.1.5-agent.2') 'semver-agent: agent.10 sorts above agent.2 numerically'
    Assert-Equal -1 (Compare-SemVer -Left '0.1.5-agent.2' -Right '0.1.5-agent.10') 'semver-agent: comparison is antisymmetric'
    Assert-True (Test-SemVerRange -Version '0.1.5-agent.10' -Range '>=0.1.5-agent.2 <0.1.5-agent.11') 'semver-agent: ranges use the same numeric agent suffix ordering'
    Assert-True (-not (Test-SemVerRange -Version '0.1.5-agent.9' -Range '>=0.1.5-agent.10')) 'semver-agent: agent.9 remains below agent.10'
    Assert-True (Test-SemVerRange -Version '0.2.2-rc.5' -Range '>=0.2.0-rc.1 <0.3.0-0') 'N10: an explicitly selected rc.5 remains inside the declared DSH range'
    Assert-True (Test-SemVerRange -Version '0.1.5-agent.5' -Range '>=0.1.5-agent.0 <0.1.6-0') 'N10: the project agent prerelease channel remains valid SemVer'
    Assert-True (-not (Test-SemVerRange -Version '0.1.5-agent.10' -Range '0.1.5-agent.x')) 'N10: agent.x is a naming pattern, not a falsely advertised prerelease wildcard'
    Assert-Equal -1 (Compare-SemVer -Left '0.2.1-rc.1' -Right '0.2.1-rc.2') 'semver-legacy-rc: rc.1 remains below rc.2'
    Assert-Equal -1 (Compare-SemVer -Left '0.2.1-rc.2' -Right '0.2.1-rc.10') 'semver-legacy-rc: rc.2 remains below rc.10'
    Assert-Equal -1 (Compare-SemVer -Left '0.2.1-rc.2' -Right '0.2.1') 'semver-legacy-rc: prereleases remain below their release'
    Assert-Equal -1 (Compare-SemVer -Left '0.2.1-rc.2' -Right '0.2.1-rc.2.1') 'semver-legacy-rc: prerelease identifier-list ordering is unchanged'

    # Build the instrumented reader module only after the behavioral append checks so
    # the test also exercises the actual exported production entry points above.
    $auditCoreSource = [System.IO.File]::ReadAllText($corePath)
    $auditCoreSource = $auditCoreSource.Replace('[System.IO.File]', '[EfficiencyNextAudit.JournalFile]')
    $auditCoreSource = $auditCoreSource.Replace('[System.IO.StreamReader]', '[EfficiencyNextAudit.JournalStreamReader]')
    $auditCorePath = Join-Path $work 'EfficiencyAudit.Core.psm1'
    [System.IO.File]::WriteAllText($auditCorePath, $auditCoreSource, $utf8)
    Import-Module $auditCorePath -Force
    $auditCoreModule = Get-Module EfficiencyAudit.Core | Select-Object -First 1
    Assert-JournalStreaming -Module $auditCoreModule -Path $journalPath -Operation next
    Assert-JournalStreaming -Module $auditCoreModule -Path $journalPath -Operation read

    # A thin Gates fixture separately counts characters presented to the line splitter
    # and characters copied by carry + chunk concatenation. Avoiding either operation
    # records zero; removing -split therefore cannot hide quadratic carry copying.
    $gatesSource = [System.IO.File]::ReadAllText($gatesPath)
    $gatesSource = [regex]::Replace(
        $gatesSource,
        "(?m)^Import-Module \(Join-Path \`$PSScriptRoot 'AutoUpgrade\.(?:Core|HostProbe|Sandbox)\.psm1'\)\r?$",
        ''
    )
    $splitAudit = @'
$script:EfficiencySplitCalls = 0
$script:EfficiencySplitChars = [long]0
$script:EfficiencyCarryJoinCalls = 0
$script:EfficiencyCarryCopyChars = [long]0
function Split-EfficiencyManagedText {
    param([string]$Text)
    $script:EfficiencySplitCalls++
    $script:EfficiencySplitChars += $Text.Length
    return ,($Text -split "`n")
}
function Join-EfficiencyManagedCarry {
    param([AllowEmptyString()][string]$Carry, [AllowEmptyString()][string]$Text)
    $joined = $Carry + $Text
    $script:EfficiencyCarryJoinCalls++
    $script:EfficiencyCarryCopyChars += $joined.Length
    return $joined
}
'@
    $gatesSource = $gatesSource.Replace(
        'Set-StrictMode -Version Latest',
        "Set-StrictMode -Version Latest`n$splitAudit"
    )
    $gatesSource = $gatesSource.Replace(
        '$combined -split "`n"',
        '(Split-EfficiencyManagedText -Text $combined)'
    )
    $gatesSource = $gatesSource.Replace(
        '$combined = [string]$state[$lineKey] + $Text',
        '$combined = Join-EfficiencyManagedCarry -Carry ([string]$state[$lineKey]) -Text $Text'
    )
    $gatesSource = $gatesSource.Replace(
        '$scan = $carry + $Text',
        '$scan = Join-EfficiencyManagedCarry -Carry $carry -Text $Text'
    )
    $auditGatesPath = Join-Path $work 'EfficiencyAudit.Gates.psm1'
    [System.IO.File]::WriteAllText($auditGatesPath, $gatesSource, $utf8)
    Import-Module $auditGatesPath -Force
    $script:AuditGatesModule = Get-Module EfficiencyAudit.Gates | Select-Object -First 1
    $lineLimit = & $script:AuditGatesModule { $script:MaxCaptureLineChars }
    Assert-Equal 1048576 $lineLimit 'managed-capture: the audited fixture retains the 1 MiB logical-line limit'

    $dumpText = "---`r`n- id: one`r`n  patch: entry alpha not found`r`ndsh: skipping profile bundle `"alpha`": dependency`r`n- id: two`r`n  patch: entry beta not found`r`ntrailing"
    $dumpWhole = New-ManagedCaptureFixture -Mode dump
    $dumpFine = New-ManagedCaptureFixture -Mode dump
    Invoke-ManagedTextChunks -Managed $dumpWhole -Name Stdout -Chunks @($dumpText)
    Invoke-ManagedTextChunks -Managed $dumpFine -Name Stdout -Chunks @(Split-TextByWidths -Text $dumpText -Widths @(1))
    Assert-Equal (Get-ManagedCaptureSnapshot -Managed $dumpWhole -Name Stdout) (Get-ManagedCaptureSnapshot -Managed $dumpFine -Name Stdout) 'managed-dump: one-character and whole chunking produce identical YAML, skip, warning, tail, and carry state'
    Assert-Equal 2 $dumpFine.State.Warnings 'managed-dump: warnings split across chunk boundaries are counted exactly once'

    $bootText = "prefix`ndsh web: http://127.0.0.1:51532/ready`n fatal error: fixture failure`ntail"
    $bootWhole = New-ManagedCaptureFixture -Mode boot
    $bootFine = New-ManagedCaptureFixture -Mode boot
    Invoke-ManagedTextChunks -Managed $bootWhole -Name Stdout -Chunks @($bootText)
    Invoke-ManagedTextChunks -Managed $bootFine -Name Stdout -Chunks @(Split-TextByWidths -Text $bootText -Widths @(1, 2, 5, 3))
    Assert-Equal (Get-ManagedCaptureSnapshot -Managed $bootWhole -Name Stdout) (Get-ManagedCaptureSnapshot -Managed $bootFine -Name Stdout) 'managed-boot: URL/fatal/tail/carry output is invariant across chunking'
    Assert-Equal 'http://127.0.0.1:51532/ready' $bootFine.State.Url 'managed-boot: a URL fragmented over chunks is still observed'

    $exactText = ('x' * $lineLimit) + "`n"
    $exactWhole = New-ManagedCaptureFixture -Mode boot
    $exactChunks = New-ManagedCaptureFixture -Mode boot
    Invoke-ManagedTextChunks -Managed $exactWhole -Name Stdout -Chunks @($exactText)
    Invoke-ManagedTextChunks -Managed $exactChunks -Name Stdout -Chunks @(Split-TextByWidths -Text $exactText -Widths @(1, 17, 4093, 32768, 65521))
    Assert-Equal (Get-ManagedCaptureSnapshot -Managed $exactWhole -Name Stdout) (Get-ManagedCaptureSnapshot -Managed $exactChunks -Name Stdout) 'managed-limit: an exactly 1 MiB logical line has identical output under every chunking'
    Assert-Equal $null $exactChunks.State.CaptureError 'managed-limit: exactly 1 MiB remains accepted'

    $overText = ('x' * ($lineLimit + 1)) + "`n"
    $overWhole = New-ManagedCaptureFixture -Mode boot
    $overChunks = New-ManagedCaptureFixture -Mode boot
    Invoke-ManagedTextChunks -Managed $overWhole -Name Stdout -Chunks @($overText)
    Invoke-ManagedTextChunks -Managed $overChunks -Name Stdout -Chunks @(Split-TextByWidths -Text $overText -Widths @(1, 17, 4093, 32768, 65521))
    Assert-Equal (Get-ManagedCaptureSnapshot -Managed $overWhole -Name Stdout) (Get-ManagedCaptureSnapshot -Managed $overChunks -Name Stdout) 'managed-limit: an over-1 MiB logical line fails identically under every chunking'
    Assert-Match ([string]$overChunks.State.CaptureError) '1048576-character capture limit' 'managed-limit: crossing 1 MiB records the same explicit capture error'

    # Near-limit single line, no newline until the final chunk. Current behavior presents
    # the entire growing carry to -split for every chunk (quadratic audited characters).
    $nearLimitText = ('x' * ($lineLimit - 1)) + "`n"
    $nearLimitChunks = @(Split-TextByWidths -Text $nearLimitText -Widths @(32768))
    & $script:AuditGatesModule {
        $script:EfficiencySplitCalls = 0
        $script:EfficiencySplitChars = [long]0
        $script:EfficiencyCarryJoinCalls = 0
        $script:EfficiencyCarryCopyChars = [long]0
    }
    $nearLimit = New-ManagedCaptureFixture -Mode boot
    Invoke-ManagedTextChunks -Managed $nearLimit -Name Stdout -Chunks $nearLimitChunks
    $splitCalls = & $script:AuditGatesModule { $script:EfficiencySplitCalls }
    $splitChars = & $script:AuditGatesModule { $script:EfficiencySplitChars }
    $carryJoinCalls = & $script:AuditGatesModule { $script:EfficiencyCarryJoinCalls }
    $carryCopyChars = & $script:AuditGatesModule { $script:EfficiencyCarryCopyChars }
    $copyAllowance = [long](4 * $nearLimitText.Length)
    Assert-Equal $null $nearLimit.State.CaptureError 'managed-split: near-limit long line remains valid'
    Assert-True ($splitChars -le $copyAllowance) "managed-split: repeated chunks do not re-split the full carry (calls=$splitCalls, splitChars=$splitChars, inputChars=$($nearLimitText.Length), allowed=$copyAllowance)"
    Assert-True ($carryCopyChars -le $copyAllowance) "managed-carry-copy: removing split cannot hide repeated oldCarry+newChunk copying (calls=$carryJoinCalls, copiedChars=$carryCopyChars, inputChars=$($nearLimitText.Length), allowed=$copyAllowance)"
} catch {
    $script:Failures.Add("efficiency fixture aborted: $($_.Exception.Message)`n$($_.ScriptStackTrace)")
} finally {
    Remove-Module EfficiencyAudit.Core, EfficiencyAudit.Gates -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL efficiency-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS efficiency-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
