# dsh-auto-upgrade 下一阶段开发计划

> 本版由 Kimi-K3.1-Pro 在 2026-11-15 按已批准需求、当前代码和 DSH 0.2.2-rc.2 审查后重排。上一版保留的 R0–R4 完成记录仅作历史，不再作为生产可用证明。
>
> 本阶段先交付红灯测试，再移交施工。任何真实 Web 升级、Desktop 升级和 GitHub push 均不属于测试编写阶段，必须分别满足下文门禁。

## 1. 审查结论与放行判断

**结论：当前版本不可进入生产升级验收。** 现有 29 个 Node 测试和既有 PowerShell 测试主要证明底层原语及 fixture 路径，不能证明 M1/M2 的真实闭环。

### P0：必须在任何真实升级前修复

1. **M1 工具 A/B 可能假绿。** `lib/host-probe.js` 只实现 `definitions()+calls/batch.results`；当前运行中的 Host 公开的是 `schemas()+单次 execute()`，而 npm 0.2.2-rc.2 静态包仍公开 legacy batch API。空工具清单还会回显 requested tools，矩阵对未知失败默认 `pass`。
2. **证据没有绑定不可变计划。** Host 报告的场景、身份、候选哈希、工具、参数、超时和重复 ID 未完整校验；Postcheck 默认仍接受 boot-only v3/v4，tool-ab-v1/v5 未成为 Promote/Commit 硬门。
3. **core Revert 身份方向错误。** 独立 Postcheck 与 Confirm Postcheck 当前都会重新解析 HostDescriptor，新增行为测试已覆盖并证实这一点；真正确认的阻断是 Revert 仍用切换前身份校验切回后的版本，且 `promotionHostIdentityDigest` 未绑定恢复后的 base artifact，导致合法回滚无法闭环。
4. **Supervisor 恢复不可靠。** Resume 不读取持久 payload，默认 `noop` 可能把 live job 写成成功；`-Worker` 绕过 Confirm，心跳/fencing、跨 txn profile 互斥和旧 owner 晚写防护不完整。
5. **live 路径没有升级候选。** `CandidatePackageRoot` 只校验不消费，fixture activation 却能写 `committed`；foreign-host 检查前已覆盖目标 profile，rollback 只恢复 patch 不恢复 core。
6. **渐进启用失败策略不闭环。** batch 失败没有回到批前快照并复探，committed/failed 可重叠；final 失败直接把同一失败集标记为 `committed-degraded`；final probe 后又停止宿主。
7. **实机验收曾有假阳性。** 原 `test/ps/WebLive.Acceptance.ps1` 允许 `attention`/`rolled-back` 仍 PASS，且不验证候选版本、最终宿主存活和真实 enabled set；本轮先行测试已收紧这些断言，生产证据生成链仍须完成 N4/N5 后才可实机运行。

### 跨版本判断

- `lib/index.js` 的 skill provider、`cordis.patch.yml`、CLI dump/patch、HTTP `pluginInventory/list` 和 `engines.dsh` 主路径暂未发现跨版本阻断。
- 工具服务必须以**执行前能力检测**选择一次协议：有 `definitions` 时优先走 legacy batch（npm 0.2.2-rc.2 同时暴露 `definitions+schemas`，但 `execute` 仍是 batch）；只有无 `definitions` 且有 `schemas` 时才走 direct；两者都不可用则证据无效。**工具执行失败后不得换协议重试**，避免副作用执行两次。
- 不用提高 `engines.dsh` 或收窄 Node 版本来掩盖适配问题。保留旧宿主支持，同时把 direct/legacy 两种运行合约都纳入测试。
- DSH 0.2.2-rc.2 自身要求 Node `>=24.9.0`；实机验收必须记录实际 Node/DSH/OS，不能用插件包的 Node 范围替代宿主前置条件。

## 2. 技术路线取舍：截弯取直，不再叠补丁

本阶段不做大规模泛化重构，优先修通一条可恢复主链：

```text
不可变升级计划
  → 变更前同矩阵 Host 工具 A/B
  → Verify 冻结完整证据及报告哈希
  → Supervisor 只消费 verified txn
  → 复用 Transaction 的 Promote / Revert 原子 rename
  → 每次切换后重新解析实际 Host 身份
  → 全禁用 baseline → 小批启用 → final 验证
  → 正常 Web 宿主持续存活
  → Commit / 可证明子集 / Revert + ATTENTION
```

具体取舍：

- **统一入口，不并行维护两套升级链。** 删除 Supervisor 自行复制 fixture、直接宣布 committed 的旁路；生产 Switch 与 Supervisor 共用同一事务和同一 Postcheck 编排。
- **统一证据，不在末尾补看 summary。** 完整 tool plan、A/B 身份、原始报告哈希、分类和计数在 Verify 时冻结，后续只验证，不信任报告自报身份。
- **统一状态方向。** upgrade 和 revert 都以“本次切换完成后的预期 artifact”为 current identity 的比较目标，不再分别补丁式传 base/promotion descriptor。
- **保留必要安全成本。** 原子 rename 前的重读、候选哈希、路径边界、脱敏和进程所有权检查不是可随意删除的“低效代码”。扫描并行化、缓存哈希等非阻断优化延后。
- **新主链稳定后再删旧旁路。** StagedActivation/BootGate 的重复 Postcheck、旧 boot-only 验收分支和 fixture 专用兜底，在等价测试转绿后删除，避免一边施工一边维护两套行为。

### 非阻断优化清单（不得抢跑）

- **恢复逻辑去重。** Switch/Restore/Supervisor 中重复的状态恢复和 Postcheck 编排，应在 N2–N5 主链转绿后收敛为同一个按持久 `nextAction` 执行的恢复器；现在不另起第四套抽象。
- **哈希复用而非跳检。** 对同一不可变 candidate 可在事务内复用已经验证的内容摘要，避免重复全树哈希；不得用 mtime/size 代替内容哈希，也不得省略切换前后的边界重读。
- **扫描加总预算。** 在线扫描可从逐项串行改为有上限的并发，并增加整体取消/超时，继续满足 AC-1 的 5 分钟、零模型约束；该项不是当前可用性的前置。
- **错误分类显式化。** 普通 rollback 不应以 `expectedFailureCode=2` 猜测 I/O 与业务失败，后续用结构化 outcome 取代退出码推断。统一 Decision/ActionSpec 属于后续重构，不在本阶段大爆炸式改写。
- **保留有效实现。** bundle 的单 provider 注册、部署 staging+哈希+rename+回滚、ProfileActivation 原子 managed block 暂未发现需要推倒重来的理由；这些安全重读不是冗余代码。

## 3. 下一阶段任务、技术路线与验收目标

### N1 — M1：工具协议适配与证据硬门

**技术路线**

- 在 `lib/host-probe.js` 增加 direct/legacy 一次性能力选择、统一结果映射、硬超时和结构化脱敏；空清单与协议异常均为 invalid evidence。
- 在 `AutoUpgrade.ToolProbe.psm1` 穷尽分类，未知/畸形组合默认 `invalid-evidence + veto`；拒绝重复 ID 和缺失 outcome。
- 在 `AutoUpgrade.HostToolProbe.psm1` 用原始不可变 plan 逐项核对 scene、hostIdentity、candidateHash、probe ID/tool/arguments/timeout；每次运行使用唯一输出路径，拒绝陈旧报告。
- 将 tool-ab-v1 / suite v5 接入 Verify→Promote→Commit 硬门，planHash 覆盖完整工具矩阵，证据保存 A/B 原始报告哈希并重算 summary。Verify 报告固定使用 `toolProbe` 完整对象和 `toolProbeHash` 精确 SHA-256，不另设路径引用或替代字段旁路。

**验收目标**

- direct 与 legacy 测试均通过；任一工具只执行一次；无能力、超时、空清单、失败签名不明均不放行。
- 交换场景、替换同 total 报告、改任一参数/阈值/候选哈希都使验证失败。
- 新事务只有 boot-only v3/v4 或无原始工具证据时不能 Promote/Commit；历史 promoted 可恢复/回滚，但不能靠事后补一份工具报告直接 Commit，必须重建具备变更前同矩阵 A/B 的候选事务。
- 最终落盘 JSON 不含 token、Cookie、Authorization/Bearer 后缀、用户绝对路径。

**先行测试**：`test/host-probe.next-stage.test.mjs`、`test/ps/M1EvidenceClosure.Tests.ps1`，并更新既有 `ToolProbe.Tests.ps1`、`ToolEvidence.Tests.ps1`、`Evidence.Tests.ps1`、`HostIdentity.Tests.ps1`、`Revert.Tests.ps1`、`Workflow.Tests.ps1` 中与新门禁冲突的断言；正向用例必须自带合法的变更前 A/B，不得靠删除新门禁维持旧绿灯。

### N2 — core：升级与回滚的身份闭环

**技术路线**

- 独立 Postcheck、Confirm Postcheck、StagedActivation 统一在 rename 后从实际 packageRoot 重新解析 HostDescriptor。
- upgrade 以 promotion identity 为期望值；revert 以恢复后的 base identity 为期望值；两者共用同一 preflight 比较函数。
- 证据的 `completed/evidenceComplete/readyToCommit` 必须由当前实际身份和完整 v5 报告共同决定。

**验收目标**

- 普通 core 独立 Postcheck 可完成，Confirm 不依赖 StagedActivation 才碰巧正确。
- 新版 core 只能由新版身份 Commit；切回旧版后只能由旧版身份完成 revert Commit。
- base/new/current 任一项不匹配均 fail closed，且无二次 rename。

**先行测试**：`test/ps/CoreIdentityClosure.Tests.ps1`（独立/Confirm Postcheck、upgrade/revert 身份与 Commit 端到端）；保留 `TargetAwareTransaction.Tests.ps1` 作为既有事务边界回归，不用缺少证据的假红灯替代行为验证。

### N3 — Supervisor：唯一持久事实、恢复与互斥

**技术路线**

- `job.json` 持久化不可变 request（kind/profile/txn/payload），Start、Resume、Worker 全部从它恢复；同 txn 重投必须身份一致。
- Resume 与 Start 一样 detached；`-Worker` 也执行审批检查，禁止 CLI 默认 `noop` 改写已有 live job。
- handler 执行期间持续 heartbeat；所有 job 写回使用 revision+fencingToken CAS，旧 owner 晚写必须失败。
- 增加同一 DshHome+Profile 的跨 txn lease；在任何文件/进程副作用前获取。未知 outcome、异常和崩溃统一形成 durable ATTENTION/可恢复状态。

**验收目标**

- 清空进程参数后 Resume 仍恢复相同请求；改变 Kind/Profile/payload 的重投被拒绝且 job 字节不变。
- kill 模型/launcher/旧 worker 后，新 worker 可接管；旧 worker 晚完成不能覆盖新状态或重复提交 enabled set。
- 两个 txn 不能同时修改同一 profile；未 Confirm 的任何入口都没有副作用。
- 持久 job、stdout/stderr 和异常文本不含秘密或用户路径。

**先行测试**：`test/ps/SupervisorRecoveryClosure.Tests.ps1` 与 `test/ps/SupervisorProcess.Tests.ps1`（真实子进程 kill/resume fixture，不启动真实 DSH）。

### N4 — Web live：真实候选事务与进程所有权

**技术路线**

- Supervisor 不再接收“任意 candidate 目录即可 committed”的旁路，只消费 N1 已 verified、路径和哈希匹配的 txn。
- 直接复用 Transaction Promote/Revert，候选 package.json/version、可执行入口和实际进程三者一致；rollback 同时恢复 core 与 profile/config 快照。
- 在任何复制、覆盖或启停之前完成 foreign-host 检查并保存原始 profile；preexisting sentinel 必须逐字节可恢复。
- 持久化自有宿主 PID/startTime/commandLine，Stop 必须确认退出；崩溃后 Resume 能认领自己的 normal host，人工宿主只能 ATTENTION，绝不 kill。
- 移除每次 probe 后无条件停宿主的行为；探针可停止临时 shadow host，但最终 normal host 必须持续运行。

**验收目标**

- 启动后实际 DSH 版本等于候选版本；baseline 失败恢复旧 core 和原 profile，并用旧 core 复探成功。
- foreign host 在 preflight/batch/final 出现时均无未授权写入或 kill。
- committed 后 final PID 存活、RPC 可访问、enabled set 与 job 一致，延迟复验仍存活。

**先行测试**：`test/ps/WebHostLifecycle.Tests.ps1`；真实版本与 RPC 由 N6 opt-in 验收覆盖。

### N5 — 渐进启用：批失败与 final 失败可恢复

**技术路线**

- baseline 全禁用对预先 disabled/missing entry 幂等；启用集只由 `enabled` 与真实 `fiberPhase` 共同判定。
- 每批先保存已验证快照；批失败先回滚并复探，再按探针证据拆单隔离。commit/start/RPC 异常不得冒充某个插件失败。
- `committedEnabledBundles` 与 `failedBundles` 永远不相交；存在隔离插件时终态必须为 `committed-degraded`。
- final 失败先重试，再回撤到较小候选集；只有重新 commit/start/probe 成功的集合才可提交。无已证明子集则 Revert/ATTENTION，不把失败集改名后放行。
- 每批和 final 都检查并发宿主；人工宿主出现即冻结后续写入。

**验收目标**

- batch/final 各失败点都有“回滚动作 + 回滚后探针”证据；通过者与失败者不重叠。
- final 成功集必然有最后一次成功 probe；最终 normal host 不被测试清理逻辑提前停止。
- 空启用集、预 disabled、批内 interaction、单插件失败和基础设施异常分别得到可解释状态。

**先行测试**：`test/ps/LiveActivationClosure.Tests.ps1`，并修正 `FailurePolicy.Tests.ps1` 将 final 失败直接视为 committed-degraded 的旧预期。

### N6 — DSH Web 实机验收：模型会话驱动，而不是只跑脚本

**技术路线**

1. 在独立 Web 备份/隔离 AllowedRoot 上安装本插件的新包，先 disabled，核对哈希后启用。
2. 用真实 DSH 0.2.2-rc.2 候选和明确可升级插件生成计划，通过模型投递 Web 会话发起只读扫描；实际 apply 仍遵守 `modelInvocable:false`，由验收控制器在显式 `-Confirm` 后以用户身份经 RPC 发送 `/dsh-auto-upgrade-apply` 或等价 user-invoked 消息，禁止模型自我审批。保留完整会话、job、journal、A/B 和版本证据。
3. 严格验收只允许预期 `committed` 或有明确隔离项的 `committed-degraded`；`attention`、`rolled-back`、超时均为失败，不能换算成 PASS。
4. 验收后保留现场和最终 normal host 供人工复核，不由测试默认删除。先完成 Web 本体升级，再完成各明确可升级插件升级，总预算不超过 30 分钟（不含人工审批等待）。

**验收目标**

- 会话中可见真实工具调用和结果，不是仅HTTP 200/pluginInventory；升级前后工具集合、skill 目录、fiberPhase 和 same-plan 探针可比较。
- Web core/package 版本、插件版本、最终 enabled set、final PID/RPC 全部与 job 一致。
- 用户人工过目 Web 会话记录并确认符合预期后，双方才共同授权进入 Desktop。
- Desktop 只由用户手动发起；已有升级后的 Web 作为临时生产兜底。Desktop 验收通过后，用户才决定是否批准 push。

**先行测试/验收脚本**：严格化 `test/ps/WebLive.Acceptance.ps1`，新增 `test/ps/WebSession.Acceptance.ps1` 驱动真实 session/create、skills/list、selectModel、prompt 会话。两者都保持 opt-in，不进入默认 `Run-All.ps1`；本轮只做解析与未启用时的安全拒绝验证，不得实际执行 RealWeb。

### N7 — 收口、文档与发布门禁

**技术路线**

- 新主链转绿后删除重复 Postcheck、fixture committed 旁路、旧 boot-only 通过路径；同步修正 Runbook 中“尚未实现”的过时文字和历史测试预期。
- 更新 `CHANGELOG.md`、版本号和支持矩阵；版本不得复用已 pack 的 `0.1.3-rc.5`，**同一版本不得换内容重复 pack**，按新增功能/不兼容修复选择下一个小版本或 rc。已 pack 的 `0.1.4-rc.1` 是 Web 实机验收产物；文档定稿后的最终包使用 `0.1.4-rc.2`（代码相同、仅文档与发布纪律断言变化），不复用 rc.1。
- 全量 Node/PowerShell 测试、npm pack、隔离 Web 安装、实机会话依次通过；机器证据留在 `$DSH_HOME/auto-upgrade`，仓库不留 token、用户路径或临时审查文件。

**验收目标**

- 默认测试全绿，新增红灯全部转绿，无通过删除断言或接受失败终态来“修测试”。
- 代码中不再有“候选未使用却 committed”“失败集直接 committed-degraded”“boot-only 可 Commit”等旧路径。
- 本地 commit 可整理；**push/tag 仍需用户当次明确批准**，且以 Desktop 人工升级验收完成为前置。

## 4. 测试执行约定

本轮（计划与测试编写）：

```powershell
node --test "test/*.test.mjs"
pwsh -File test/ps/M1EvidenceClosure.Tests.ps1
pwsh -File test/ps/CoreIdentityClosure.Tests.ps1
pwsh -File test/ps/SupervisorRecoveryClosure.Tests.ps1
pwsh -File test/ps/SupervisorProcess.Tests.ps1
pwsh -File test/ps/LiveActivationClosure.Tests.ps1
pwsh -File test/ps/WebHostLifecycle.Tests.ps1
pwsh -File test/ps/FailurePolicy.Tests.ps1
```

新增测试在当前生产代码上应当**按预期失败**，且失败原因必须对应上述缺陷；语法错误、fixture 路径错误、测试自身超时不能算有效红灯。施工代理先阅读失败输出，再逐项实现，不得修改断言来迁就旧行为。

本轮已确认的有效红灯基线：Node 36 项中 5 项失败；M1EvidenceClosure 17/19、CoreIdentityClosure 9/27、SupervisorRecoveryClosure 18/26、SupervisorProcess 2/12、LiveActivationClosure 19/34、WebHostLifecycle 16/37 条断言失败。共享证据 fixture 收紧后，Evidence 38/116、HostIdentity 2/52、Workflow 18/213、Revert 29/98 条断言失败，原有非目标身份/回滚/幂等断言保持绿色。ReleaseDiscipline 38 条通过；所有 PowerShell 文件通过 parser。WebSession/WebLive 仅验证安全拒绝路径，未执行真实升级。上述失败均已经过 fixture 和失败原因复核，不是为了让测试变红而删改合法行为。

施工完成后才运行完整门禁：

```powershell
node --test "test/*.test.mjs"
pwsh -File test/ps/Run-All.ps1
npm pack --dry-run
# RealWeb 仅在用户确认的隔离环境中显式 opt-in，本轮禁止。
```

## 5. 移交给 DeepSeek-V4.1-Flash-1017 的施工顺序

严格按 **N1 → N2 → N3 → N4 → N5 → N6 → N7** 推进，不跨级做 Desktop。每完成一项：先让对应红灯转绿，再跑相关回归，再提交一个语义清晰的本地 commit。N1/N2 未通过前不得尝试真实 core 切换；N3–N5 未通过前不得运行 RealWeb；N6 未经人工审阅不得进入 Desktop；任何阶段都不得自行 push。


N7 收口（2026-11-15）：`0.1.4-rc.1` 是模型投递 Web 会话的验收构建；`0.1.4-rc.2` 是同一代码的文档定稿包；`0.1.4-rc.3` 修掉隔离真实宿主 live 验收发现的两处缺陷（web host adapter 进程树归属、live supervisor 从 journal 推导 profile 路径），并带 WebLive.Acceptance 的 committed 证据。三个版本各自只 pack 一次。


## N7 后续：Desktop 准备/续测（0.1.5-rc.1）

`0.1.4-rc.3` 之后新增：`Invoke-AutoUpgradeDesktopRehearse.ps1`（把任意 profile 复制成隔离
`deskprep`，用目标核心预演清单）与 `Invoke-AutoUpgradeDesktopPrepare.ps1`（把预演结论变成
`desktop-upgrade-pending.json`、备份与 `DESKTOP-UPGRADE-READY.md`）。Desktop 本体升级仍由
用户点击应用更新完成；插件只负责准备与重启后的分批续测。Desktop profile 由 Electron 独占，
外部 CLI 拒绝，因此这两个执行器不通过 `dsh --profile desktop` 工作。

## N7 后续：就绪覆盖度修复（0.1.5-rc.2）

真实 Desktop 验收（本体升到 `0.2.2-rc.3`）暴露了预演的覆盖缺口：插件 fiber 全部 active，
但 profile 里一份从 `0.2.1-rc.2` 冻结拷贝的 `preset-cordis` 仍引用
`@deepseek-ai/dsh-tool-subagent-control/list-agents`（该子路径在 `0.2.2-rc.3` 已移除），
导致每个新会话 `agent-preset/invalid`，只能切 Web 兜底；续测中又出现现场把 `clearai-dsh`
从 0.5.5 升到 0.6.0、撞上根级 `zod` 3.x 的冲突。`0.1.5-rc.2` 增加：
`AutoUpgrade.LoaderResolution.psm1`（profile patch / `preset-*` 覆盖层 / bundle agent preset
的 loader `name:` 按目标核心 `exports` 静态解析，preset 级引用阻断）、
`Invoke-AutoUpgradeHostSessionProbe`（预演激活后真的创建一次 `session/create`，失败即
`PRESET_SESSION_FAILED`），以及 pending 清单的 `pluginVersions` 版本锁定与续测协议里的
“不得现场换版本”。**只使用 DSH Web 测试，不改动 DSH Desktop profile。**
## N7 后续：守护进程隔离（0.1.5-rc.3）

第二次真实验收（`billion-context` 0.1.214 → 0.1.215）证明“只隔离 `DSH_HOME`”不够：候选宿主
与生产守护进程共享 `~/.local/state/billion-context`，0.1.215 注册到同一实例表后触发生产
0.1.214 的 `rotation-requested` 与 `POST /__bili/shutdown`，约 36 秒内两端同时写同一 session
索引（split-brain）；事务本身没有提交，生产文件未被替换。`0.1.5-rc.3` 增加：
`AutoUpgrade.Sandbox.psm1`（每次候选启动分配私有 `XDG_STATE_HOME`/`XDG_DATA_HOME`/
`XDG_CACHE_HOME`/`XDG_CONFIG_HOME`/`TEMP`/`TMP`，并对 `instances/`、`port-zone.json`、
`proxy-origin` 做启动前后指纹）、`DAEMON_ISOLATION_UNPROVEN`（识别到已知守护插件却没有沙箱）、
`EXTERNAL_STATE_TOUCHED`（候选启动期间生产守护状态变化）、`DAEMON_NOT_HEALTHY`（沙箱内守护
未起来）、`AutoUpgrade.DependencyDrift.psm1`（根依赖主版本回退阻断，`-AllowDependencyDrift`
显式放行）、以及新装插件必须进入候选 `dsh.profile.bundles` 才会启动（`-AddBundle`）。
沙箱只覆盖提交前验证宿主；提交后的正常宿主切换仍使用生产环境，因为那一次重启就是交接。
`billion-context` 自身的 413 是厂商计量问题（`estimateRawBodyBreakdown()` 在 0.1.214/0.1.215
逐字节相同），在厂商修复前不升级它。**只使用 DSH Web 测试，不改动 DSH Desktop profile。**
