# N9 FR-8: policy.yml remains the only intent source and covers the full approved schema.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1') -Force
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-policy-next-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'auto-upgrade') | Out-Null

function Set-Policy([string]$Text) {
    Set-Content -LiteralPath (Join-Path $tmp 'auto-upgrade/policy.yml') -Encoding utf8 -Value $Text
}
function Get-PolicyError([scriptblock]$Body) {
    try { & $Body; return $null } catch { return $_.Exception.Message }
}

try {
    $default = Get-AutoUpgradeConfig -DshHome $tmp
    Assert-Equal '5 18 * * *' ([string]$default.schedule.lightCron) 'policy-default: daily light scan at 18:05'
    Assert-Equal '5 3 * * 1' ([string]$default.schedule.deepCron) 'policy-default: weekly deep review on Monday at 03:05'
    Assert-Equal 'Asia/Shanghai' ([string]$default.schedule.timezone) 'policy-default: explicit IANA timezone'
    Assert-Equal 'dedicated' ([string]$default.schedule.dutySession) 'policy-default: dedicated duty session'
    Assert-Equal 'approve' ([string]$default.mode.core) 'policy-default: core always requires approval'
    Assert-Equal 'auto' ([string]$default.mode.plugins) 'policy-default: plugin mode'
    Assert-Equal 'auto' ([string]$default.mode.self) 'policy-default: self-update mode'
    Assert-Equal 'explicit' ([string]$default.mode.newInstall) 'policy-default: new install requires an explicitly named package'
    Assert-Equal 15 ([int]$default.budget.candidateMinutes) 'policy-default: candidate budget'
    Assert-Equal 60 ([int]$default.budget.webRealMachineMinutes) 'policy-default: real Web budget'
    Assert-Equal 60 ([int]$default.budget.probeTimeoutSeconds) 'policy-default: probe timeout'
    Assert-Equal 5 ([int]$default.retention.snapshots) 'policy-default: snapshot retention'
    Assert-Equal 30 ([int]$default.retention.reports) 'policy-default: report retention'
    Assert-Equal 0 @($default.pins).Count 'policy-default: pins are empty'
    Assert-Equal 0 @($default.excludes).Count 'policy-default: excludes are empty'

    Set-Policy @'
schemaVersion: 1
schedule:
  lightCron: "10 19 * * *"
  deepCron: "20 4 * * 2"
  timezone: "Asia/Shanghai"
  dutySession: dedicated
mode:
  core: approve
  plugins: approve
  self: approve
  newInstall: explicit
scope:
  core: true
  plugins: true
  self: true
budget:
  candidateMinutes: 20
  webRealMachineMinutes: 45
  probeTimeoutSeconds: 30
coreImpact:
  skipProfiles: ["spare"]
rollout:
  batchSize: 3
  heartbeatSeconds: 5
  recovery: attention
retention:
  snapshots: 7
  reports: 40
pins: ["demo@1.2.3"]
excludes: ["@scope/idle"]
exemptions: []
knownUnknowns: []
'@
    $full = Get-AutoUpgradeConfig -DshHome $tmp
    Assert-Equal '10 19 * * *' ([string]$full.schedule.lightCron) 'policy-full: custom light cron'
    Assert-Equal '20 4 * * 2' ([string]$full.schedule.deepCron) 'policy-full: custom deep cron'
    Assert-Equal 'approve' ([string]$full.mode.plugins) 'policy-full: plugin approval mode'
    Assert-Equal 20 ([int]$full.budget.candidateMinutes) 'policy-full: custom budget'
    Assert-Equal 7 ([int]$full.retention.snapshots) 'policy-full: custom retention'
    $fullPins = @($full.pins)
    $fullExcludes = @($full.excludes)
    Assert-Equal 1 $fullPins.Count 'policy-full: one pin is parsed'
    Assert-Equal 1 $fullExcludes.Count 'policy-full: one scoped exclude is parsed'
    if ($fullPins.Count -eq 1) { Assert-Equal 'demo@1.2.3' ([string]$fullPins[0]) 'policy-full: pin survives parsing' }
    if ($fullExcludes.Count -eq 1) { Assert-Equal '@scope/idle' ([string]$fullExcludes[0]) 'policy-full: scoped exclude survives parsing' }
    Assert-Equal 3 ([int]$full.rollout.batchSize) 'policy-full: existing rollout behavior remains intact'

    Set-Policy "mode:`n  core: auto"
    Assert-Match (Get-PolicyError { Get-AutoUpgradeConfig -DshHome $tmp }) 'core.*approve|approve.*core' 'policy-invalid: core:auto can never bypass approval'
    Set-Policy "mode:`n  newInstall: auto"
    Assert-Match (Get-PolicyError { Get-AutoUpgradeConfig -DshHome $tmp }) 'newInstall.*explicit|explicit.*newInstall' 'policy-invalid: newInstall:auto is rejected'
    Set-Policy "schedule:`n  lightCron: '61 18 * * *'"
    Assert-Match (Get-PolicyError { Get-AutoUpgradeConfig -DshHome $tmp }) 'lightCron|cron' 'policy-invalid: impossible cron is rejected'
    Set-Policy "schedule:`n  timezone: 'Mars/Olympus'"
    Assert-Match (Get-PolicyError { Get-AutoUpgradeConfig -DshHome $tmp }) 'timezone' 'policy-invalid: unknown timezone is rejected'
    Set-Policy "budget:`n  candidateMinutes: 0"
    Assert-Match (Get-PolicyError { Get-AutoUpgradeConfig -DshHome $tmp }) 'candidateMinutes|budget' 'policy-invalid: non-positive budget is rejected'
    Set-Policy "retention:`n  reports: -1"
    Assert-Match (Get-PolicyError { Get-AutoUpgradeConfig -DshHome $tmp }) 'reports|retention' 'policy-invalid: negative retention is rejected'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL policy-schema-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS policy-schema-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
