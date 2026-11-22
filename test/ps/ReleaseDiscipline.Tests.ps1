#Requires -Version 7.4
# N9 release discipline: project versions use X.X.X-agent.X; host/legacy versions stay intact.
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$package = Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json
$collaboration = Get-Content -LiteralPath (Join-Path $root 'docs\COLLABORATION.md') -Raw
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
    Assert-DocumentMatch $collaboration '0\.1\.5-agent\.5[\s\S]*0\.1\.6-agent\.0' 'rules: concrete transition example'
    Assert-DocumentMatch $collaboration '第\s*[12]\s*位.*明确指示|第\s*1\s*位.*第\s*2\s*位.*明确指示' 'rules: first and second components require explicit producer direction'
    Assert-True (
        $collaboration -match 'M4 的需求实现与项目版本号、agent 序号无关' -and
        $collaboration -notmatch '(?i)(?:agent\.0.*(?:自动升级|候选)|(?:自动升级|候选).*agent\.0)' -and
        $plan -notmatch '自动升级候选版本'
    ) 'rules: M4 scope and automation are not gated by agent.0'
}

Write-TestBlock 'plan: N9 has behavior-first routes and acceptance boundaries' {
    foreach ($id in @('N9.0', 'N9.1', 'N9.2', 'N9.3', 'N9.4', 'N9.5', 'N9.6', 'N9.7', 'N9.8', 'N9.9')) {
        Assert-DocumentMatch $plan "(?m)^### $([regex]::Escape($id))\b" "plan: contains $id"
    }
    foreach ($term in @('live-activation-v1', 'Desktop Preparation DTO', 'tool-ab-v2', '验收目标', '先行测试', '施工状态（2026-11-17）', '交付边界', '第二次 rename')) {
        Assert-DocumentMatch $plan ([regex]::Escape($term)) "plan: retains $term"
    }
    Assert-True ($plan -notmatch '生产实现由后续施工会话完成') 'plan: stale pre-construction status removed'
    Assert-DocumentMatch $plan '尚未嵌入 Switch/Supervisor 生产调用链' 'plan: M4 contract-only boundary is explicit'
    Assert-DocumentMatch $plan '后续测量候选' 'plan: measured follow-ups are separated from committed N9 scope'
    Assert-True ($plan -notmatch '当前版本是 `0\.1\.3-rc\.5`') 'plan: stale current version removed'
    Assert-True ($plan -notmatch 'M1/M2.*不得.*完成') 'plan: stale milestone gate removed'
}

Write-TestBlock 'docs: current capability statements match delivered code and open N9 gaps' {
    Assert-True ($design -notmatch '描述 0\.1\.3-rc\.5') 'design: stale version removed'
    Assert-True ($design -notmatch '真实工具 A/B.*未实现') 'design: tool A/B is not described as unimplemented'
    Assert-True ($design -notmatch 'N8\.6 将升级|N8\.2 要求|N8\.3 先|N8\.4 再') 'design: delivered N8 work is not still described as pending'
    Assert-True ($design -match 'tool-ab-v2') 'design: current tool outcome protocol is named'
    Assert-True ($skill -notmatch '工具 A/B.*未接.*Postcheck') 'skill: stale tool A/B limitation removed'
    Assert-DocumentMatch $roadmap 'M2.*默认完成链已闭环' 'roadmap: M2 default path is delivered'
    Assert-DocumentMatch $roadmap 'M3.*端到端 DTO 已闭环' 'roadmap: M3 Prepare/Resume DTO is delivered'
    Assert-DocumentMatch $roadmap 'M4.*核心契约已交付.*生产接线未完成' 'roadmap: M4 contract delivery and wiring gap are distinguished'
    Assert-DocumentMatch $roadmap 'M5.*显式新装已交付' 'roadmap: M5 explicit install is delivered'
    Assert-DocumentMatch $roadmap 'N9.7 的 M4 能力当前是模块与入口契约，尚未嵌入 Switch/Supervisor 生产调用链' 'roadmap: M4 production boundary is explicit'
    Assert-DocumentMatch $roadmap 'Closed in N9\.1' 'roadmap: closed N9 residue is labeled as historical'
}

Write-TestBlock 'plan: approved N9 decisions are binding implementation constraints' {
    Assert-DocumentMatch $plan ([regex]::Escape('Desktop 自身不豁免“含自身全禁用”')) 'decision: Desktop itself remains in the all-disabled baseline'
    Assert-DocumentMatch $plan ([regex]::Escape('真实值守任务默认仅 DryRun，只有用户明确 Confirm 才创建')) 'decision: real duty tasks require explicit Confirm'
    Assert-DocumentMatch $plan 'automation 重建失败作为 self-update Switch 前硬门[\s\S]*切换后才发生失败，则进入 attention' 'decision: automation failure is a pre-Switch gate and post-Switch attention'
    Assert-DocumentMatch $plan ([regex]::Escape('旧 `-StagedActivation` 在 N9 先给迁移错误，下一受控版本再物理删除')) 'decision: staged flag migration error precedes physical removal'
}

Write-TestBlock 'plan: every committed N9 implementation task has an executable test file' {
    foreach ($relative in @(
        'test\ps\TransactionRecovery.Next.Tests.ps1',
        'test\ps\ActivationEvidence.Next.Tests.ps1',
        'test\ps\LiveActivationRollback.Next.Tests.ps1',
        'test\ps\AdapterRollbackFailure.Next.Tests.ps1',
        'test\ps\SupervisorOwnership.Next.Tests.ps1',
        'test\ps\Gates.Next.Tests.ps1',
        'test\ps\Sandbox.Next.Tests.ps1',
        'test\ps\DefaultPathContract.Next.Tests.ps1',
        'test\ps\DesktopPreparationContract.Next.Tests.ps1',
        'test\ps\PolicySchema.Next.Tests.ps1',
        'test\ps\PolicyDraft.Next.Tests.ps1',
        'test\ps\SelfUpdateHandshake.Next.Tests.ps1',
        'test\ps\AutomationBootstrap.Next.Tests.ps1',
        'test\ps\InstallNew.Next.Tests.ps1',
        'test\ps\ScanOnlineBudget.Next.Tests.ps1'
    )) {
        Assert-True (Test-Path -LiteralPath (Join-Path $root $relative) -PathType Leaf) "plan: test exists: $relative"
    }
}

Write-TestBlock 'docs: collaboration file is current-state only and retired history is gone' {
    Assert-True (Test-Path -LiteralPath (Join-Path $root 'docs\COLLABORATION.md') -PathType Leaf) 'collaboration: lives under docs'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'COLLABORATION.md'))) 'collaboration: stale root copy removed'
    Assert-DocumentMatch $collaboration 'AI 作者（编码 Agents）' 'collaboration: authors are coding agents'
    Assert-DocumentMatch $collaboration '附注（版本迁移）' 'collaboration: version migration is a footnote'
    foreach ($stale in @('2026-10-18', '2026-10-25', '姊妹项目', 'deepseek-v4.1-flash-1017', '本规范随项目演进')) {
        Assert-True ($collaboration -notmatch [regex]::Escape($stale)) "collaboration: retired history removed: $stale"
    }
    foreach ($readme in @('README.md', 'README.zh.md')) {
        $text = Get-Content -LiteralPath (Join-Path $root $readme) -Raw
        Assert-DocumentMatch $text 'docs/COLLABORATION\.md' "$readme links the collaboration norms"
        Assert-True ($text -notmatch '72\s*个 PowerShell|37\s*(?:项|个)?\s*Node') "$readme stale test counts removed"
    }
}

Write-TestBlock 'repository: historical artifacts are archived outside the root' {
    Assert-Equal 0 (@(Get-ChildItem -LiteralPath $root -File -Filter '*.tgz').Count) 'repository: no root tarballs'
    foreach ($directory in @('.review-debug-*')) {
        Assert-Equal 0 (@(Get-ChildItem -LiteralPath $root -Directory -Filter $directory).Count) 'repository: no root review-debug directories'
    }
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'tmp'))) 'repository: no root scratch tmp directory'
    Assert-True (Test-Path -LiteralPath (Join-Path $root 'artifacts') -PathType Container) 'repository: archived artifacts directory exists locally'
    $ignore = Get-Content -LiteralPath (Join-Path $root '.gitignore') -Raw
    Assert-DocumentMatch $ignore '(?m)^/artifacts/$' 'repository: local artifact archive stays untracked'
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
