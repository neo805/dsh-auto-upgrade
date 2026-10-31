# dsh-auto-upgrade

[English](README.md) | 中文

**版本：** `0.1.2-rc.9`（DSH 基线 `0.2.1-rc.2`；R14 恢复与证据边界：CloseFailed 如实声明未验证、Restore DryRun 同判可执行性、Promote 补偿只依赖 quarantine、readiness 与 executor 共用 Commit 身份门、封闭 readiness 异常与 preview/apply 规则、严格 SemVer/快照输入边界、executor 发布与清理错误域分离；安装与实机证据见变更日志）· [变更日志](CHANGELOG.md) · [需求文档](docs/REQUIREMENTS.html) · [开发计划](docs/DEVELOPMENT-PLAN.md) · [路线图](ROADMAP.md)

一个 DSH（DeepSeek Harness）bundle：扫描你已安装的 profile 有没有更新，把更新装进
隔离的 home 里建候选、过闸门，最后用**两次目录 rename** 完成切换——回滚不需要网络、
也不需要重装。

> **开发中。** 当前是 `0.1.x`：只读扫描、候选流水线、可逆切换今天就能用；其余部分
> （M1 的工具级功能探针矩阵、双端编排、定时自更新）是计划，**还没实现**。
> 下表是诚实的现状，不是愿景。

## 今天能做什么

| 能力 | 状态 |
|---|---|
| 只读扫描：逐 profile 依赖清点、来源分类（npm / file / link / git）、engine + peer 闸门、快照、报告、根目录入口文件 | ✅ |
| 候选构建（隔离 home，自带 `node_modules`）、门禁前后结构复验、全流 YAML 形状 dump 闸门、带 token 的隔离启动探针、单调整门 deadline、有界流式 capture 与安装超时 | ✅ |
| 覆盖整个候选 profile（含 `node_modules`）的内容指纹，以及事务/证据身份与当前 Home 路径绑定 | ✅ |
| 切换（两次 rename）、回滚（反向 rename）、提交；每次 rename 前重新证明 base/候选/quarantine 身份，补偿只恢复已证明的原版 | ✅ |
| transaction manifest：一个外层 Home 仅一个非终态事务；所有 live-touching 动作在写盘/rename 前核验所有权 | ✅ |
| 切换后复验：`-Postcheck` 启动 live 宿主并写出绑定持久 attempt、单一宿主 descriptor 与 suite v3 的机器 attestation；失败或写后漂移停在 ATTENTION，Commit 必须有匹配的 passed 证据 | ✅ |
| 逐动作 readiness：`Get-AutoUpgradeReadiness` 对 9 个标准动作返回封闭的 `ready / deny / model-required` envelope；表外动作、不支持 schema、缺失事实或求值异常均不 ready | ✅ |
| 回滚后复验：Restore、Switch Rollback 与自动回滚把恢复后的原版作为 `scene=live-base` 探活，返回物理/健康/总耗时；健康失败时写 ATTENTION，不宣称生产可用 | ✅ |
| Committed 后回退：以新 txnId / `kind=revert` 建反向事务，不改写旧 committed 历史，失败可恢复当前版本 | ✅ |
| 失效即拒绝：DryRun 与真实动作共享所有权判定；无效 Home 返回单行 JSON；预期领域失败 exit 2，未知 I/O exit 1；锁忙返回 `status=locked` | ✅ |
| 执行器部署：源/目标文件树 hash 自校验、镜像同步、受控替换到 `$DSH_HOME/auto-upgrade/scripts/`；部署返回结构化 readiness，失败时向模型给出 `EXECUTOR_NOT_READY / model-required`；源树无效或 stamp 发布失败时保留/恢复最后一份可用执行器树与 stamp | ✅ |
| 有界证据保留：每 profile 5 份快照、30 组完整报告（scan / verify / revert）与 30 份扫描基线；快照 staging 后一次发布，按嵌入的 UTC 时间排序，非法/半成品证据保留并计数，单边报告保持不动；attestation 按解析后的 txnId 归属，孤儿随事务清理；活动/损坏事务时暂停清理 | ✅ |
| 功能探针矩阵（工具级 A/B 对照现役） | ⏳ M1 未完成（已决定暂缓开工） |
| 双端编排：先在 Web 验证，再准备 Desktop | ⏳ 计划中（M3） |
| 自更新链 + 定时值守会话（自动化任务） | ⏳ 计划中（M4） |
| 从零安装新插件；自然语言改配置 | ⏳ 计划中（M5） |

早期版本已在 Web 上做过两次真实升级的端到端实测（`clearai-dsh` 0.5.5 → 0.5.6、
`@changfenhuang/dsh-genui` 0.13.0 → 0.14.0，一次一个）。
`0.1.2-rc.9` 由 **2,213 条 PowerShell 断言（34 个文件）+ 22 个 Node 测试**覆盖，包含
R14 CloseFailed/DryRun 如实结果、仅 quarantine 的补偿证明、readiness 与 executor 共用
Commit shape/ownership/evidence 前置门、封闭 readiness 异常与 preview 授权、畸形比较器与
快照 manifest 拒绝、executor 发布/清理错误域分离；并保留 R13 的脱敏/身份/保留覆盖、R12 的
readiness/宿主/证据覆盖以及既有的候选/live-base 漂移、恢复、超时与部署测试。Desktop 尚未
执行真实事务。

## 前置条件

- Windows 10/11 + PowerShell 7。
- 一个你想维护的 DSH profile（开发与实测基于 `0.2.1-rc.2`；`engines.dsh` 为
  `>=0.2.0-rc.1 <0.3.0-0`）。
- `PATH` 上有 `pnpm`——候选构建会往隔离 profile 里装依赖。
- 目标版本没进过本地 store 时需要网络。

## 快速上手

```powershell
# 1) 把 bundle 装进某个 profile，然后重启一次宿主
dsh plugin --profile web add <path-to>\dsh-auto-upgrade-0.1.2-rc.9.tgz

# 2) 技能目录里出现两个技能；扫描只读
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeScan.ps1 -Profiles web

# 3) 在隔离 home 里建候选并过闸门（生产不动）
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -Profile web -Plugin clearai-dsh -Spec 0.5.6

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
  Postcheck suite 已升到 version 2：旧 token+401 路径产生的 v1 证据必须重跑。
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

- `0.1.x` 一次只处理一个插件；DSH 本体升级与 Desktop 半边尚未自动化（M2/M3）。
- Postcheck 当前是 `boot-web-v1`（suite version 2）级健康证据，不等于工具级 A/B、正常宿主完整功能或 Desktop 健康；回滚后的 `live-base` 也受同一限制。rc.5 记录物理/健康/总耗时，但把有界进程清理计入后，不硬性承诺 AC-4 的 10 秒目标。
- Committed 后 Revert 依赖旧事务的 quarantine 仍存在且 live 未被后续事务接管；不会用 snapshot replay。
- 功能回归目前只做到组合层（闸门 + 证据）；工具级 A/B 探针矩阵还没实现。它属于
  **M1 未完成范围**，不是 M2；当前已决定暂缓开工。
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
