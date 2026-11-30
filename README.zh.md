# dsh-auto-upgrade

[English](README.md) | 中文

**版本：** `0.1.5-agent.15` · [变更日志](CHANGELOG.md) ·
[需求文档](docs/REQUIREMENTS.html) · [开发计划](docs/DEVELOPMENT-PLAN.md) ·
[路线图](ROADMAP.md) · [协作规范](docs/COLLABORATION.md)

`dsh-auto-upgrade` 是一个 DSH（DeepSeek Harness）bundle：扫描已安装 profile 的更新，
在隔离 home 中验证候选，最后用**两次目录 rename** 完成切换。回滚是反向 rename，
不需要网络，也不需要重装。

> **当前状态。** N9 的安全与所有权收口已交付：回滚会重新校验来源边界，degraded
> live activation 会如实记录终态，Supervisor 保持单 owner，daemon 身份绑定进程启动
> 时间与可执行文件，大配置不再被截断，Desktop prepare/resume 共用同一 DTO，
> policy、显式新装与自更新契约都有测试覆盖。
>
> **交付边界。** M4 的自更新 handshake 与 automation bootstrap 目前是模块与入口契约，
> 尚未接入 Switch/Supervisor 生产链。Desktop 应用更新始终由用户点击 Electron 完成；
> N9 没有执行真实 Desktop 事务、真实计划任务或真实生产升级。

## 今天能做什么

| 能力 | 状态 |
|---|---|
| 只读扫描：逐 profile 依赖清点、来源分类、engine/peer 检查、快照、报告、有界在线查询预算 | ✅ |
| 插件候选：隔离 home、精确 Spec 安装、完整 profile 克隆、结构复验、dump 与带 token 的 boot 闸门 | ✅ |
| 本体候选：global-npm `packageRoot`、隔离 prefix 精确安装、候选自身 `engines.node`、闭包/reparse 检查、候选 shim | ✅ |
| 事务：两次 rename 切换与回滚、持久恢复意图、每个边界前重验身份、只补偿到已证明的原版 | ✅ |
| Supervisor：每个队列一个非终态 job、owner 进程身份、lease/fencing、heartbeat、终态幂等重放 | ✅ |
| Live activation：停机并证明宿主已停、分批启用、隔离失败、保留最终宿主、写出 Commit 消费的 `live-activation-v1` 证据 | ✅ |
| Desktop：带备份哈希的 prepare、版本化 preparation DTO、重启后 durable resume；Electron 更新仍由用户点击 | ✅ prepare/resume |
| Policy：单一 `policy.yml` 的 schedule/mode/scope/budget/rollout/retention schema；自然语言修改只产出纯草案与 diff，不直接写盘 | ✅ |
| 显式新装：必须由用户给出包名与 Spec，歧义即拒，复用 Verify 的 `-AddBundle`，不直接调用 npm/pnpm | ✅ |
| 自更新契约：N 以子进程调用 N+1，带 `--contract-version`，校验 JSON handshake，不导入候选模块 | ✅ 仅契约层 |
| Automation bootstrap：默认 DryRun；显式 Confirm 且注入 scheduler port；任务所有权与窗口 claim 幂等 | ✅ 仅契约层 |
| 证据与 readiness：有界保留、可重算的工具 A/B outcome、封闭 readiness envelope、结构化 CLI 失败 | ✅ |

## 前置条件

- Windows 10/11 + PowerShell 7。
- 一个你想维护的 DSH profile。
- `pnpm` 在 `PATH` 上，用于插件候选构建。
- 本体候选需要满足候选自身 `engines.node` 的 Node，以及能配套使用的 `npm`。
- 目标版本未缓存时需要网络或已热的包缓存。

bundle 的 `engines.dsh` 为 `>=0.2.0-rc.1 <0.3.0-0`，无运行时依赖。

## 快速上手

```powershell
# 1) 把 bundle 装进某个 profile，然后重启一次宿主
dsh plugin --profile web add <path-to>\dsh-auto-upgrade-<version>.tgz

# 2) 首次（以及每次升级插件后）物化运行时脚本
pwsh -File $env:DSH_HOME/profiles/web/node_modules/dsh-auto-upgrade/scripts/Install-AutoUpgradeRuntime.ps1 `
  -DshHome $env:DSH_HOME -Force

# 3) 扫描只读
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeScan.ps1 -Profiles web

# 4) 在隔离 home 中构建并过闸门
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -Profile web -Plugin <plugin-name> -Spec <exact-version>
```

`$env:DSH_HOME/auto-upgrade/scripts` 这份运行时副本是命令行唯一该运行的位置，带
`.scripts-version` 标记。陈旧副本会硬拒执行（`DEPLOYED_SCRIPTS_STALE`），而不是用旧闸门
去除旧地升一个新 core；`Scan` 会把版本漂移报成待办项。`dsh plugin add` 本身不会创建这份
副本，物化由 `Install-AutoUpgradeRuntime.ps1` 完成。

**本体**事务的默认完成链由 Supervisor 承担；单独执行 `Switch -Commit` 不是本体完成链：

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck

pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSupervisor.ps1 `
  -QueueRoot $env:DSH_HOME/auto-upgrade -TxnId <id> -Kind live -Profile <profile> -Start -Confirm
```

只有 `committed` 或显式隔离后的 `committed-degraded` 才算完成；`attention`、
`rolled-back`、`failed` 都按失败报告。

候选 core 能启动但某个 bundle 拒绝加载时，闸门会把失败归因到具体 entry
（`refusalClass`、`failingEntries`；运行时契约白名单为 `BUNDLE_REFUSED_CONTRACT`，
`engines`/peer 区间为 `BUNDLE_REFUSED_DECLARATION`）。本体 `Verify` 会自动用一次 bundle
隔离重试该候选——被点名的 entry 写进 `disabled: true`，升级继续——除非显式传
`-NoAutoIsolate`。报告里的 `nextActions` 按优先级给出决定，第一条是“隔离不兼容插件并继续”，
而不是“挂起本体升级”。

**插件**事务在 Verify 与 Postcheck 之后，由用户显式执行：

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Commit
```

切换不会替你停宿主；运行中的 DSH 握着文件句柄，先停正确的宿主。恢复使用
`Restore-AutoUpgrade.ps1`；Committed 后回退使用 `Invoke-AutoUpgradeRevert.ps1`
创建独立反向事务。

## 它怎么组成

| 层 | 职责 |
|---|---|
| **bundle** | 一条 `insert` 行、技能注册与执行器部署；像普通插件一样可装、可停、可删干净 |
| **skill** | 判定：兼容、安全、重叠、本地 fork；另有一个仅人工的执行闸门 |
| **脚本** | 确定性的扫描、快照、闸门、提升、回滚与证据 |

注册器不 import 任何 `@deepseek-ai/*`，只通过 `inject: ["skills"]` 拿注册表。帮忙的
工具不能成为升级当天被版本闸门拒载的那一个。

## 闸门与安全

- 配置闸门读取**完整** stdout 流，要求顶层 YAML 序列非空；超过捕获预算即 fail closed。
  有界诊断 tail 绝不作为闸门输入。
- 受管子进程以 suspended 方式创建，先 Assign 到 Job Object，再 Resume；子进程无法在
  `CreateProcess` 与 Assign 之间逃逸。
- 候选与现役必须在同一卷上。每次 rename 前重新证明 base/candidate/quarantine 所有权；
  补偿只恢复已证明的原版。
- Commit 必须有与当前事务、live 身份、suite 和文件哈希匹配的 passed attestation。
  degraded 激活必须写 `committed-degraded` 且 failed bundle 集合一致。
- Postcheck 启动 live 宿主，要求 `pluginInventory/list` 应答，并记录 `tool-ab-v2` suite
  工具证据；boot-only 证据不能授权升级。
- 活 owner 存在时，Supervisor lease 不能授权第二个 worker；陈旧 fencing token 在 adapter
  产生任何副作用之前被拒绝。
- Desktop prepare 与 resume 共用同一 preparation schema 和备份哈希。未获明确批准的
  live patch 身份变化会在任何 mutation 之前以 `LIVE_IDENTITY_DRIFT` 拒绝。
- 扫描不改动 `$DSH_HOME/auto-upgrade/` 之外的任何东西（外加一个入口文件）。证据保留
  有界，活动或损坏事务期间暂停清理。
- **永久不做 UI**：所有配置都在会话里对模型说。

## 已知边界

- 插件一次处理一个；本体升级复用同一条事务管线。
- 本体提升只接受已证明的 global-npm `packageRoot`；portable-runtime 与 Desktop 形态在
  闭包可证明前一律 fail closed。
- Postcheck 是宿主健康 + 工具 A/B，不等于完整功能或 Desktop 健康；报告记录物理/健康/
  总耗时，但在有界清理后不硬性承诺 AC 的 10 秒目标。
- Committed 后 Revert 依赖旧事务 quarantine 仍存在且 live 未被后续事务接管；不会用
  snapshot replay。
- M4 自更新与 automation 在接入生产 Switch 前仅属契约层；没有用户明确 Confirm，不创建
  真实计划任务。
- Desktop 应用更新始终由用户点击 Electron 完成；N9 验证了 prepare、resume 与 fake
  adapter 契约，没有执行真实端到端 Desktop 事务。
- 仅支持 Windows。候选构建需要 `pnpm`，冷 store 时需要网络。
- 尚未发布到 npm：从 tarball 安装。

## 开发

```powershell
node --test "test/*.test.mjs"
pwsh -File test/ps/Run-All.ps1
```

`Run-All.ps1` 为每个 PowerShell 测试文件提供超时、独立 stdout/stderr 捕获与进程树清理。
真实 Electron、真实 scheduler 与生产 profile 切换仅显式 opt-in。

协作、验证与发布规范见 [docs/COLLABORATION.md](docs/COLLABORATION.md)；产品需求与设计
见 [docs/REQUIREMENTS.html](docs/REQUIREMENTS.html)、
[docs/DEVELOPMENT-PLAN.md](docs/DEVELOPMENT-PLAN.md)、
[docs/TECHNICAL-DESIGN.md](docs/TECHNICAL-DESIGN.md)。

## 致谢与许可

MIT。候选事务词汇（staged / quarantined / promoted / rolled back）沿用
[@linxin666/dsh-doctor](https://github.com/zhu1090093659/dsh-web)（BSD-3-Clause），
本项目用 PowerShell 重新实现；技能注册器形态沿用官方
`@deepseek-ai/dsh-skill-badge`（MIT）；`dsh-plugin-guide`、`dsh-plugin-check` 与
`awesome-dsh-plugin-feed` 分别作为判定知识、注册表检查与更新源的参考。

