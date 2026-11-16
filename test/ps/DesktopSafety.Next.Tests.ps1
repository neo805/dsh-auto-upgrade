#Requires -Version 7.4
# N8 Desktop safety: source-profile isolation, strict probe evidence and prepare drift gates.
# The only host is a temporary Node fixture. No real DSH profile, Desktop process or Electron
# executable is used. Run: pwsh -File test/ps/DesktopSafety.Next.Tests.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$rehearseScript = Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopRehearse.ps1'
$prepareScript = Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopPrepare.ps1'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-desktop-safety-next-' + [guid]::NewGuid().ToString('n'))
$null = New-Item -ItemType Directory -Path $tmp -Force

function Get-NextOptional {
    param([AllowNull()]$Object, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return ,$Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return ,$property.Value
}

function Get-NextTextHash {
    param([AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.Convert]::ToHexString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-NextTreeIdentity {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    $base = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $records = [System.Collections.Generic.List[string]]::new()
    $items = @(Get-Item -LiteralPath $Path -Force) + @(Get-ChildItem -LiteralPath $Path -Force -Recurse)
    foreach ($item in @($items | Sort-Object { $_.FullName.ToLowerInvariant() })) {
        $full = [System.IO.Path]::GetFullPath($item.FullName)
        $relative = if ($full.Length -eq $base.Length) { '.' } else { $full.Substring($base.Length).TrimStart('\', '/') -replace '\\', '/' }
        $kind = if ($item.PSIsContainer) { 'directory' } else { 'file' }
        $isReparse = ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        $linkType = if ($isReparse) { [string]$item.LinkType } else { '' }
        $target = if ($isReparse) { @($item.Target) -join ';' } else { '' }
        $fileHash = if (-not $item.PSIsContainer -and -not $isReparse) { (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        $records.Add(($kind, $relative, $linkType, $target, $fileHash) -join '|')
    }
    return ($records -join "`n")
}

function Get-NextTreeHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    return Get-NextTextHash -Text (Get-NextTreeIdentity -Path $Path)
}

function Get-NextRosterHash {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $manifest = Get-Content -LiteralPath (Join-Path $ProfilePath 'package.json') -Raw | ConvertFrom-Json
    $names = @($manifest.dsh.profile.bundles | ForEach-Object {
            if ($_ -is [string]) { [string]$_ } else { [string]$_.path }
        } | Sort-Object -CaseSensitive)
    return Get-NextTextHash -Text (ConvertTo-Json -InputObject ([string[]]$names) -Compress)
}

function New-NextSourceIdentity {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $patchPath = Join-Path $ProfilePath 'cordis.patch.yml'
    return [pscustomobject][ordered]@{
        manifestSha256 = (Get-FileHash -LiteralPath (Join-Path $ProfilePath 'package.json') -Algorithm SHA256).Hash.ToLowerInvariant()
        patchSha256 = if (Test-Path -LiteralPath $patchPath -PathType Leaf) { (Get-FileHash -LiteralPath $patchPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        nodeModulesSha256 = Get-NextTreeHash -Path (Join-Path $ProfilePath 'node_modules')
        rosterSha256 = Get-NextRosterHash -ProfilePath $ProfilePath
    }
}

function Get-NextReparseLinks {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $links = [System.Collections.Generic.List[object]]::new()
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push([System.IO.Path]::GetFullPath($Path))
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        foreach ($item in @(Get-ChildItem -LiteralPath $directory -Force)) {
            $isReparse = ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
            if ($isReparse) {
                $links.Add([pscustomobject]@{ path = $item.FullName; linkType = [string]$item.LinkType; target = (@($item.Target) -join ';') })
            }
            if ($item.PSIsContainer -and -not $isReparse) { $pending.Push($item.FullName) }
        }
    }
    return @($links.ToArray())
}

function Invoke-NextBlock {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][scriptblock]$Body)
    Write-Host "`n--- $Name ---" -ForegroundColor Cyan
    try { & $Body }
    catch { Assert-True $false "unhandled $Name error: $($_.Exception.Message)`n$($_.ScriptStackTrace)" }
}

function Get-NextRunJson {
    param([Parameter(Mandatory = $true)]$Run)
    $text = ([string]$Run.text).Trim()
    if (-not [string]::IsNullOrWhiteSpace($text)) {
        try { return ($text | ConvertFrom-Json) } catch {
            $start = $text.IndexOf('{')
            $end = $text.LastIndexOf('}')
            if ($start -ge 0 -and $end -gt $start) {
                try { return ($text.Substring($start, $end - $start + 1) | ConvertFrom-Json) } catch { }
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$Run.json)) { return $null }
    try { return ([string]$Run.json | ConvertFrom-Json) } catch { return $null }
}

$fakeCoreSource = @'
const fs = require('fs'), path = require('path'), http = require('http');
const args = process.argv.slice(2);
const profile = args[args.indexOf('--profile') + 1];
const dir = path.join(process.env.DSH_HOME, 'profiles', profile);
const control = process.env.FAKE_DESKTOP_NEXT_CONTROL
  ? JSON.parse(fs.readFileSync(process.env.FAKE_DESKTOP_NEXT_CONTROL, 'utf8')) : {};
const manifest = () => JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8'));
const roster = () => ((manifest().dsh || {}).profile || {}).bundles || [];
const names = () => roster().map(b => typeof b === 'string' ? b : b.path);
const entryId = name => 'entry-' + name.replace(/[^A-Za-z0-9_-]/g, '-');
if (args.includes('--dump-config')) {
  for (const name of names()) {
    console.log('- id: ' + entryId(name));
    console.log("  name: '" + name.replace(/'/g, "''") + "'");
  }
  process.exit(0);
}
const patchPath = path.join(dir, 'cordis.patch.yml');
function inventory() {
  const disabled = new Set();
  if (fs.existsSync(patchPath)) {
    const text = fs.readFileSync(patchPath, 'utf8');
    const re = /- id: '([^']+)'\s*\n\s+disabled: true/g;
    let match;
    while ((match = re.exec(text))) disabled.add(match[1]);
  }
  const matrix = {
    'alpha-null': { enabled: true, fiberPhase: null },
    'beta-empty': { enabled: true, fiberPhase: '' },
    'gamma-failed': { enabled: true, fiberPhase: 'failed' },
    'delta-inactive': { enabled: true, fiberPhase: 'inactive' },
    'epsilon-case': { enabled: true, fiberPhase: 'Active' },
    'zeta-string': { enabled: 'true', fiberPhase: 'active' },
    'eta-number': { enabled: 1, fiberPhase: 'active' },
    'theta-string-false': { enabled: 'false', fiberPhase: 'active' }
  };
  return names().map(name => {
    const enabled = !disabled.has(entryId(name));
    const configured = control.phaseMatrix ? matrix[name] : { enabled: true, fiberPhase: 'active' };
    return {
      entryId: entryId(name), moduleName: name,
      enabled: enabled ? configured.enabled : false,
      fiberPhase: enabled ? configured.fiberPhase : null
    };
  });
}
if (control.throughModules) {
  fs.mkdirSync(path.join(dir, 'node_modules'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'node_modules', 'rehearsal-host-write.txt'), 'owned by rehearsal only\n');
}
if (control.sourceWrite) {
  fs.mkdirSync(path.join(control.sourceProfile, 'node_modules'), { recursive: true });
  fs.writeFileSync(path.join(control.sourceProfile, 'node_modules', 'direct-source-write.txt'), 'controlled source mutation\n');
}
const server = http.createServer((req, res) => {
  if (req.method === 'GET') {
    if (req.url.includes('ok=1')) { res.writeHead(200, { 'content-type': 'text/plain' }); res.end('ok'); return; }
    res.writeHead(303, { Location: '/?ok=1' }); res.end(); return;
  }
  if (req.method === 'POST' && req.url.includes('/api/pluginInventory/list')) {
    let body = ''; req.on('data', chunk => body += chunk);
    req.on('end', () => {
      const request = JSON.parse(body || '{}');
      const entries = inventory();
      const hasEnabled = entries.some(entry => entry.enabled === true);
      if (control.probeMode === 'transport-batch' && hasEnabled) {
        res.writeHead(503, { 'content-type': 'text/plain' }); res.end('controlled transport outage'); return;
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      if (control.probeMode === 'rpc-batch' && hasEnabled) {
        res.end(JSON.stringify({ type: 'server-response', rpcId: request.rpcId,
          result: { ok: false, error: 'controlled RPC outage; no plugin evidence' } }));
        return;
      }
      res.end(JSON.stringify({ type: 'server-response', rpcId: request.rpcId,
        result: { ok: true, value: { entries } } }));
    });
    return;
  }
  if (req.method === 'POST' && req.url.includes('/api/session/create')) {
    let body = ''; req.on('data', chunk => body += chunk);
    req.on('end', () => {
      const request = JSON.parse(body || '{}');
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ type: 'server-response', rpcId: request.rpcId,
        result: { ok: true, value: { sessionId: 'desktop-next-fixture-session' } } }));
    });
    return;
  }
  res.writeHead(404); res.end();
});
server.listen(0, '127.0.0.1', () => {
  console.log('dsh web: http://127.0.0.1:' + server.address().port + '/?token=fixture-token');
});
'@

function New-NextDesktopFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string[]]$Bundles = @('alpha-plugin')
    )
    $fixtureRoot = Join-Path $tmp $Name
    $fixtureHome = Join-Path $fixtureRoot 'home'
    $source = Join-Path $fixtureHome 'profiles\desktop'
    $core = Join-Path $fixtureRoot 'core'
    $user = Join-Path $fixtureRoot 'user'
    $null = New-Item -ItemType Directory -Path $source, (Join-Path $core 'lib'), $user, (Join-Path $fixtureRoot 'appdata') -Force
    $bundleRows = @($Bundles | ForEach-Object { [string]$_ })
    $manifest = [ordered]@{
        name = 'desktop-next-fixture'; private = $true; version = '1.0.0'
        dsh = @{ profile = @{ bundles = $bundleRows } }
    }
    Set-Content -LiteralPath (Join-Path $source 'package.json') -Value ($manifest | ConvertTo-Json -Depth 8) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $source 'cordis.patch.yml') -Value "# user-owned patch`n- insert: []`n" -Encoding UTF8
    $modules = Join-Path $source 'node_modules'
    $null = New-Item -ItemType Directory -Path (Join-Path $modules '.metadata') -Force
    Set-Content -LiteralPath (Join-Path $modules '.metadata\identity.txt') -Value 'recursive identity fixture' -Encoding UTF8
    foreach ($bundle in $Bundles) {
        $nested = Join-Path $modules "$bundle\lib\nested"
        $null = New-Item -ItemType Directory -Path $nested -Force
        Set-Content -LiteralPath (Join-Path $modules "$bundle\package.json") -Value (@{ name = $bundle; version = '1.0.0' } | ConvertTo-Json -Compress) -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $nested 'payload.txt') -Value "payload for $bundle" -Encoding UTF8
    }
    Set-Content -LiteralPath (Join-Path $core 'package.json') -Value '{"name":"@deepseek-ai/dsh","version":"0.2.2-rc.3","bin":{"dsh":"lib/bin.js"}}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $core 'lib\bin.js') -Value $fakeCoreSource -Encoding UTF8
    return [pscustomobject]@{
        root = $fixtureRoot; home = $fixtureHome; source = $source; core = $core; user = $user
        appdata = Join-Path $fixtureRoot 'appdata'
        work = Join-Path $fixtureRoot 'work'
        plan = Join-Path $fixtureRoot 'roster-plan.json'
        control = Join-Path $fixtureRoot 'control.json'
    }
}

function Invoke-NextRehearsal {
    param(
        [Parameter(Mandatory = $true)]$Fixture,
        [Parameter(Mandatory = $true)][hashtable]$Control,
        [int]$BatchSize = 1
    )
    $Control.sourceProfile = $Fixture.source
    Set-Content -LiteralPath $Fixture.control -Value ($Control | ConvertTo-Json -Depth 8) -Encoding UTF8
    $saved = @{
        control = $env:FAKE_DESKTOP_NEXT_CONTROL; user = $env:USERPROFILE; home = $env:HOME; appdata = $env:APPDATA
    }
    try {
        $env:FAKE_DESKTOP_NEXT_CONTROL = $Fixture.control
        $env:USERPROFILE = $Fixture.user
        $env:HOME = $Fixture.user
        $env:APPDATA = $Fixture.appdata
        return Invoke-Script -Arguments @($rehearseScript,
            '-DshHome', $Fixture.home, '-SourceProfile', 'desktop', '-TargetCoreVersion', '0.2.2-rc.3',
            '-CorePath', $Fixture.core, '-WorkRoot', $Fixture.work, '-BatchSize', [string]$BatchSize,
            '-BootTimeoutMs', '15000', '-ProbeTimeoutSeconds', '3', '-OutputPath', $Fixture.plan)
    } finally {
        $env:FAKE_DESKTOP_NEXT_CONTROL = $saved.control
        $env:USERPROFILE = $saved.user
        $env:HOME = $saved.home
        $env:APPDATA = $saved.appdata
    }
}

function New-NextPreparePlan {
    param([Parameter(Mandatory = $true)]$Fixture, [string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = Join-Path $Fixture.root 'prepare-plan.json' }
    $work = Join-Path $Fixture.root 'prepare-evidence'
    $null = New-Item -ItemType Directory -Path $work -Force
    Set-Content -LiteralPath (Join-Path $work 'dump.stdout.log') -Value "- id: alpha-entry`n  name: 'alpha-plugin'`n" -Encoding UTF8
    $identity = New-NextSourceIdentity -ProfilePath $Fixture.source
    $plan = [pscustomobject][ordered]@{
        schemaVersion = 1; kind = 'desktop-roster-rehearsal'; terminal = 'committed'; reasonCode = 'OK'
        sourceProfile = 'desktop'; sourceProfilePath = $Fixture.source; targetCoreVersion = '0.2.2-rc.3'
        workDirectory = $work; sourceIdentity = $identity
        committedEnabledBundles = @('alpha-plugin'); failedBundles = @()
        bundles = @([pscustomobject]@{ name = 'alpha-plugin'; version = '1.0.0'; decision = 'enable'; reason = 'verified active' })
    }
    Set-Content -LiteralPath $Path -Value ($plan | ConvertTo-Json -Depth 10) -Encoding UTF8
    return $Path
}

try {
    Invoke-NextBlock 'rehearsal never links or writes the source profile' {
        $fixture = New-NextDesktopFixture -Name 'source-isolation'
        $beforeManifest = Get-NextTreeIdentity -Path (Join-Path $fixture.source 'package.json')
        $beforePatch = Get-NextTreeIdentity -Path (Join-Path $fixture.source 'cordis.patch.yml')
        $beforeModules = Get-NextTreeIdentity -Path (Join-Path $fixture.source 'node_modules')
        $expectedIdentity = New-NextSourceIdentity -ProfilePath $fixture.source
        $run = Invoke-NextRehearsal -Fixture $fixture -Control @{ throughModules = $true }
        $result = Get-NextRunJson -Run $run
        Assert-True ($null -ne $result) "source isolation: rehearsal emits a result (output: $($run.text))"
        if ($null -ne $result) {
            Assert-Equal 'committed' ([string](Get-NextOptional -Object $result -Name 'terminal')) 'source isolation: valid fixture otherwise reaches committed'
            $work = [string](Get-NextOptional -Object $result -Name 'work')
            $links = @()
            if (-not [string]::IsNullOrWhiteSpace($work)) {
                $rehearsalProfile = Join-Path $work 'home\profiles\deskprep'
                $links = @(Get-NextReparseLinks -Path $rehearsalProfile)
            }
            Assert-True (-not [string]::IsNullOrWhiteSpace($work) -and @($links).Count -eq 0) "source isolation: result work path exists and rehearsal contains no junction/symlink/reparse point (found: $($links | ConvertTo-Json -Compress))"
        }
        Assert-Equal $beforeManifest (Get-NextTreeIdentity -Path (Join-Path $fixture.source 'package.json')) 'source isolation: manifest identity/hash is byte-identical'
        Assert-Equal $beforePatch (Get-NextTreeIdentity -Path (Join-Path $fixture.source 'cordis.patch.yml')) 'source isolation: patch identity/hash is byte-identical'
        Assert-Equal $beforeModules (Get-NextTreeIdentity -Path (Join-Path $fixture.source 'node_modules')) 'source isolation: recursive node_modules identities and hashes are unchanged'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $fixture.source 'node_modules\rehearsal-host-write.txt'))) 'source isolation: rehearsal host write cannot appear in source node_modules'
        if (Test-Path -LiteralPath $fixture.plan -PathType Leaf) {
            $plan = Get-Content -LiteralPath $fixture.plan -Raw | ConvertFrom-Json
            $bound = Get-NextOptional -Object $plan -Name 'sourceIdentity'
            Assert-True ($null -ne $bound) 'source isolation: plan binds the complete rehearsal source identity'
            if ($null -ne $bound) {
                foreach ($name in @('manifestSha256', 'patchSha256', 'nodeModulesSha256', 'rosterSha256')) {
                    Assert-Equal ([string]$expectedIdentity.$name) ([string](Get-NextOptional -Object $bound -Name $name)) "source isolation: plan $name matches the source bytes/tree"
                }
            }
        } else {
            Assert-True $false 'source isolation: roster plan exists for identity binding'
        }
    }

    Invoke-NextBlock 'any direct source write trips a closed gate' {
        $fixture = New-NextDesktopFixture -Name 'source-write-gate'
        $run = Invoke-NextRehearsal -Fixture $fixture -Control @{ sourceWrite = $true }
        $result = Get-NextRunJson -Run $run
        Assert-True (Test-Path -LiteralPath (Join-Path $fixture.source 'node_modules\direct-source-write.txt')) 'source gate: controlled source mutation actually occurred'
        Assert-True ($null -ne $result) "source gate: mutation produces a durable result (output: $($run.text))"
        if ($null -ne $result) {
            $ok = Get-NextOptional -Object $result -Name 'ok'
            Assert-True ($null -ne $ok -and -not [bool]$ok) 'source gate: result ok exists and any source write fails the rehearsal'
            Assert-Equal 'attention' ([string](Get-NextOptional -Object $result -Name 'terminal')) 'source gate: source mutation requires ATTENTION'
            Assert-Match ([string](Get-NextOptional -Object $result -Name 'reasonCode')) '(?i)SOURCE.*(WRITE|TOUCH|DRIFT|MODIF)|PROFILE.*(TOUCH|DRIFT)' 'source gate: reason identifies source mutation'
        }
    }

    Invoke-NextBlock 'only boolean enabled=true and exact active count as active' {
        $names = @('alpha-null', 'beta-empty', 'gamma-failed', 'delta-inactive', 'epsilon-case', 'zeta-string', 'eta-number', 'theta-string-false')
        $fixture = New-NextDesktopFixture -Name 'strict-active' -Bundles $names
        $run = Invoke-NextRehearsal -Fixture $fixture -Control @{ phaseMatrix = $true } -BatchSize 5
        $result = Get-NextRunJson -Run $run
        Assert-True ($null -ne $result) "strict active: rehearsal emits a result (output: $($run.text))"
        if ($null -ne $result -and (Test-Path -LiteralPath $fixture.plan -PathType Leaf)) {
            $plan = Get-Content -LiteralPath $fixture.plan -Raw | ConvertFrom-Json
            foreach ($name in $names) {
                Assert-True ($name -notin @($plan.committedEnabledBundles)) "strict active: $name is never committed"
                $row = @($plan.bundles | Where-Object { $_.name -eq $name })[0]
                Assert-True ($null -ne $row -and [string]$row.decision -ne 'enable') "strict active: $name is not enabled by null/empty/failed/inactive/case/type coercion"
            }
        }
    }

    foreach ($mode in @('rpc-batch', 'transport-batch')) {
        Invoke-NextBlock "$mode is infrastructure ATTENTION, not plugin failure" {
            $fixture = New-NextDesktopFixture -Name $mode
            $run = Invoke-NextRehearsal -Fixture $fixture -Control @{ probeMode = $mode }
            $result = Get-NextRunJson -Run $run
            Assert-True ($null -ne $result) "${mode}: failure emits a durable result (output: $($run.text))"
            if ($null -ne $result) {
                Assert-Equal 'attention' ([string](Get-NextOptional -Object $result -Name 'terminal')) "${mode}: transport/RPC outage requires ATTENTION"
                $failed = Get-NextOptional -Object $result -Name 'failed'
                Assert-True ($null -ne $failed -and @($failed).Count -eq 0) "${mode}: failed collection exists and failedBundles is empty without per-plugin evidence"
                $errorText = [string](Get-NextOptional -Object $result -Name 'reasonCode')
                if (Test-Path -LiteralPath $fixture.plan -PathType Leaf) {
                    $errorPlan = Get-Content -LiteralPath $fixture.plan -Raw | ConvertFrom-Json
                    $errorText += ' ' + [string](Get-NextOptional -Object $errorPlan -Name 'error')
                }
                Assert-Match $errorText '(?i)RPC|transport|503|outage' "${mode}: infrastructure error is preserved"
                if (Test-Path -LiteralPath $fixture.plan -PathType Leaf) {
                    $plan = Get-Content -LiteralPath $fixture.plan -Raw | ConvertFrom-Json
                    Assert-Equal 0 @($plan.failedBundles).Count "${mode}: plan does not attribute the whole roster"
                    Assert-Equal 0 @($plan.bundles | Where-Object { $_.reason -match '(?i)probe failed' }).Count "${mode}: no bundle is disabled as a probe failure"
                }
            }
        }
    }

    Invoke-NextBlock 'prepare binds rehearsal hashes and rejects every live drift before pending output' {
        $boundFixture = New-NextDesktopFixture -Name 'prepare-bound'
        $boundPlan = New-NextPreparePlan -Fixture $boundFixture
        $boundOutput = Join-Path $boundFixture.root 'pending'
        $prepared = Invoke-Script -Arguments @($prepareScript, '-DshHome', $boundFixture.home, '-PlanPath', $boundPlan,
            '-OutputRoot', $boundOutput, '-BatchSize', '5')
        $pendingPath = Join-Path $boundOutput 'desktop-upgrade-pending.json'
        Assert-Equal 0 $prepared.code "prepare binding: valid unchanged fixture prepares successfully (output: $($prepared.text))"
        Assert-True (Test-Path -LiteralPath $pendingPath -PathType Leaf) 'prepare binding: pending manifest exists'
        if (Test-Path -LiteralPath $pendingPath -PathType Leaf) {
            $pending = Get-Content -LiteralPath $pendingPath -Raw | ConvertFrom-Json
            $expected = New-NextSourceIdentity -ProfilePath $boundFixture.source
            $bound = Get-NextOptional -Object $pending -Name 'rehearsalSourceIdentity'
            Assert-True ($null -ne $bound) 'prepare binding: pending carries rehearsalSourceIdentity'
            if ($null -ne $bound) {
                foreach ($name in @('manifestSha256', 'patchSha256', 'rosterSha256')) {
                    Assert-Equal ([string]$expected.$name) ([string](Get-NextOptional -Object $bound -Name $name)) "prepare binding: pending $name matches rehearsal"
                }
            }
            Assert-Equal ((Get-FileHash -LiteralPath $boundPlan -Algorithm SHA256).Hash.ToLowerInvariant()) ([string]$pending.rehearsalPlanSha256) 'prepare binding: exact plan bytes are bound'
            Assert-Match ([string]$pending.resumeProtocolStep0) '(?i)preparationApplied\s*=\s*false' 'prepare false: protocol has an explicit not-applied branch'
            $genericDisable = @($pending.resumeProtocol | Where-Object { [string]$_ -match '(?i)disable\s*列表|disable\[\]|全量停用|全部停用' })
            Assert-True ($genericDisable.Count -gt 0) 'prepare false: at least one positive generic all-disable instruction is classified'
            foreach ($instruction in $genericDisable) {
                Assert-Match ([string]$instruction) '(?i)preparationApplied\s*=\s*true' 'prepare false: no generic all-disable instruction also applies to preparationApplied=false'
            }
        }

        foreach ($drift in @('manifest', 'patch', 'roster', 'nodeModules')) {
            $fixture = New-NextDesktopFixture -Name "prepare-drift-$drift"
            $planPath = New-NextPreparePlan -Fixture $fixture
            switch ($drift) {
                'manifest' {
                    $manifestPath = Join-Path $fixture.source 'package.json'
                    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
                    $manifest.version = '1.0.1'
                    Set-Content -LiteralPath $manifestPath -Value ($manifest | ConvertTo-Json -Depth 8) -Encoding UTF8
                }
                'patch' { Add-Content -LiteralPath (Join-Path $fixture.source 'cordis.patch.yml') -Value '# live drift after rehearsal' -Encoding UTF8 }
                'roster' {
                    $manifestPath = Join-Path $fixture.source 'package.json'
                    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
                    $manifest.dsh.profile.bundles += 'live-added'
                    Set-Content -LiteralPath $manifestPath -Value ($manifest | ConvertTo-Json -Depth 8) -Encoding UTF8
                }
                'nodeModules' { Set-Content -LiteralPath (Join-Path $fixture.source 'node_modules\live-drift.txt') -Value 'live drift' -Encoding UTF8 }
            }
            $output = Join-Path $fixture.root 'pending'
            $run = Invoke-Script -Arguments @($prepareScript, '-DshHome', $fixture.home, '-PlanPath', $planPath, '-OutputRoot', $output)
            Assert-True ($run.code -ne 0) "prepare drift [$drift]: live change is rejected (output: $($run.text))"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $output 'desktop-upgrade-pending.json'))) "prepare drift [$drift]: refusal happens before pending manifest write"
        }

        $sizeFixture = New-NextDesktopFixture -Name 'prepare-batch-limit'
        $sizePlan = New-NextPreparePlan -Fixture $sizeFixture
        $sizeOutput = Join-Path $sizeFixture.root 'pending'
        $sizeRun = Invoke-Script -Arguments @($prepareScript, '-DshHome', $sizeFixture.home, '-PlanPath', $sizePlan, '-OutputRoot', $sizeOutput, '-BatchSize', '6')
        Assert-True ($sizeRun.code -ne 0) 'prepare batching: batch size above five is rejected'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $sizeOutput 'desktop-upgrade-pending.json'))) 'prepare batching: rejected size cannot leave a pending manifest'
    }
} finally {
    Remove-Item Env:FAKE_DESKTOP_NEXT_CONTROL -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL desktop-safety-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  x $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS desktop-safety-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
