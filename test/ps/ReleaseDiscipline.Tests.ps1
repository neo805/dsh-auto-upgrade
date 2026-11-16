#Requires -Version 7.4
# N8 release discipline: project versions use X.X.X-agent.X; host/legacy versions stay intact.
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$package = Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json
$collaboration = Get-Content -LiteralPath (Join-Path $root 'COLLABORATION.md') -Raw
$plan = Get-Content -LiteralPath (Join-Path $root 'docs\DEVELOPMENT-PLAN.md') -Raw
$roadmap = Get-Content -LiteralPath (Join-Path $root 'ROADMAP.md') -Raw
$design = Get-Content -LiteralPath (Join-Path $root 'docs\TECHNICAL-DESIGN.md') -Raw
$skill = Get-Content -LiteralPath (Join-Path $root 'skills\dsh-auto-upgrade\SKILL.md') -Raw
$changelog = Get-Content -LiteralPath (Join-Path $root 'CHANGELOG.md') -Raw

function Write-TestBlock {
    param([string]$Name, [scriptblock]$Body)
    & $Body
}
function Assert-DocumentMatch {
    param([string]$Text, [string]$Pattern, [string]$Name)
    Assert-True ($Text -match $Pattern) "$Name (pattern: $Pattern)"
}

Write-TestBlock 'release: project version uses the agent channel without rewriting the DSH host range' {
    Assert-DocumentMatch ([string]$package.version) '^0\.1\.5-agent\.(?:[4-9]|[1-9]\d+)$' 'release: N8 starts at agent.4 and may freely increment within 0.1.5'
    Assert-DocumentMatch ([string]$package.version) '^\d+\.\d+\.\d+-agent\.(0|[1-9]\d*)$' 'release: strict numeric agent suffix'
    Assert-True ([string]$package.version -notmatch '(?i)-rc\.') 'release: current project version no longer uses rc'
    Assert-Equal '>=0.2.0-rc.1 <0.3.0-0' ([string]$package.engines.dsh) 'release: DSH host rc range is not project-version legacy'
    Assert-DocumentMatch $changelog "(?m)^## \[$([regex]::Escape([string]$package.version))\](?:\s|$)" 'release: changelog has the current agent entry'
    Assert-DocumentMatch $changelog '(?m)^## \[0\.1\.5-rc\.3\](?:\s|$)' 'release: historical rc entries remain immutable'
    foreach ($name in @('README.md', 'README.zh.md', 'ROADMAP.md', 'docs\TECHNICAL-DESIGN.md', 'skills\dsh-auto-upgrade\references\desktop-upgrade.md')) {
        $text = Get-Content -LiteralPath (Join-Path $root $name) -Raw
        Assert-DocumentMatch $text ([regex]::Escape([string]$package.version)) "release: $name names the current project version"
    }
}

Write-TestBlock 'release: collaboration rules encode agent increments and producer-approved releases' {
    Assert-DocumentMatch $collaboration 'X\.X\.X-agent\.X' 'rules: version shape'
    Assert-DocumentMatch $collaboration 'agent\.4' 'rules: local agent work starts at agent.4'
    Assert-DocumentMatch $collaboration '第\s*3\s*位|第三位' 'rules: approved push increments the third component'
    Assert-DocumentMatch $collaboration 'agent\.0' 'rules: approved push resets agent to zero'
    Assert-DocumentMatch $collaboration '0\.1\.5-agent\.4[\s\S]*0\.1\.6-agent\.0' 'rules: concrete transition example'
    Assert-DocumentMatch $collaboration '第\s*[12]\s*位.*明确指示|第\s*1\s*位.*第\s*2\s*位.*明确指示' 'rules: first and second components require explicit producer direction'
    Assert-True (
        $collaboration -match 'M4 的需求实现与项目版本号、agent 序号无关' -and
        $collaboration -notmatch '(?i)(?:agent\.0.*(?:自动升级|候选)|(?:自动升级|候选).*agent\.0)' -and
        $plan -notmatch '自动升级候选版本'
    ) 'rules: M4 scope and automation are not gated by agent.0'
}

Write-TestBlock 'plan: N8 has behavior-first routes and acceptance boundaries' {
    foreach ($id in @('N8.0', 'N8.1', 'N8.2', 'N8.3', 'N8.4', 'N8.5', 'N8.6', 'N8.7', 'N8.8')) {
        Assert-DocumentMatch $plan "(?m)^### $([regex]::Escape($id))\b" "plan: contains $id"
    }
    foreach ($term in @('live-activation-v1', 'desktop-resume-v1', 'tool-ab-v2', '验收目标', '先行测试', '不修改生产代码', '不得删除第二次 rename 前重读')) {
        Assert-DocumentMatch $plan ([regex]::Escape($term)) "plan: retains $term"
    }
    Assert-DocumentMatch $plan '后续[\s\S]*候选' 'plan: ROADMAP follow-ups are separated from the committed N8 scope'
    Assert-True ($plan -notmatch '当前版本是 `0\.1\.3-rc\.5`') 'plan: stale current version removed'
    Assert-True ($plan -notmatch 'M1/M2.*不得.*完成') 'plan: stale milestone gate removed'
}

Write-TestBlock 'docs: current capability statements match delivered N1-N5 code' {
    Assert-True ($design -notmatch '描述 0\.1\.3-rc\.5') 'design: stale version removed'
    Assert-True ($design -notmatch '真实工具 A/B.*未实现') 'design: tool A/B is not described as unimplemented'
    Assert-True ($design -notmatch 'Switch 默认.*未.*live') 'design: default Switch limitation is stated precisely, not as stale implementation status'
    Assert-True ($skill -notmatch '工具 A/B.*未接.*Postcheck') 'skill: stale tool A/B limitation removed'
    Assert-DocumentMatch $roadmap 'M2.*(完成定义仍需校正|未闭环|进行中)' 'roadmap: M2 remains open for N8.1 terminal-state closure'
    Assert-DocumentMatch $roadmap 'M3.*(进行中|未闭环|N8\.4)' 'roadmap: M3 remains open until core/Desktop closure'
}

Write-TestBlock 'plan: every committed N8 implementation task has an executable test file' {
    foreach ($relative in @(
        'test\ps\CoreActivation.Next.Tests.ps1',
        'test\host-probe.next-stage.test.mjs',
        'test\ps\DesktopSafety.Next.Tests.ps1',
        'test\ps\DesktopResume.Next.Tests.ps1',
        'test\ps\EvidenceDurability.Next.Tests.ps1',
        'test\ps\ToolOutcomeEvidence.Next.Tests.ps1',
        'test\ps\Efficiency.Next.Tests.ps1',
        'test\ps\Runner.Next.Tests.ps1'
    )) {
        Assert-True (Test-Path -LiteralPath (Join-Path $root $relative) -PathType Leaf) "plan: test exists: $relative"
    }
}

Write-TestBlock 'architecture: fixed bundle shape and production opt-in remain intact' {
    Assert-DocumentMatch $collaboration 'bundle 装载' 'architecture: bundle loading retained'
    Assert-DocumentMatch $collaboration '永久不做 UI|不做 UI' 'architecture: UI non-goal retained'
    Assert-DocumentMatch $collaboration '真实 Electron.*(显式|opt-in)|opt-in.*真实 Electron' 'architecture: real Electron acceptance remains explicit opt-in'
    Assert-True ($plan -notmatch '推倒重写|大爆炸重写') 'architecture: no big-bang rewrite proposed'
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL release-discipline: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS release-discipline: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
