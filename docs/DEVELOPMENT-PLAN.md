# DEVELOPMENT-PLAN

> 本文件只保留当前基线、下一阶段施工契约和固定约束。历史交付进入 CHANGELOG，长期候选进入 ROADMAP，现行技术契约进入 TECHNICAL-DESIGN；不要把逐次试错日志写回这里。

## 1. 当前基线

- 当前代码基线为 `82a8d54`，工作树另有 T6-R4 的 WebHostAdapter/live supervisor 变更。T0–T5 已完成；测试影子 `web` 已运行 DSH `0.2.2-rc.2`，`dsh-markitdown 0.2.2` 与 `clearai-dsh 0.6.0` 已完成真实目录事务。历史证据见 CHANGELOG，不再在本文件展开。
- 回归基线：Node 29/29、PowerShell 55/55 文件（3,392 assertions）、AST 23 个脚本/模块。后续以实际重跑结果更新，不把历史计数当作本轮验收。
- **M1 部分完成**：`AutoUpgrade.ToolProbe.psm1` 与 `tool-ab-v1`/suite v5 证据已实现并通过模块测试；fixture CLI 可用；`lib/host-probe.js` 已能创建 scoped agent 并真实执行 `markitdown`，在测试影子完成双宿主 A/B。尚未接入 Postcheck，也未在 promoted core candidate 上运行。
- **M2 / AC-6 仅部分完成**：`AutoUpgrade.Supervisor.psm1`、包外 CLI、`AutoUpgrade.LiveActivation.psm1`、`AutoUpgrade.WebHostAdapter.psm1`、`AutoUpgrade.ProfileActivation.psm1` 与失败分层已实现并有测试；隔离真实 Web live 验收达到 `committed`。生产 Switch 默认路径仍不执行 live 分批，promoted core candidate 上的 live A/B 仍开放。
- T6-R0–R3 已落地：`coreImpact.skipProfiles` 与 `rollout` 只读取 `$DSH_HOME/auto-upgrade/policy.yml`；旧 `config.json` 会 fail-closed 并提示迁移。`job.json`、`state.json` 和报告是运行状态/证据，不是配置源。当前版本为 `0.1.3-rc.4`；R4 的 WebHostAdapter/live supervisor 已落地，隔离真实 Web 验收得到 `committed`。rc.4 已打包并安装到 web/webaccept，BootGate 通过（HTTP 200，hostProbe 227/197，`include:auto-upgrade-skill` active）。
- Desktop 保持 Electron 托管与 `auto-upgrade-skill` disabled；不得用 CLI 绕过。`web` 是开发测试影子，不是生产 Desktop。
- 需求基准已升级为 [`REQUIREMENTS.html`](./REQUIREMENTS.html) **v0.3**：审批后的静默执行、持久恢复、live 启用集提交、失败分层、人工宿主优先五组变更已获批准。

## 2. 下一阶段总体验收

按 **T6-R0 → T6-R1 → T6-R2 → T6-R3 → T6-R4 → M1 → T7-R** 顺序施工。每一步先运行本节指定红灯测试，再写最小生产实现；不得通过删断言、降低身份/owner/证据要求或复用 port-0 结果求绿。

当前进度（2026-11-15）：R0–R3 的模块与注入式测试已完成；host-probe 与 profile activation 已落地，host-probe 通过 scoped agent 真实执行 `markitdown` 并完成测试影子双宿主 A/B；`0.1.3-rc.4` 已打包、安装到 web/webaccept，BootGate 通过。R4 的正常宿主 adapter 与隔离真实 Web live 验收已完成（`committed`，committedEnabledBundles=`dsh-auto-upgrade`）；promoted core candidate 上的 live A/B 尚未执行。

完成定义：

1. 本体经事前审批后，包外 supervisor 能在模型与旧 Web 宿主均退出时继续完成静默窗口。
2. 首次新 core 启动时第三方插件 100% disabled；正常 Web 宿主按每批 ≤5 启用，每批启动前 live 启用集已原子提交。
3. baseline / batch / final 分别执行回滚 core / 隔离插件并续跑 / 回撤到可验证子集；部分停用时报告 `committed-degraded`。
4. 用户手工宿主不被杀死或撤销，记录 `CONCURRENT_HOST_DETECTED` 并进入 ATTENTION。
5. 单插件具备真实工具级 A/B；所有新增与既有测试通过，Web 实机 ≤30 分钟，Desktop 未被触碰。
6. 使用新功能版本 `0.1.3-rc.4` 打包；禁止修改内容后继续复用 `0.1.2-rc.14` 或任何已打包版本。

## 3. 施工任务、技术路线与验收目标

### T6-R0：配置、完成度与发布身份纠偏

**技术路线**：保留 `Get-AutoUpgradeConfig` 公共入口，把唯一用户配置路径改为 `$DSH_HOME/auto-upgrade/policy.yml`，读取 `coreImpact.skipProfiles` 与 `rollout.batchSize/heartbeatSeconds/recovery`。旧 `config.json` 含配置时 fail closed 并提示迁移，不静默双读。文档把 M1/M2 标为部分完成，下一发布版本固定为 `0.1.3-rc.4`。

**测试**：扩展 `CoreImpact.Tests.ps1`；新增 `ReleaseDiscipline.Tests.ps1`（需求、计划、版本与实机入口契约）。

**验收**：policy 缺失时使用安全默认值；合法 skip 生效；旧 config、畸形 YAML、非法 profile、batchSize 非 1..5 均拒绝。需求/计划不再宣称 M1/M2 完整完成。

### T6-R1：持久 supervisor 与可恢复任务

**技术路线**：新增 `scripts/lib/AutoUpgrade.Supervisor.psm1` 与 `scripts/Invoke-AutoUpgradeSupervisor.ps1`。任务持久化为 `<QueueRoot>/queue/<txnId>/job.json`（生产 QueueRoot 为 `$DSH_HOME/auto-upgrade`），包含 schemaVersion、txnId、profile、kind、revision、state、workerId、lease/fencingToken、attempt/idempotencyKey、heartbeat、committedEnabledBundles、failedBundles、lastStep、nextAction、terminal、intervention。保存采用同目录临时文件 + rename 和 expected-revision/fencing 检查；重复提交按 txnId/idempotencyKey 去重，旧 fencing 不得覆盖新状态。业务副作用 intent 后、ack 前崩溃必须进入对账/ATTENTION，不能假称 exactly-once。先用独立 `pwsh` 进程，禁止把 `Start-Job` 当持久队列；只有实测进程树仍被连带终止才申请引入 Windows 计划任务。

**模块测试契约**：`New-AutoUpgradeSupervisorJob -QueueRoot -TxnId -Profile -Kind -Payload -Now`、`Invoke-AutoUpgradeSupervisorStep -QueueRoot -TxnId -WorkerId -Now -Handler`。脚本 CLI 至少提供 `-Start`、`-Resume`、`-Once`、`-Confirm`、`-QueueRoot`、`-TxnId`、`-Profile`、`-DshHome`、`-WorkerId`；实机夹具另显式传候选与 fixture 路径；`-Kind noop -FixtureMode heartbeat` 只允许测试夹具使用，不得成为生产升级旁路。

**测试**：`SupervisorQueue.Tests.ps1` 覆盖创建、原子保存、lease/fencing、heartbeat、重复投递、从 nextAction 恢复、终态幂等、崩溃对账与敏感字段不落盘；`SupervisorCli.Tests.ps1` 覆盖 CLI 合同；`SupervisorProcess.Tests.ps1` 用测试 fixture 证明父进程退出后 worker 仍存活并可恢复。

**验收**：旧宿主/模型退出不终止 worker；半写状态不可见；两个 writer 不能同时推进；崩溃后从持久 nextAction 继续而非重做 rename；重复恢复不产生第二次提交。

### T6-R2：正常 Web 宿主的 live 分批启用

**技术路线**：新增 `AutoUpgrade.LiveActivation.psm1`，复用现有 bundle 映射和拆单逻辑，但把 `OverlayWriter/BootProbe` 换成 `CommitEnabledSet/StopHost/StartHost/ProbeHost/RollbackCore/DetectConcurrentHost` 六个可注入边界。每次严格按「停受管宿主 → 原子提交启用集 → 启动正常宿主 → RPC/确定性探针 → 持久化结果」执行。事务 overlay 只用于候选，不再是 live 启用状态的唯一载体；auto-upgrade 自身放最后一批。模型型探针必须在静默窗口外预先完成。

**主入口契约**：`Invoke-AutoUpgradeLiveStagedActivation -ConfigText -Bundles [-BatchSize]` 加上述六个 scriptblock；外层 supervisor 负责把结果写入 job。probe 返回至少 `{ ok, error, activeEntryIds }`；并发检测返回 `{ detected = $false }` 或带 foreign host 身份的对象。每一步更新同一个 job，恢复读取已提交启用集。

**测试**：`LiveActivation.Tests.ps1` 覆盖 baseline 全禁用、keep-list、每批 ≤5、自身最后、commit 先于 start、正常宿主而非 port-0、崩溃后续跑和最终清单一致。

**验收**：回调顺序与 job 证据证明每批先提交再启动；任何崩溃后手工启动都不会意外启用未验证集合；不能把一次临时 BootGate 当作 live AC-6。

### T6-R3：失败分层与用户人工介入

**技术路线**：在 live activation 中分层，不改写需求去迁就现有统一 rollback。baseline 失败才走 core 反向 rename；batch 失败拆单，提交失败项 disabled 并继续其余批次；final 失败先重试，再按最近批次回撤，直到探针通过并提交 `committed-degraded`，无法得到安全子集则 ATTENTION。并发检测发现用户手工宿主时，不调用停止/删除逻辑，记录事件并冻结后续自动变更。

**测试**：`FailurePolicy.Tests.ps1` 覆盖 baseline 回滚、单插件失败保留新 core、后续批次继续、final 回撤不误伤健康插件、final 不可恢复进入 ATTENTION、真实测试进程在 `CONCURRENT_HOST_DETECTED` 后仍存活。

**验收**：插件失败不会触发 core rollback；final 失败不会把单独通过的插件全部判坏；报告区分 `committed`、`committed-degraded`、`rolled-back`、`attention`；恢复入口准确指向最后提交状态。

### T6-R4：故障注入与 Web 影子实机

**技术路线**：用 fake host/fixture 自动化停宿主、rename、启动、探针和 kill 点，再在隔离 core 候选或测试影子 `web` 做一次真实流程。模型会话只负责审批前准备与窗口后报告；静默窗口完全由 supervisor 驱动。不得在 Desktop 上演练。

**测试**：`SupervisorProcess.Tests.ps1`、`WebLive.Acceptance.ps1`；后者默认输出 SKIP，不进入默认 `Run-All`；只有同时设置 `-RealWeb`、`DSH_AUTO_UPGRADE_LIVE_ACCEPTANCE=1` 和隔离 `AllowedRoot`/fixture 才执行真实 Web 流程。

**验收**：SCANNING/CANDIDATE/SWITCHING/ACTIVATING 故障注入可恢复；旧 Web 与模型退出后 worker 存活；真实 normal-host baseline→批次→final 证据完整；注入一个人工宿主后进程仍存活且任务转 ATTENTION；Web 实机总时长 ≤30 分钟。

### M1：工具级 A/B 收口

**技术路线**：`AutoUpgrade.ToolProbe.psm1` 已实现同一 `tools/list` + 本地 fixture `tools/call` 矩阵；`Invoke-AutoUpgradeToolProbe.ps1` 提供从相对 fixture 生成报告的入口。真实宿主 transport 由 `lib/host-probe.js` 通过 `ctx.get("agents")` 创建 scoped Agent，把它传给 `ctx.tools.execute` 后销毁；`Invoke-AutoUpgradeHostToolProbe.ps1` 用两个隔离宿主跑 A/B。证据不含 token/cookie/绝对路径，模型调用不属于确定性 gate。剩余工作是把该报告以 `tool-ab-v1` / suite v5 写入 Postcheck，并在 promoted core candidate 上跑同一 plan；不能直接把 inventory 或测试影子结果改名为 promoted live A/B。

**测试**：`ToolProbe.Tests.ps1` 覆盖 plain-object args、成功/失败矩阵、回归/警告/既有失败分类、证据脱敏、错误 fail-closed；`HostToolProbe.Tests.ps1` 覆盖 overlay/request/A-B/身份去重/脱敏；`ToolEvidence.Tests.ps1` 覆盖 v5 写入、原始证据绑定、校验与缺失/畸形报告拒绝；真实验收使用 markitdown 的本地文本 fixture。

**验收**：A/B 使用同一工具、同一参数、同一 fixture；工具消失或 B 新失败判回归；A 已失败不算本次回归；报告可复核且不含凭据。测试影子双宿主 A/B 已通过；promoted core candidate 的同一 plan 尚未执行，因此 M1 仍为部分完成。

### T7-R：发布与固定验收阶梯

**技术路线**：功能完成后把 package 提升为 `0.1.3-rc.4`，更新 CHANGELOG、README、TECHNICAL-DESIGN、skill/runbook 和 ROADMAP。 tarball 只从最终工作树生成一次；**同一版本不得换内容重复 pack**，任何内容变化都必须递增版本，不覆盖旧 hash。按测试/打包 → Web 安装 → Web RPC 实机 → Desktop disabled 结论 → 出品人验收执行。

**测试**：`ReleaseDiscipline.Tests.ps1`、`RunbookContract.Tests.ps1`、完整 Node/PowerShell/AST、`git diff --check`。

**验收**：包内版本、tarball 与文档一致；Web 安装和 RPC 通过；Desktop 保持 disabled；只本地提交，push/tag 仍需当次批准。

## 4. 本轮测试先行清单与状态

R0–R4 与 M1 模块已实现；以下测试锁定契约，除 T7 仍待完成的打包/安装入口外均应按绿运行。既有测试不得为了适应新实现而降低原断言：

| 文件 | 覆盖任务 |
|---|---|
| `test/ps/CoreImpact.Tests.ps1`（修改） | T6-R0 policy.yml 单一来源 |
| `test/ps/ReleaseDiscipline.Tests.ps1` | 需求 v0.3、计划、完成度与新版本身份 |
| `test/ps/SupervisorQueue.Tests.ps1` | T6-R1 持久状态、lease/fencing、恢复 |
| `test/ps/SupervisorCli.Tests.ps1` | T6-R1 外部 CLI 合同 |
| `test/ps/SupervisorProcess.Tests.ps1` | T6-R1/R4 出进程存活 |
| `test/ps/LiveActivation.Tests.ps1` | T6-R2 正常宿主与提交顺序 |
| `test/ps/FailurePolicy.Tests.ps1` | T6-R3 失败分层与人工宿主 |
| `test/ps/WebLive.Acceptance.ps1`（独立 opt-in） | T6-R4 实机入口与可选 live 验收 |
| `test/ps/ToolProbe.Tests.ps1` | M1 工具级 A/B 矩阵 |
| `test/ps/ToolProbeCli.Tests.ps1` | M1 fixture transport、回归退出码与路径/凭据安全 |
| `test/ps/ToolEvidence.Tests.ps1` | M1 tool-ab-v1/suite v5 证据集成 |
| `test/ps/ProfileActivation.Tests.ps1` | live `cordis.patch.yml` 启用集原子提交与恢复 |
| `test/ps/WebHostAdapter.Tests.ps1` | T6-R4 宿主识别、启用集提交与回滚 |
| `test/ps/HostToolProbe.Tests.ps1` | 实验性宿主内 probe 的编排/脱敏契约（不证明活动 session 可执行） |

当前默认 `Run-All.ps1` 会发现 **55 个 `.Tests.ps1` 文件**（原 43 个 + 本轮 12 个）；`WebLive.Acceptance.ps1` 因独立 opt-in 不计入默认套件。R0–R4/M1 的 focused 测试已转绿；T7 的 rc.4 pack/安装/BootGate 已完成，promoted candidate 的 A/B 证据仍开放。不得把模块测试、宿主加载、inventory 或 port-0 探针当作 live AC-6 或真实工具 A/B。

## 5. 固定约束

1. 新功能与 bug 均先写能复现缺失/缺陷的红灯测试，再改生产代码；不得删断言或降低身份、owner、证据与隐私要求来求绿。
2. 安全边界上的新鲜身份/内容重读不是天然冗余。优化前必须证明安全等价并测量收益。
3. 原子提升段只 rename；激活段的启用配置必须原子提交，二者不得混为一个无约束写入窗口。
4. `web` 测试影子的安装、切换和停机演练无需逐次批准；Desktop、push、tag 仍需当次明确批准。
5. 发现范围变化或新技术路线时先回到本计划和需求决策，不在施工中顺手扩面。M3–M5 不在本阶段开工。
6. 历史交付见 [CHANGELOG.md](../CHANGELOG.md)，长期残留见 [ROADMAP.md](../ROADMAP.md)，机器证据只留在 `$DSH_HOME/auto-upgrade/`。
