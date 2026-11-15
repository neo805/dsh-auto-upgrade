# ASCII-only. Exercises the roster rehearsal engine against a fake target core: profile copy,
# composition skip reporting, all-disabled baseline, staged enable, probe evidence and source
# profile immutability. The fake core refuses to serve bundles named like '*incompat*' so the
# incompatibility path is observable without a second real core.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath))
$script = Join-Path $root 'scripts\Invoke-AutoUpgradeDesktopRehearse.ps1'
$failures = 0
function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ("$Expected" -ne "$Actual") { $script:failures++; Write-Host "FAIL: $Message (expected '$Expected' actual '$Actual')" -ForegroundColor Red }
}
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { $script:failures++; Write-Host "FAIL: $Message" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('au-deskrehearse-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$homeDir = Join-Path $work 'home'
$profileDir = Join-Path $homeDir 'profiles\desktop'
$coreDir = Join-Path $work 'fake-core'
$workRoot = Join-Path $work 'rehearsal'
$null = New-Item -ItemType Directory -Path $profileDir -Force
$null = New-Item -ItemType Directory -Path (Join-Path $coreDir 'lib') -Force

@'
{
  "name": "@deepseek-ai/dsh",
  "version": "0.2.2-rc.3",
  "bin": { "dsh": "lib/bin.js" }
}
'@ | Set-Content -LiteralPath (Join-Path $coreDir 'package.json') -Encoding UTF8

@'
const fs = require('fs'), path = require('path'), http = require('http');
const args = process.argv.slice(2);
const profile = args[args.indexOf('--profile') + 1];
const dir = path.join(process.env.DSH_HOME, 'profiles', profile);
const manifest = JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8'));
const bundles = (manifest.dsh && manifest.dsh.profile && manifest.dsh.profile.bundles) || [];
const compatible = bundles.filter(b => !b.includes('incompat'));
const entries = compatible.map((b, i) => ({ id: 'e' + i, name: b }));
if (args.includes('--dump-config')) {
  for (const e of entries) { console.log('- id: ' + e.id); console.log("  name: '" + e.name + "'"); }
  for (const b of bundles.filter(b => b.includes('incompat'))) { console.error('dsh: skipping profile bundle "' + b + '": Error: incompatible fixture'); }
  process.exit(0);
}
const patchPath = path.join(dir, 'cordis.patch.yml');
const disabled = new Set();
if (fs.existsSync(patchPath)) {
  const text = fs.readFileSync(patchPath, 'utf8');
  const re = /- id: '([^']+)'\s*\n\s+disabled: true/g; let m;
  while ((m = re.exec(text))) disabled.add(m[1]);
}
const inventory = entries.map(e => ({ entryId: e.id, moduleName: e.name, enabled: !disabled.has(e.id), fiberPhase: disabled.has(e.id) ? null : 'active' }));
const server = http.createServer((req, res) => {
  if (req.method === 'GET') { if (req.url.includes('ok=1')) { res.writeHead(200, { 'content-type': 'text/plain' }); res.end('ok'); return; } res.writeHead(303, { Location: '/?ok=1' }); res.end(); return; }
  if (req.method === 'POST' && req.url.includes('/api/pluginInventory/list')) {
    let body = ''; req.on('data', c => body += c);
    req.on('end', () => {
      const j = JSON.parse(body || '{}');
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ type: 'server-response', rpcId: j.rpcId, result: { ok: true, value: { entries: inventory } } }));
    });
    return;
  }
  if (req.method === 'POST' && req.url.includes('/api/session/create')) {
    let body = ''; req.on('data', c => body += c);
    req.on('end', () => {
      const j = JSON.parse(body || '{}');
      res.writeHead(200, { 'content-type': 'application/json' });
      if (process.env.FAKE_SESSION_MODE === 'fail') {
        res.end(JSON.stringify({ type: 'server-response', rpcId: j.rpcId, result: { ok: false, error: 'preset composition failed: fixture' } }));
      } else {
        res.end(JSON.stringify({ type: 'server-response', rpcId: j.rpcId, result: { ok: true, value: { sessionId: 'fixture-session' } } }));
      }
    });
    return;
  }
  res.writeHead(404); res.end();
});
server.listen(0, '127.0.0.1', () => { console.log('dsh web: http://127.0.0.1:' + server.address().port + '/?token=fixture-token'); });
'@ | Set-Content -LiteralPath (Join-Path $coreDir 'lib\bin.js') -Encoding UTF8

@'
{ "name": "desktop", "private": true, "dsh": { "profile": { "bundles": ["alpha-plugin", "incompat-plugin"] } } }
'@ | Set-Content -LiteralPath (Join-Path $profileDir 'package.json') -Encoding UTF8
$null = New-Item -ItemType Directory -Path (Join-Path $profileDir 'node_modules') -Force
$sourcePatch = Join-Path $profileDir 'cordis.patch.yml'
"# user patch`n- insert: []`n" | Set-Content -LiteralPath $sourcePatch -Encoding UTF8
$sourceHash = (Get-FileHash -LiteralPath $sourcePatch -Algorithm SHA256).Hash

$output = & pwsh -NoProfile -File $script -DshHome $homeDir -SourceProfile desktop -TargetCoreVersion '0.2.2-rc.3' -CorePath $coreDir -WorkRoot $workRoot 2>&1
$json = ($output | Out-String | ConvertFrom-Json)
Assert-True ([bool]$json.ok) 'rehearsal reports ok'
Assert-Equal 'committed' $json.terminal 'rehearsal reaches committed'
$planPath = [string]$json.plan
Assert-True (Test-Path -LiteralPath $planPath -PathType Leaf) 'plan json exists'
$plan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
$alpha = @($plan.bundles | Where-Object { $_.name -eq 'alpha-plugin' })[0]
$incompat = @($plan.bundles | Where-Object { $_.name -eq 'incompat-plugin' })[0]
Assert-Equal 'enable' $alpha.decision 'compatible bundle is enabled'
Assert-Equal 'disable' $incompat.decision 'incompatible bundle is disabled'
Assert-True ([string]$incompat.reason -match 'incompatible') 'incompatible reason is recorded'
Assert-True (@($plan.incompatibleBundles).Count -eq 1) 'one incompatible bundle recorded'
Assert-Equal $sourceHash (Get-FileHash -LiteralPath $sourcePatch -Algorithm SHA256).Hash 'source patch is never written'
Assert-True (Test-Path -LiteralPath $json.markdown -PathType Leaf) 'markdown report exists'
$hostLog = Get-Content -LiteralPath (Join-Path ([string]$json.work) 'host.log') -Raw
Assert-True ($hostLog -match 'stop phase=final') 'final host is stopped'
Assert-True ([bool]$plan.sessionSmoke.ok) 'session smoke passes on the rehearsed roster'
Assert-Equal 'fixture-session' $plan.sessionSmoke.sessionId 'session smoke reports the session id'
Assert-True ($hostLog -match 'session ok=True') 'session smoke is recorded in the phase log'

# Scenario 2: a preset override naming a subpath the target core no longer exports is provable
# statically and must block the rehearsal before any host is started.
$homeStale = Join-Path $work 'home-stale'
$profileStale = Join-Path $homeStale 'profiles\desktop'
$null = New-Item -ItemType Directory -Path $profileStale -Force
Copy-Item -LiteralPath (Join-Path $profileDir 'package.json') -Destination (Join-Path $profileStale 'package.json') -Force
$null = New-Item -ItemType Junction -Path (Join-Path $profileStale 'node_modules') -Target (Join-Path $profileDir 'node_modules')
@'
# frozen preset override: the target core removed this subpath
- insert: []
- id: preset-cordis
  config:
    plugins:
      - id: tool-subagent-list-agents
        name: '@deepseek-ai/dsh-tool-subagent-control/list-agents'
'@ | Set-Content -LiteralPath (Join-Path $profileStale 'cordis.patch.yml') -Encoding UTF8
$corePackage = Join-Path $coreDir 'node_modules\@deepseek-ai\dsh-tool-subagent-control'
$null = New-Item -ItemType Directory -Path $corePackage -Force
'{"name":"@deepseek-ai/dsh-tool-subagent-control","version":"0.2.2-rc.3","exports":{".":"./index.js"}}' |
    Set-Content -LiteralPath (Join-Path $corePackage 'package.json') -Encoding UTF8
'export {};' | Set-Content -LiteralPath (Join-Path $corePackage 'index.js') -Encoding UTF8

$staleOutput = & pwsh -NoProfile -File $script -DshHome $homeStale -SourceProfile desktop -TargetCoreVersion '0.2.2-rc.3' -CorePath $coreDir -WorkRoot (Join-Path $work 'rehearsal-stale') 2>&1
$staleJson = ($staleOutput | Out-String | ConvertFrom-Json)
Assert-True (-not [bool]$staleJson.ok) 'stale preset override fails the rehearsal'
Assert-Equal 'attention' $staleJson.terminal 'stale preset override ends in attention'
Assert-Equal 'LOADER_ENTRY_UNRESOLVED' $staleJson.reasonCode 'stale preset override carries the loader reason code'
$stalePlan = Get-Content -LiteralPath ([string]$staleJson.plan) -Raw | ConvertFrom-Json
Assert-True (@($stalePlan.loaderBlockingRisks).Count -eq 1) 'one blocking loader risk is recorded'
$staleRisk = @($stalePlan.loaderBlockingRisks)[0]
Assert-True ([string]$staleRisk.reason -match 'not exported') 'blocking reason names the missing export'
$staleLog = Get-Content -LiteralPath (Join-Path ([string]$staleJson.work) 'host.log') -Raw
Assert-True ($staleLog -notmatch 'start phase=') 'activation is skipped when a preset cannot compose'

# Scenario 3: the host boots and every fiber reports active, but session/create fails. The
# rehearsal must not call that roster ready.
$env:FAKE_SESSION_MODE = 'fail'
try {
    $failOutput = & pwsh -NoProfile -File $script -DshHome $homeDir -SourceProfile desktop -TargetCoreVersion '0.2.2-rc.3' -CorePath $coreDir -WorkRoot (Join-Path $work 'rehearsal-session-fail') 2>&1
} finally {
    Remove-Item Env:FAKE_SESSION_MODE -ErrorAction SilentlyContinue
}
$failJson = ($failOutput | Out-String | ConvertFrom-Json)
Assert-True (-not [bool]$failJson.ok) 'failed session smoke fails the rehearsal'
Assert-Equal 'PRESET_SESSION_FAILED' $failJson.reasonCode 'failed session smoke carries the session reason code'
$failPlan = Get-Content -LiteralPath ([string]$failJson.plan) -Raw | ConvertFrom-Json
Assert-True (-not [bool]$failPlan.sessionSmoke.ok) 'failed session smoke is recorded as failed'
Assert-True ([string]$failPlan.sessionSmoke.error -match 'session/create') 'failed session smoke keeps the rpc error'

$threw = $false
try { & pwsh -NoProfile -File $script -DshHome $homeDir -SourceProfile desktop -TargetCoreVersion '9.9.9' -CorePath $coreDir -WorkRoot $workRoot 2>&1 | Out-Null } catch { $threw = $true }
if (-not $threw) { $threw = ($LASTEXITCODE -ne 0) }
Assert-True $threw 'unknown target core version fails closed'

$threw = $false
try { & pwsh -NoProfile -File $script -DshHome $homeDir -SourceProfile desktop -Profile web -CorePath $coreDir -WorkRoot $workRoot 2>&1 | Out-Null } catch { $threw = $true }
if (-not $threw) { $threw = ($LASTEXITCODE -ne 0) }
Assert-True $threw 'reserved profile name is rejected'

if ($failures -gt 0) { Write-Host "FAIL desktop-rehearse: $failures assertion(s)" -ForegroundColor Red; exit 1 }
Write-Host 'PASS desktop-rehearse'
