# dsh-auto-upgrade

[English](README.md) | 中文

**版本：** `0.1.5-agent.4`（就绪覆盖度修复：预演现在还会把 preset/loader 名称逐个按目标核心的 exports 解析，并真的创建一个模型会话，因此“插件全 active 但预设组合失败”的清单不会再被判为就绪；Desktop 本体升级仍由用户点击应用更新完成。沿革：`0.1.4-rc.1` 是模型投递 Web 会话验收过的构建，`0.1.4-rc.2` 是其文档定稿包，`0.1.4-rc.3` 是 live 路径收口包；取代已 pack 的 `0.1.3-rc.5`，后者不可复用）。N1–N5 已从“fixture 证明原语”收拢为一条受测主链：`tool-ab-v1` 证据是 Verify/Promote/Postcheck/Commit 的硬门禁，v5 证据的 `planHash` 覆盖完整矩阵；每次切换后都从实际 package root 重解本体身份，升级只提交新产物、回退只提交被还原的基线；supervisor 持久化不可变意图、围栏迟到属主、每次 worker 入口都要求批准；live supervisor 只接受 promoted core 事务，停机可证、凭据与路径脱敏、最终宿主保活并落盘 `candidateVersion` / `finalHost` 证据；分批激活失败会回滚重探、隔离单插件，并把基础设施异常转为 ATTENTION。Web 实机验收已完成，包括隔离真实宿主的 live 验收（`WebLive.Acceptance.ps1 -RealWeb`，committed 并落盘最终宿主证据）。Desktop 准备已交付：插件用隔离预演验证 Desktop 清单在目标核心下的可启用性，产出 `desktop-upgrade-pending.json` 与根级提醒；你点击应用更新。重启后的 durable resume 是 N8.4，当前不能称为已完成的执行器。第一次真实 Desktop 验收暴露了缺口：本体升级完成、清单也收敛了，但一份从 `0.2.1-rc.2` 冻结拷贝的 `preset-cordis` 覆盖层仍写着 `@deepseek-ai/dsh-tool-subagent-control/list-agents`，而 `0.2.2-rc.3` 已不再导出该子路径，导致所有插件 fiber 显示 active、新会话却起不来。本包补齐：加载器名称静态解析（preset 级引用阻断）、真实 `session/create` 冒烟、以及锁定预演版本的续测协议。`0.1.5-rc.3` 关闭了第二次真实验收暴露的问题：候选启动与生产守护进程共享状态，`billion-context` 0.1.215 预演把生产 0.1.214 代理轮换掉约 36 秒；现在每个提交前候选宿主都在私有 XDG/TEMP 沙箱中启动，若候选启动期间生产守护状态变化，闸门以 `EXTERNAL_STATE_TOUCHED` 失败。DSH 基线 `0.2.2-rc.2`；测试影子 `web` 已完成真实本体切换（`0.2.2-rc.2 → 0.2.2-rc.3`）与 `@changfenhuang/dsh-genui` 0.14.0 → 0.16.0 升级）· [变更日志](CHANGELOG.md) · [需求文档](docs/REQUIREMENTS.html) · [开发计划](docs/DEVELOPMENT-PLAN.md) · [路线图](ROADMAP.md)

> **环境约定：** 本机 `web` 是开发 auto-upgrade 的测试影子 profile；DSH Desktop 才是生产 profile。针对 `web` 的测试与切换不会触碰 Desktop 的 Electron 托管运行时。

一个 DSH（DeepSeek Harness）bundle：扫描你已安装的 profile 有没有更新，把更新装进
隔离的 home 里建候选、过闸门，最后用**两次目录 rename** 完成切换——回滚不需要网络、
也不需要重装。

> **开发中。** 当前是 `0.1.x`：只读扫描、插件与 DSH 本体候选流水线、可逆切换，以及真实的
> 测试影子 `web` 的 DSH `0.2.2-rc.2 → 0.2.2-rc.3` 切换今天就能用。v0.3 的 policy、持久 supervisor、
> live activation 编排与失败分层模块已实现并有单元测试；宿主内 probe 已能创建 scoped agent
> 并真实执行工具，A/B 证据已绑定 promoted core candidate 的 Postcheck 与 Commit。
> N8.1 仍需把最终 live activation 证据与 Transaction/job 终态统一，N8.3/N8.4 覆盖 Desktop
> 隔离与 durable resume。当前包为 `0.1.5-agent.4`，agent 后缀已是唯一在用的项目版本通道。
> 下表是诚实的现状，不是愿景。

## 今天能做什么

| 能力 | 状态 |
|---|---|
| 只读扫描：逐 profile 依赖清点、来源分类（npm / file / link / git）、engine + peer 闸门、快照、报告、根目录入口文件 | ✅ |
| 候选构建（隔离 home，自带 `node_modules`）、门禁前后结构复验、全流 YAML 形状 dump 闸门、带 token 的隔离启动探针、单调整门 deadline、有界流式 capture 与安装超时 | ✅ |
| DSH 本体候选验证（global-npm `packageRoot`）：精确版本安装到隔离 prefix、Node 要求读取候选自身 `engines.node`、嵌套闭包/reparse 检查、完整 profile 克隆、候选 shim；任何已部署 bundle 被 skip 即硬失败 | ✅ 已在测试影子 web 实测 0.2.2-rc.3 |
| 覆盖整个候选 profile（含 `node_modules`）的内容指纹，以及事务/证据身份与当前 Home 路径绑定 | ✅ |
| 切换（两次 rename）、回滚（反向 rename）、提交；每次 rename 前重新证明 base/候选/quarantine 身份，补偿只恢复已证明的原版 | ✅ |
| transaction manifest：一个外层 Home 仅一个非终态事务；所有 live-touching 动作在写盘/rename 前核验所有权 | ✅ |
| 切换后复验：`-Postcheck` 启动 live 宿主、要求 `pluginInventory/list` RPC 应答与 `tool-ab-v1` suite v5 工具证据，并写出绑定持久 attempt、单一宿主 descriptor 的机器 attestation；升级 Commit 必须有匹配的 passed 证据，boot-only v3/v4 不能提交升级 | ✅ |
| 逐动作 readiness：`Get-AutoUpgradeReadiness` 对 9 个标准动作返回封闭的 `ready / deny / model-required` envelope；表外动作、不支持 schema、缺失事实或求值异常均不 ready | ✅ |
| 回滚后复验：Restore、Switch Rollback 与自动回滚把恢复后的原版作为 `scene=live-base` 探活，返回物理/健康/总耗时；健康失败时写 ATTENTION，不宣称生产可用 | ✅ |
| Committed 后回退：以新 txnId / `kind=revert` 建反向事务，不改写旧 committed 历史，失败可恢复当前版本 | ✅ |
| DSH 本体经同一两次 rename 事务切换/回退：只移动 `packageRoot`，全局 shim 不动；提升后按 promotion 身份比对宿主；进程闸拒绝替换正在被 live 宿主执行的 `packageRoot` | ✅ 测试影子 web 已切换 0.2.2-rc.3 |
| 多 profile core 影响域：除 target、Desktop 和配置跳过外，所有共用 profile 都复制状态、挂载依赖；每个 profile 先过 bundle 层 dump 与 merged `--dump-config` 配置门，声明 `dsh-web-app` 的再追加 boot；headless-only 标为 config-only。任一失败阻断提升，报告记录排除原因 | ✅ 已代码化，跳过项显式 |
| 候选 bundle 隔离：`-IsolateBundles` 只禁用可隔离的插件 bundle，保留 base/web-app 运行时，每批最多 5 个启用，失败拆到单个 bundle，只把崩溃 bundle 的 entry 持久化为 `disabled: true` | ✅ 候选 Verify |
| Switch staged activation：`-StagedActivation` 仅对 core 事务，在两次 rename 后重复“全禁用 → 分批启用 → final”，probe 证据写入 `shadow/<txn>/staged/`，失败走 rollback | ✅ opt-in；N8.1 将默认完成链绑定到最终 live 证据 |
| 持久 supervisor：`AutoUpgrade.Supervisor.psm1` 与 `Invoke-AutoUpgradeSupervisor.ps1` 以 `queue/<txnId>/job.json` 保存不可变意图、revision、lease/fencing、heartbeat，终态幂等重放，未确认 intent 显式进入 ATTENTION 对账 | ✅ 模块/CLI 已测；`live` handler 消费 promoted core 事务，scan/verify handler 仍未接线 |
| Live activation 与失败分层：`AutoUpgrade.LiveActivation.psm1` 先停受管宿主（停机不可证即冻结），再提交启用集，随后启动并探针；baseline 回滚 core，batch 隔离失败插件，final 回撤到已验证子集，foreign host 永不 kill | ✅ 注入回调编排、隔离真实 Web adapter 与 supervisor live 路径已测；N8.1 统一其证据与 Transaction Commit |
| 工具级 A/B 矩阵：`AutoUpgrade.ToolProbe.psm1` 用同一 plan/scene 比较，分类 regression / official absorption / pre-existing / warning / invalid evidence；`Invoke-AutoUpgradeToolProbe.ps1` 写出 `tool-ab-v1` suite v5，其 `planHash` 覆盖完整矩阵，并作为 Verify/Promote/Postcheck/Commit 硬门禁 | ✅ 模块 + fixture CLI 已测；真实 A/B 已在 promoted core candidate 上执行 |
| 失效即拒绝：DryRun 与真实动作共享所有权判定；无效 Home 返回单行 JSON；预期领域失败 exit 2，未知 I/O exit 1；锁忙返回 `status=locked` | ✅ |
| 执行器部署：源/目标文件树 hash 自校验、镜像同步、受控替换到 `$DSH_HOME/auto-upgrade/scripts/`；部署返回结构化 readiness，失败时向模型给出 `EXECUTOR_NOT_READY / model-required`；源树无效或 stamp 发布失败时保留/恢复最后一份可用执行器树与 stamp | ✅ |
| 有界证据保留：每 profile 5 份快照、30 组完整报告（scan / verify / revert）与 30 份扫描基线；快照 staging 后一次发布，按嵌入的 UTC 时间排序，非法/半成品证据保留并计数，单边报告保持不动；attestation 按解析后的 txnId 归属，孤儿随事务清理；活动/损坏事务时暂停清理 | ✅ |
| 功能探针矩阵（工具级 A/B 对照现役） | ✅ 真实宿主 transport，已绑定 promoted-candidate Postcheck 与 Commit |
| 双端编排：先在 Web 验证，再准备 Desktop | ⏳ rehearsal/prepare 已交付；N8.4 durable resume 待完成 |
| 自更新链 + 定时值守会话（自动化任务） | ⏳ 计划中（M4） |
| 从零安装新插件；自然语言改配置 | ⏳ 计划中（M5） |

早期版本已在 Web 上做过两次真实升级的端到端实测（`clearai-dsh` 0.5.5 → 0.5.6、
`@changfenhuang/dsh-genui` 0.13.0 → 0.14.0，一次一个）。本版本完成了测试影子 `web` 的
DSH 本体 `0.2.2-rc.2 → 0.2.2-rc.3` 真实切换，随后又完成
`@changfenhuang/dsh-genui` 0.14.0 → 0.16.0 升级，均含 `tool-ab-v1` A/B 证据、
Postcheck 与 Commit。`dsh-tool-ocr` 0.1.3 被 boot 闸门拒绝（它 import 了 0.2.2 已移除的
`installSettingsSection`），候选已 abort，live 保留 0.1.1——这是闸门按预期工作，不是缺陷。
`dsh-auto-upgrade-0.1.5-agent.4.tgz` 是守护隔离修复包：提交前候选宿主使用私有 XDG/TEMP 沙箱，闸门对生产守护状态做前后指纹并在变化时以 `EXTERNAL_STATE_TOUCHED` 失败，根依赖主版本回退阻断提升，新装插件会被加入候选 bundle 列表。`dsh-auto-upgrade-0.1.5-rc.2.tgz` 是就绪覆盖度修复包（含两个 Desktop 执行器、预演协议、加载器静态解析、会话冒烟与测试）；`0.1.5-rc.1` 是首个 Desktop 准备/续测 tarball，已被取代；`dsh-auto-upgrade-0.1.4-rc.3.tgz` 是 live 路径收口 tarball（含真实宿主进程树归属与 journal 推导 profile 路径两处修复）；`0.1.4-rc.2` 是 Web 验收代码的文档定稿包，`0.1.4-rc.1` 是验收构建；
rc.5 的安装与 Web BootGate 证据记录在交接报告中，而不写回包内文档，避免
tarball 内文档指向旧构建。上述本体与插件升级均由模型投递的 DSH Web 会话执行，
会话报告与事务证据保留供人工过目；Desktop 尚未执行真实事务。
T0–T7 工作由 **3,666 条 PowerShell 断言（60 个文件）+ 36 个 Node 测试**覆盖，
在 R15 的 `closed-unverified` 持久化重试、owner 感知终态恢复、Preview-or-Apply Postcheck、
DSH 0.2.2 bundle skip/启动证据、registry 回退与显式选择策略、reparse 拒绝、保留证据 shape
校验与 TEMP 脱敏之外，新增候选完整状态复制、core 路径/证据绑定、启动日志增量、宿主 RPC
Postcheck 证据、`not-deployed` 扫描分类、执行器进程过滤与 runbook 契约覆盖；并保留 R14/R13
的恢复、证据、脱敏与保留覆盖，以及既有的候选漂移、恢复、超时与部署测试。Desktop 尚未执行
真实事务。

## 前置条件

- Windows 10/11 + PowerShell 7。
- 一个你想维护的 DSH profile（开发与实测覆盖 `0.2.1-rc.2`、`0.2.2-rc.2` 与 `0.2.2-rc.3`；
  测试影子 `web` 已切到 `0.2.2-rc.3`；`engines.dsh` 为 `>=0.2.0-rc.1 <0.3.0-0`）。
- `PATH` 上有 `pnpm`——插件候选构建会往隔离 profile 里装依赖。
- 本体候选还需要满足候选自身 `engines.node` 的 Node，以及能跟解析出的 node 配套使用的 `npm`。
- 目标版本没进过本地 store 时需要网络。

## 快速上手

```powershell
# 1) 把 bundle 装进某个 profile，然后重启一次宿主
dsh plugin --profile web add <path-to>\dsh-auto-upgrade-0.1.5-agent.4.tgz

# 2) 技能目录里出现两个技能；扫描只读
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeScan.ps1 -Profiles web

# 3) 在隔离 home 里建候选并过闸门（生产不动）
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -Profile web -Plugin clearai-dsh -Spec 0.6.0

# 4) 停宿主 → 预演 → 切换并写出 Postcheck attestation
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck
# 若切换时没有带 -Postcheck，可在 promoted 状态单独复验：
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Postcheck
# 随后按平时方式启动宿主并确认服务正常

# 5) 只有 passed 的健康证据存在时才能提交；或退回
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Commit
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1 -TxnId <id>

# 6) Committed 后想回退：创建独立反向事务，再走 DryRun/Confirm/Postcheck/Commit
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeRevert.ps1 -TxnId <committed-id> -Confirm
```

工具级 A/B 可用相对 fixture（`<FixtureRoot>/<scene>/<fixture>.json`，含 `tools` 与 `results`）
在不调用模型的情况下生成报告；fixture 名拒绝目录穿越/绝对路径，`-FailOnVeto` 时回归以退出码 2
失败。真实宿主路径由 `lib/host-probe.js` 创建 scoped agent 后执行工具，测试影子已用两个隔离
`web` 宿主跑通 `markitdown`；fixture 入口仍作为确定性后备：

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeToolProbe.ps1 `
  -PlanPath .\tool-plan.json -FixtureRoot .\tool-fixtures -OutPath .\tool-report.json -FailOnVeto
```

DSH 本体候选走同一条流水线，只需 `-TargetType Core`；当前只接受已证明的 global-npm
`packageRoot` 闭包。在生产 profile 的 bundle 兼容前，请只在**隔离** prefix/home 中演练：

```powershell
$prefix = "$env:TEMP\au-core-runtime"
$home   = "$env:TEMP\au-core-home"
# 先把 0.2.2-rc.2 装进 $prefix，并建一个包含待测 bundle 的一次性 profile
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 -DshHome $home `
  -DshCommand "$prefix\dsh.cmd" -Profile <canary-profile> -TargetType Core `
  -Plugin '@deepseek-ai/dsh' -Spec 0.2.2-rc.3
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -DshHome $home `
  -DshCommand "$prefix\dsh.cmd" -TxnId <core-txn> -Confirm -Postcheck
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -DshHome $home `
  -DshCommand "$prefix\dsh.cmd" -TxnId <core-txn> -Commit
```

本体验证器会拒绝任何跳过已部署 bundle 的候选。本机影子 `web` profile 在更早的切换前已停用
`dsh-lit-search`、`dsh-secret-scrub`、`dsh-agent-teams-concourse`；这些包仍作为依赖保留，
扫描会把它们标为 `not-deployed`，而不再误报运行时冲突。停用 `dsh-secret-scrub` 是影子
环境的明确取舍，不是通用建议。

切换**不会**替你停宿主：运行中的 DSH 握着文件句柄，先停它。`-Postcheck` 会在新的
现役 profile 上临时启动宿主、探活后杀掉整棵进程树，并写出与 txn/live 身份绑定的机器
attestation；随后仍需按平时方式启动宿主（本机用 `$DSH_HOME\DSH-Hidden-Launcher.vbs`）。
Postcheck 失败会自动回滚；**没有 passed attestation 时 Commit 会拒绝**。切换过程中任何
一步失败都会补偿回原状态，全程不删除——被换下的目录移进 `quarantine/`。回滚完成后，
Restore / `-Rollback` 还会对恢复后的原版运行 `live-base` 探针；原版不健康时入口保持
`ATTENTION`，不会把“目录已恢复”写成“生产可用”。探针会保存并恢复
`settings.yaml` / `compatibility.json`，不把临时启动的运行期写入留在回滚现场。`dsh` 不在
`PATH` 时给 Restore 传 `-DshCommand`。

Committed 后回退使用 `Invoke-AutoUpgradeRevert.ps1`：它以旧 committed 事务为来源创建
新的 `kind=revert` 事务，不改写旧历史；当前新版会留在新事务的 quarantine 中作为 redo
来源。该入口仍只属于人工 apply 技能，模型不能自行调用。

## 它怎么组成

| 层 | 干什么 | 为什么在这一层 |
|---|---|---|
| **bundle** | 一条 `insert` 行 + 轻量技能注册器与执行器部署 | 像普通插件一样装、启、停、删干净 |
| **skill** | 判定：兼容、安全、重叠、本地 fork；另有一个仅人工的执行闸门 | 每版都要重写的知识 |
| **脚本** | 扫描、快照、闸门、提升、回滚 | 确定性、离线、零 token |

注册器**不 import 任何 `@deepseek-ai/*`**，只通过 `inject: ["skills"]` 拿注册表。这是
刻意的：帮忙的工具不能成为升级当天被版本闸门拒载的那一个。

## 闸门到底看什么

- `dsh --profile <p> --dump-default-config`：只合成 bundle 层，用户 patch 层坏了也挡
  不住它。非零退出即失败；退出 0 还必须在**完整输出流**上产出非空、顶层为 YAML 序列的
  内容，不能只验保留的尾部。`patch: entry … not found` 警告在全文计数，不会被忽略。
- 每一条 `engines.dsh` 与 `@deepseek-ai/dsh-*` peer，都拿宿主实际发货的版本来比对。
  **磁盘上找不到的 peer 记为「不可解析」而不是失败**——客户端包被编进 Web 客户端，
  不存在不等于被移除。
- 在 `--port 0` 上做隔离启动：用启动行打印的**完整 URL**（含一次性 token）在内存中探活；
  带 token 时要求 HTTP 200 且出现 `__DSH_BOOT__`，无 token 的降级探针才保留 `401` 存活
  语义。证据 URL 不保留 query token。日志增量读取、内存有界，整门有时间上限和清理预算。
  `live-candidate` Postcheck 使用 `boot-web-v1` 宿主 RPC，并叠加 `tool-ab-v1` suite v5
  工具证据；`live-base` 保持 v3（需要宿主 RPC 时为 v4）。suite v1/v2 证据必须按当前宿主
  与计划绑定重跑；boot-only v3/v4 不能提交升级。
- 每份 Verify 报告与事务都记录规范化的宿主身份摘要。Promote、Postcheck、Commit 会拒绝
  不同宿主，因此“第二台宿主静默 skip 目标、但 HTTP 200”不足以授权提交。本体事务还会
  分别记录验证时的 base 宿主与提升后的 promotion 宿主。
- 事务记录 `targetKind=profile|core`。profile 的路径与指纹不变；core 路径指向 global-npm
  的 `packageRoot`，其小型 manifest/ownership 向量避免每次身份检查都重算 12 万文件闭包。
- 门禁前后各做一次候选形状复验；boot 期间改写 exact 目标或删除声明依赖的候选不能进入
  verified/promote。
- **没有声明 = `unknown/no-declaration`，不是缺陷**：记录在案但保持 hold。坏 range、
  peer 无法解析、宿主版本未知同样是 `unknown`，但各有 kind 并进入待决队列，不再被
  “无风险”文案掩盖。
- `-NoBoot` 只用于排练：产生 `rehearsed`，永远不可提升；真实候选必须同时具备 dump +
  boot 证据和写完的报告。
- failed 事务若无法证明 live 仍是原 base，普通 Restore 会拒绝触碰生产。人工核验后可运行
  `Restore-AutoUpgrade.ps1 -CloseFailed`，只把事务收敛为 `aborted`，不修改 live。
  CLI 的 `changed` 表示所有已持久化变化（record/attestation/entry 等），不只代表生产
  rename 是否发生。

## 安全与降级

- 扫描不改动 `$DSH_HOME/auto-upgrade/` 之外的任何东西（外加一个入口文件）。
- 切换把现役 profile 移进 `quarantine/<txn>/original` 而不是删掉，并在第一次 rename
  之前落恢复意图；回滚同样先落 `rolling-back` 意图和稳定 `discarded` 路径，双向崩溃
  都可重放。
- DryRun 不能与 `-Rollback/-Commit` 组合；每次只接受一个动作，冲突在加锁和写盘之前拒绝。
- 一个外层 `$DSH_HOME` 同时只允许一个非终态事务；旧事务不能在新 owner 存在时继续 Commit/Rollback。
- `Commit` 必须核验与当前 txn / live 身份、suite 和哈希匹配的 passed Postcheck attestation；
  回滚还必须先有当前 `live-base` 健康决定，入口才可描述生产已恢复。
- 候选与现役必须在同一卷上，切换才是原子的。
- 注册器把执行器部署在包外，自更新时不会把「正在升级自己的那个东西」删掉。
- **永不提供 UI**：所有配置都在会话里对模型说。

## 已知边界

- 插件一次只处理一个。DSH 本体升级已在测试影子 `web` 实测：`0.2.2-rc.2 → 0.2.2-rc.3`
  切换，随后 `@changfenhuang/dsh-genui` 0.16.0 已在新 core 上提交；`dsh-tool-ocr` 0.1.3
  被 boot 闸门拒绝并 abort。分批启用、失败隔离与子集降级已由
  `FailurePolicy` / `LiveActivationClosure` 覆盖，默认切换路径仍是单次 boot。Desktop
  应用更新与共享 Home 的混合版本运行仍不在范围内（M3）。
- 本体提升只接受已证明的 global-npm `packageRoot` 闭包；portable-runtime/Desktop 形态在
  闭包被证明前一律 fail-closed。Commit 在提升前使用 Verify 的 base 宿主身份，提升后使用
  记录的 promotion 宿主身份；revert 没有 promotion 身份，由 Postcheck 绑定。
- Postcheck 是 `boot-web-v1` 宿主 RPC 健康证据加 `tool-ab-v1` suite v5 工具证据：升级 Commit
  要求 A/B 矩阵的 `sceneB` 指向本事务候选，因此 boot-only v3/v4 不能提交升级。它仍不等于
  正常宿主完整功能或 Desktop 健康；回滚后的 `live-base` 也受同一限制。报告记录物理/健康/
  总耗时，但把有界进程清理计入后，不硬性承诺 AC-4 的 10 秒目标。
- Committed 后 Revert 依赖旧事务的 quarantine 仍存在且 live 未被后续事务接管；不会用 snapshot replay。
- 功能回归由绑定事务候选的工具级 A/B 矩阵证明：宿主内 probe 启动真实 `dsh web`、创建
  scoped agent、执行计划内工具后销毁；协议在第一次执行前选定，失败后绝不换协议重试。
  无法证明的矩阵记为 invalid evidence，不是通过。
- 仅支持 Windows；候选构建需要 `pnpm`，冷 store 时需要网络。
- Verify 必须显式给出 `Plugin` 与 `Spec`；移动 dist-tag 与没有精确目标的 `SkipInstall`
  不能成为可提升候选。
- 尚未发布到 npm：从 tarball 安装。

## 作者与维护声明

- **按版本区间的作者**
  - `0.1.0` – `0.1.1-rc.3`：**DeepSeek-V4.1-Flash-1017**（AI 模型，通过 DeepSeek Harness 编码）。
  - `0.1.1-rc.4` – 至今：**moonshotai-kimi-k3.1-pro**（规划与审查）、
    **deepseek-v4.1-flash-1017**（执行与测试）。
- **出品人 / 仓库管理员**：KEI.NEO（@neo805）—— 人类出品人，对本仓库内容负责。
- **维护范围**：这是出品人的个人业余（Vibe Coding）项目。公开仅为分享，
  **不对项目本身承诺任何源于外部需求的维护与更新**。
- **协作政策**：本仓库**不开启 Issues，不接受 Pull Requests**。欢迎在 MIT 许可下 fork
  后自由演进。
- **免责**：软件按“现状”提供，无任何明示或默示担保（详见 LICENSE）。生产环境使用前
  请自行评估。

## 致谢与许可

MIT。候选事务的词汇（staged / quarantined / promoted / rolled back）沿用
[@linxin666/dsh-doctor](https://github.com/zhu1090093659/dsh-web)（BSD-3-Clause），
本项目用 PowerShell 重新实现；技能注册器的形态沿用官方
`@deepseek-ai/dsh-skill-badge`（MIT）；`dsh-plugin-guide`、`dsh-plugin-check` 与
`awesome-dsh-plugin-feed` 分别作为判定知识、注册表检查与更新源的参考。





