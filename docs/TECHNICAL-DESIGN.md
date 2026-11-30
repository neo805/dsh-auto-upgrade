# dsh-auto-upgrade 现行技术设计

> 本文以当前代码 `0.1.5-agent.20` 为实现基线；施工版本采用 `X.X.X-agent.X`。
> 已交付机制与当前缺口分开记录，不把历史红灯继续当作现行缺陷；施工任务见
> [DEVELOPMENT-PLAN.md](DEVELOPMENT-PLAN.md) §2，已接受残留见 [ROADMAP.md](../ROADMAP.md)。
> 需求优先级高于本文，实现变化后应同步回写。

## 1. 形态与责任边界

项目形态固定为：**bundle 装载，skill 承载，脚本执行。**

- bundle 只插入一条隔离的 skill provider 行，不注册 service、不挂 engine hook、不做 UI。
- skill 保存每版需要重算的判断方法、失败族与人工执行 runbook，不保存某次扫描的判断结果。
- PowerShell 在会话之外执行扫描、快照、候选构建、门禁、rename、回滚和证据持久化。
- 删除 bundle 行与 `$DSH_HOME/auto-upgrade/` 后，产品应可消失；根目录
  `AUTO-UPGRADE-START-HERE.md` 是人工确认后删除的救援入口。
- 永久不做 UI 面板或设置页。

## 2. Bundle、skill 与执行器装载

### 2.1 为什么不用 `bundledSkillDir`

`dsh-skill-filesystem` 的 `bundledSkillDir` 是纯字符串，并由 `resolve()` 按宿主进程 cwd 解析。
静态 bundle patch 无法可移植地指向各自安装目录，因此采用官方 `dsh-skill-badge` 的 provider 形态：

- `cordis.patch.yml` 只有 `id=auto-upgrade-skill / name=dsh-auto-upgrade` 一条 insert；
- `lib/index.js` 通过 `ctx.skills.registerProvider()` 注册 provider；
- 用 `import.meta.url` 定位包内 skill；
- rank 写字面量 `600`，不 import `BUNDLED_SKILL_RANK`，也不引入任何 `@deepseek-ai/*` 依赖。

### 2.2 两个 skill 与人工闸门

| skill | modelInvocable | 责任 |
|---|---:|---|
| `dsh-auto-upgrade` | true | 只读扫描、判断、ProbePlan 与报告解释 |
| `dsh-auto-upgrade-apply` | false | 用户显式触发的验证、提升、Postcheck、Commit、Rollback、Restore、Revert |

模型不能从技能目录自行发现 apply。脚本取得 apply 信号只表示外层人工入口已授权，PowerShell
不声称能证明人的意图；每个副作用边界仍须重新检查身份和 owner。

### 2.3 包外执行器

注册器把 `scripts/` 发布到 `$DSH_HOME/auto-upgrade/scripts/`，避免自更新包时删除正在执行的工具。
发布会校验源树、必需入口、staging 树、目标树和 stamp：

- stamp 包含 bundle 版本与 scripts 树 SHA-256，同版本不同代码也会重新部署；
- 旧树保留到新树与 stamp 发布成功，stamp 失败会恢复旧树/旧 stamp；
- 目标树必须与源树一致，正确 stamp 不得掩盖缺文件或被改文件；reparse point 比较缺口见 ROADMAP；
- 无效源或发布失败不阻断 skill provider 注册，但 runbook 必须显示
  `EXECUTOR_NOT_READY / model-required`；
- 已发布后的旧 backup 清理失败是独立 `cleanupError`，不把成功发布改判 NOT_READY。

固定路径 rename 窗口、跨进程部署协议与同步哈希成本仍是独立残留，不由 readiness 顺带解决。

## 3. 主流程与仓库映射

```text
scan（只读）
  → plan（Skill / 模型判断）
  → Verify（profile/core 候选 + dump/boot + 证据 finalize）
  → DryRun / 用户 apply
  → Promote（durable intent + 两次 rename）
  → Postcheck（live-candidate attestation）
  → Commit / Rollback
  → committed 后可创建独立 Revert T2
```

| 路径 | 当前责任 |
|---|---|
| `lib/index.js` | provider、两个 candidate、执行器部署 readiness |
| `skills/` | 判断 runbook、用户专用 apply runbook、失败族与报告格式 |
| `Invoke-AutoUpgradeScan.ps1` | 扫描、快照、报告、保留与入口状态 |
| `Invoke-AutoUpgradeVerify.ps1` | 插件或 DSH-core 候选构建、形状检查、安装、dump/boot、报告与 finalize |
| `Invoke-AutoUpgradeSwitch.ps1` | Promote、Postcheck、Commit、Rollback |
| `Invoke-AutoUpgradeRevert.ps1` | committed T1 → 独立 T2 |
| `Invoke-AutoUpgradeSupervisor.ps1` | detached worker 入口、fixture/heartbeat 与 durable step |
| `Invoke-AutoUpgradeToolProbe.ps1` | 相对 fixture 驱动的确定性工具 A/B |
| `Invoke-AutoUpgradeHostToolProbe.ps1` | 实验性宿主内 probe 场景编排（非默认 Postcheck） |
| `Restore-AutoUpgrade.ps1` | recovery preview / execute、CloseFailed、live-base 健康收尾 |
| `AutoUpgrade.Core.psm1` | canonical JSON、哈希、脱敏、SemVer、journal、锁、宿主与身份读取 |
| `AutoUpgrade.Artifacts.psm1` | 快照、报告、entry/state、owner 与 retention |
| `AutoUpgrade.Transaction.psm1` | manifest、验证、提升、恢复、Commit |
| `AutoUpgrade.Evidence.psm1` | attestation 写入与校验 |
| `AutoUpgrade.Gates.psm1` | 有界进程、dump/boot 与 capture |
| `AutoUpgrade.Health.psm1` | live-base 探针与证据 |
| `AutoUpgrade.Readiness.psm1` | 九动作封闭 readiness 投影 |
| `AutoUpgrade.Supervisor.psm1` | durable job、lease/fencing、heartbeat 与恢复 |
| `AutoUpgrade.LiveActivation.psm1` | live stop→commit→start→probe 与失败分层 |
| `AutoUpgrade.ProfileActivation.psm1` | live `cordis.patch.yml` 受管禁用块与逐字节恢复 |
| `AutoUpgrade.ToolProbe.psm1` | same-plan 工具 A/B 分类与脱敏报告 |
| `AutoUpgrade.HostProbe.psm1` | inventory RPC 证据（非工具调用） |
| `AutoUpgrade.HostToolProbe.psm1` | 实验性 --patch host probe 编排 |

## 4. CLI 与副作用契约

所有入口向 stdout 输出一行 privacy-safe JSON；人类报告和 journal 是落盘证据，不用自然语言代替
机器状态。通用退出码：

| 退出码 | 含义 |
|---:|---|
| 0 | 成功或合法幂等 no-op |
| 2 | 门禁、前置条件或健康复验的预期失败 |
| 3 | 锁忙、参数冲突或 owner 需人工裁决 |
| 1 | 未知状态、损坏记录、意外 I/O、无效显式 Home 或 OutputPath 失败 |

- 每个脚本头部声明读写路径；日志写 `journal.jsonl`，脚本不打印人类话术。
- DryRun 与真实 mutation 必须使用相同的 planner / lifecycle / owner 判定，零业务写入；Restore
  preview 也持锁。终态重试与 owner 的共享前置语义见第 10 节。
- `changed` 表示实际持久化变化，包括 record、attestation、entry/state，不等于发生生产 rename。
- Scan 只读；生产 rename 只能经用户 apply 下的 Switch/Restore 流程，Revert 先创建独立 T2
  再复用这些路径。`-NoBoot` 的 `rehearsed` 不具备提升资格。
- 产品运行期预算 `candidateMinutes` / `webRealMachineMinutes` 与开发验收的 30 分钟预算是不同
  命名空间，不共用变量或配置来源。

## 5. Transaction manifest 与目录事务

### 5.1 权威边界

| 载体 | 权威 | 不得伪装成 |
|---|---|---|
| `tx/<txnId>.json` | 生命周期、路径、身份、intent、steps、证据引用、终态 | 脱离磁盘现场的 rename 完成证明 |
| live / candidate / quarantine / discarded | 物理真实现场 | 仅凭目录存在就证明归属 |
| attestation + raw evidence | 有界探针事实及 host/artifact/plan 绑定 | 模型叙述或全功能健康保证 |
| `journal.jsonl` | append-only 意图、动作、失败与恢复审计 | 唯一物理恢复权威；尾部可能撕裂 |
| `state.activeTransaction` | 当前入口 owner 的缓存/指针 | 无其他非终态记录的证明 |
| `AUTO-UPGRADE-START-HERE.md` | 人和接管模型的恢复导航 | 最终事实来源 |

一个外层 `$DSH_HOME` 在 M1 只允许一个非终态事务；历史终态数量不限。锁序列化命令，不替代
事务生命周期所有权。v4/v5 reader 有显式迁移语义，未来或不可解析 schema 在任何 rename、
probe 或证据写入前 fail closed。

### 5.1.1 targetKind 与宿主身份

`targetKind` 只有 `profile`（缺省，兼容全部旧记录）与 `core`。profile 的路径、manifest、
ownership 和内容指纹算法不变；core 显式记录 `targetPackageRoot`：

| 目标 | live | upgrade candidate | revert candidate | manifest / ownership |
|---|---|---|---|---|
| profile | `home/profiles/<profile>` | `shadow/<txn>/home/profiles/<profile>` | `quarantine/<source>/original` | 既有 profile 算法 |
| core | `targetPackageRoot` | `shadow/<txn>/core/packageRoot` | `quarantine/<source>/original` | `core-package-v1` / `core-ownership-v1` |

core manifest 只哈希 `package.json` 原始字节；ownership 哈希 `package.json`、`lib/bin.js` 和
`node_modules/.package-lock.json`（缺省记为 missing），避免身份检查反复遍历整个闭包。候选
内容仍用 `candidate-content-v2` 全树哈希，只在候选冻结/提升边界计算。

Verify 报告写经 `ConvertTo-AutoUpgradeSafeValue` 投影的 `hostIdentity` 与
`hostIdentityDigest`；事务写同值 `verificationHostIdentity` / digest。Promote、Postcheck 和
Commit 用当前 descriptor 重算并比较。core 提升后写入 `promotionHostIdentity` / digest：
提升前用 verification 身份，提升后用 promotion 身份；revert 没有 promotion 身份，由
Postcheck attestation 绑定。旧记录没有身份字段时保持可读，但有身份字段就必须 fail-closed
地匹配。

core 候选只接受 global-npm `packageRoot` 闭包和精确 semver；Node 要求不再写死，而是读取
候选自身 `engines.node` 后用同一 SemVer 判定，缺失或不可解析均 fail closed。任何已部署
bundle 被 dump skip 都是硬失败。core 安装使用 npm 官方 global 布局（保留 hoisting），因为
`dsh-web` 的 `typert.host.js` 依赖未在自身 manifest 声明的 hoisted `zod`。

### 5.2 Promote 与补偿

```text
created → staged → verified → promoting → promoted → committed
   │          │          │          │
   │          │          │          └→ failed / rolled-back
   └──────────┴──────────┴→ aborted / rehearsed（按具体入口）
```

提升的硬顺序：

1. 验证 report schema/txn/profile/readiness、record readiness、manifest/ownership/content 身份、
   目录形状与同卷条件；
2. 原子写 `promoting` intent；
3. 第一次 rename 前重证 live=base、candidate=verified；
4. `live → quarantine/<txn>/original`，持久化第一步；
5. 第二次 rename 前重证 candidate、quarantine=base、live 空缺；
6. `candidate → live`，记录 `promoted`；
7. Postcheck 通过才可 Commit；失败按路径回滚或保留人工现场。

rename 使用同卷 `Directory.Move`，不以复制+删除伪装原子。补偿只恢复已证明的 quarantine base；
candidate 或无关路径读取失败不得阻断这一证明。任何 `rolled-back` 必须对应真实恢复后的 live，
不能仅由 catch 分支或候选缺失推断。

### 5.3 Committed 后独立 Revert

T1 committed 后不可重开。T2 使用新 txnId、`kind=revert`、`revertOf=T1`，重新证明：

- live 仍是 T1 candidate；
- T1 quarantine 仍是 T1 base；
- Home/profile/路径、owner 与同卷条件仍有效。

当前 live 成为 T2 的 base/quarantine，T1 original 成为 T2 candidate。T2 使用自己的 intent、
Postcheck 与 Commit；T1 历史保持不变。恢复不依赖网络、snapshot replay 或逐文件写回。

## 6. 证据、门禁与健康

### 6.1 固定门

| 门 | 当前判据 |
|---|---|
| dump | 退出 0，完整流为非空顶层 YAML 序列；拒绝额外 document，不以有界 tail 代替全流判断 |
| boot | 隔离 Home、`--port 0`、整门 deadline、有界流式 capture 与进程树清理 |
| HTTP | 带 token URL 必须 200 + `__DSH_BOOT__`；只有无 token 探针允许 401-alive 降级 |
| candidate shape | dump/boot 前后均检查 exact target 与声明依赖，门后漂移不得冻结为 verified |
| profile copy | 复制 profile 除顶层 `node_modules` 外的全部状态，保留隐藏目录、空目录、ledger 与嵌套依赖；其它 reparse point 一律拒绝且不跟随 |
| 内容身份 | 候选整树（含 `node_modules`）以 `candidate-content-v2` 绑定；reparse point 记录而不跟随 |
| boot 归因 | 启动 stderr 中的激活诊断解析为 `failingEntries` / `refusalClass` / `activationDiagnostics`，`reasonCode` 取 `BUNDLE_REFUSED_CONTRACT`、`BUNDLE_REFUSED_DECLARATION` 或 `STARTUP_FAILED` |
| host restart | `Start-AutoUpgradeWebHost.ps1` | `CreateProcessW` + `DETACHED_PROCESS|CREATE_NO_WINDOW`，不继承句柄，`.cmd` 包装器重定向日志 | 关窗口不再杀宿主 | 返回 `{ok,pid,port,url,log,waitedMs}` |
| gate report factory | `New-AutoUpgradeGateReport` 是 skip/config-only gate 的唯一构造来源；`ConvertTo-GateEvidence` 先补全缺失字段 |
| self promotion | `Start-AutoUpgradeSelfPromote.ps1`：预检端口归属 → 脱离 worker → switch/postcheck → commit → 静默重启 |
| ledger archive | `scripts/Move-AutoUpgradeLedger.ps1` | 把 reports/tx/shadow/journal 等证据移入 `<home>/auto-upgrade-archive/<stamp>/`；保留 policy/state/locks/scripts；可续事务时拒绝 |
| registration state | `Get-AutoUpgradeRegistrationState`（installed/bundled/version）与 `Repair-AutoUpgradeRegistration.ps1`（备份后只追加 bundle 项）；Scan 以 `registration-not-registered` 暴露“安装了但宿主不加载” |
| service dependencies | `AutoUpgrade.ServiceDependency`：demands=profile/bundle patch 里 `^preset-` 行的 `inject:`；providers=bundle 自身代码的 `provide(...)`（字面量与别名绑定）；`Resolve-AutoUpgradeStagedDisableSet` 把被预设注入的服务提供方移出停用集合（`keptEnabled`），提供方未被预演证明可用则抛 `PRESET_SERVICE_DEPENDENCY_CONFLICT`；`uncoveredEntries` 上报 bundle 边界外的第三方条目 |
| tool A/B plan | `New-AutoUpgradeToolProbePlan.ps1` 从事务记录推导双场景：sceneA=live（安装图指纹）、sceneB=冻结候选（内容指纹），identity 互异且各带 `profile`；候选字节漂移即拒绝；`-Check` 区分 current/stale；core 记录直接拒绝（core 证据是真实 boot，见 `CORE_EVIDENCE_IS_BOOT`） |
| core evidence gates | core 的 postcheck 与 Commit 都不要求工具矩阵：`Test-AutoUpgradePostcheckMatrixRequired` 判目标，`Get-AutoUpgradeCommitPreflight` 只对非 core 计算 `$requiredSuite`；core 用 boot suite + `live-activation-v1` 作提交证据 |

boot 门失败不再只存匹配短语。`ConvertFrom-AutoUpgradeActivationLog` 只接受宿主自己的
`<entry> (<package>): Error|Warning: <msg>` 形状（防插件自述伪造），按
`runtime-contract > declaration > runtime-error` 归类；`Get-AutoUpgradeIsolationDecision`
只在“宿主点名了具体 entry”时判定隔离可行，并由 `Get-AutoUpgradeVerifyNextActions` 产出按
优先级排序的 `nextActions`（隔离并继续 > 挂起本体升级）。Core Verify 默认在该判定成立时用
一次 bundle 隔离重试候选（`coreIsolation.mode=auto`，`-NoAutoIsolate` 关闭）。

运行时脚本副本（`<home>/auto-upgrade/scripts`）由 `Install-AutoUpgradeRuntime.ps1` 物化，
带 `.scripts-version` 标记；`Get-AutoUpgradeDeploymentState` 判定
`not-deployed` / `unversioned-copy` / `version-drift`，陈旧副本自己
`Assert-AutoUpgradeDeploymentCurrent` 硬拒（`DEPLOYED_SCRIPTS_STALE`），Scan 把漂移报成
`deployment-scripts-stale` 待办。`failed` 事务不是活 owner：它不计入 active，单独以
`failed-transaction-unconverged` 报出收敛选项。

候选环境禁用 telemetry。证据 URL 去 query，完整 token URL 只在内存中使用。静音 overlay 只
用于 BootGate（`--dump-default-config` 不接受 `--patch`），写到事务目录，不进入候选或生产
`cordis.patch.yml`。

### 6.2 Postcheck attestation

当前 schema v1、suite `boot-web-v1`。`live-candidate` 为 version 4：除下列通用绑定外，还要求
宿主在进程存活时回答一次 `pluginInventory/list`，并把归一化的 `{entryId,moduleName,enabled,
fiberPhase}`、计数与耗时写入门证据。`live-base` 保持 version 3；validator 同时接受 3 和 4，
但 v4 缺 hostProbe 必须拒绝。

证据至少绑定：

- txn/profile/scene、attemptId、raw/main/tx reference；
- live path 与当前 ownership；
- host executable/version/source/packageRoot 及实际 Gate executable；
- probe suite、planHash、状态、HTTP/marker、raw evidence 路径与 SHA-256；
- v4：host RPC 的 endpoint、entryCount、activeCount、排序后的 entries。

`live-candidate` 的 passed 是首次 Commit 的必要条件而非充分条件；Commit 还共用 activated
shape、live=candidate、quarantine=base 的身份 preflight。already-committed retry 是独立的元数据
修复路径，不重验旧 live，但也不能绕过 owner 规则。

物理回滚后另写 `live-base` 证据。只有当前 validator 通过才能描述生产恢复健康；失败保留物理
恢复事实并转 ATTENTION，不自动再提升。运行时改写的 `settings.yaml` 与
`compatibility.json` 在 probe 前后保存/恢复，其它插件自写文件不在当前清理合同内。

### 6.3 有限保证

A/A₀/B₀/B 是目标证据链：复制保真、候选对照、提升物理连续性与生产健康。当前
`tool-ab-v2` 已接入 Postcheck/Commit 硬门，保存可独立重算的最小原始 A/B outcome；inventory
不再被单独冒充为工具可调用证据。有限采样仍不解决 candidate→foreign→candidate 的完整 ABA。

## 7. AutoUpgradeReady(action)

readiness 回答「当前现场能否执行一个有界标准动作」，不是全局 DSH 健康布尔值，也不是持续监控。
九个 action 固定为：

- `SCAN`、`VERIFY`、`REVERT_CREATE`、`PROMOTE`、`POSTCHECK_LIVE_CANDIDATE`；
- `COMMIT`、`RECOVER`、`CLOSE_FAILED`、`POSTCHECK_LIVE_BASE`。

输出 envelope schema v1 包含 action/readyClass/preview/decision/reasonCode/facts/lastDurableStep/
missingEvidence/allowedNextActions。集合封闭：

- `ready` 是唯一授权态，只配 `OK` 或 `ALREADY_TERMINAL` 且 missingEvidence 为空；
- `deny` 是硬约束拒绝，不得建议绕过；
- `model-required` 是停车接管，不是模型可自行填写 ready 的通行证；
- 未知 action/schema/事实、求值异常不得 ready；preview 与 execute 使用同一 apply 规则。

readiness 自身零业务写入，并复用 planner/validator/context/lifecycle。executor 在锁内、intent
前、每次 rename 前、外部进程返回后与终态发布前重新读取现场。终态恢复的共享前置规则见第 10 节；
不能用 envelope 的形状封闭掩盖语义分叉。

## 8. 快照、报告、journal 与保留

- 快照只含 profile 清单 allowlist，不含 `node_modules`、`.git`、`.pnpm`；单文件超过 1 MiB 只记
  哈希不存正文。文件与 manifest 在 `.staging-*` 完成后一次目录发布。
- 快照是证据，不是自动恢复来源；hash/copy 对并发写入不是原子，引入 replay 前必须重做。
- 报告包含插件状态、功能变化与待决事项。机器 attestation 是授权证据，Markdown 是可重建视图。
- 结构化值与文本落盘前统一脱敏；敏感键、header、URL userinfo/query 与真实 Home/用户名不得进入
  报告、journal、entry 或 CLI。
- journal 容忍撕裂行，seq 取所有有效记录最大值再递增；批量删除使用一次 seq 读取与一次 append。
- 默认每 profile 保留 5 快照、30 组完整 scan/verify/revert 报告、30 baseline；非法/半成品与单边
  证据保留并计数，活动或损坏事务时暂停清理。retention metadata shape 的现有缺口见 ROADMAP。

## 9. 测试与兼容基线

固定命令：

```powershell
node --test "test/*.test.mjs"
pwsh -File test/ps/Run-All.ps1
```

- Node 覆盖 registrar、bundle/skill 形态、零运行时依赖与打包白名单。
- PowerShell 使用零依赖断言 harness，覆盖纯函数、事务、证据、CLI、故障注入与删守卫变异。
- 真实 kill 测试只使用临时 Home；恢复测试保留第二次 planner 与 CLI 进程隔离，不用纯内存 mock
  冒充真实子进程验证。
- 当前基线为 transaction v5、verification report v3、attestation v1、suite v3/v4/v5、
  `candidate-content-v2`。兼容细节与已接受限制以 [ROADMAP.md](../ROADMAP.md) 为准。
- 完整交付仍须按协作规范完成打包、`plugin_check`、Web/Desktop 阶梯；单元测试不能替代实机证据。

## 10. R15 终态与宿主证据契约

本节描述 `0.1.3-rc.5` 已具备的行为；第 1–9 节仍是总体契约。

### 10.1 判定层次与持久事实

- manifest 带可选 `terminalOutcome=closed-unverified`；读取旧记录时，最后一个 durable
  `close-failed` step 提供同等语义。其它终态不伪造该字段，也不把 liveHealth=unknown 改成健康。
- close intent 在写 entry/state 前先落 record/journal。entry/state 写失败返回 exit 1，但 durable
  record 已可用于幂等重试；重试不得再次 probe，也不得把未验证现场写成健康 IDLE。
- 终态判定由若干共享只读 helper 组成：`Get-AutoUpgradeRecoveryPlan` 决定 action/phase，
  `Test-AutoUpgradeClosedUnverified` 与 `Get-AutoUpgradeCloseFailedProblems` 识别 close intent，
  `Get-AutoUpgradeRepairOwnerDecision` 判定 owner，`Test-ReadinessAuthorized` 判定 apply 授权。
  Restore、Switch、Readiness 复用这些 helper，而不是各写一套终态条件。
- 判定不跨副作用缓存：在真正 probe、rename、record/journal、entry/state 写入前，入口仍在锁内
  重读并重算；新鲜复查不是可删除的“重复代码”。
- R15 尚未抽出单一 `Decision` 类型或全动作 `ActionSpec` 表；上述 helper 是语义上的共享前置。
  全动作数据化属于后续架构收敛，不能把本文当作已完成该重构的证明。

### 10.2 终态与 owner 矩阵

| 现场与动作 | 实际副作用 | 判定 |
|---|---|---|
| foreign owner、健康完整、无修复工作的纯 noop | 无 | `OK/ALREADY_TERMINAL`，允许 |
| stale self-owner + 新 nonterminal，需 entry/state/probe | 对应实际写 | `OWNER_CONFLICT`，禁止全部副作用 |
| CloseFailed 已落 aborted，普通重试且无新事务 | entry/state（必要时 record/journal） | 幂等恢复 `closed-unverified / ATTENTION`，不自动 probe |
| CloseFailed 后出现新 nonterminal，仍需终态/修复写入 | 对应实际写 | `OWNER_CONFLICT`，普通 Restore 与 CloseFailed 均不得覆盖新现场 |
| rolled-back，live=base，合法保留 candidate，无 quarantine/discarded | 按实际 noop/健康修复 | 不因 candidate 单独判冲突 |
| rolled-back，retained candidate 与 discarded rollback 证据同时存在 | 无 | `model-required / RECOVERY_AMBIGUOUS`，不提供标准变更动作 |
| 合法 retained-candidate 现场但 quarantine 存在 | 无 | `PHASE_CONFLICT` |
| 合法 retained-candidate 现场但 live=candidate/foreign | 无 | `IDENTITY_MISMATCH`，不得自动改写 live |
| 两个 Postcheck，Preview=false 且 ApplyAuthorized=false | 无 | `APPLY_AUTHORIZATION_MISSING` |

意外 record/journal/entry/state I/O 使用结构化 `PERSISTENCE_FAILED`/exit 1；领域
`PHASE_CONFLICT` 与 `OWNER_CONFLICT` 保持既有退出码。不得用可变全局退出码或错误文本分类。

### 10.3 DSH 0.2.2 宿主证据（已落地）

- DumpGate 同时解析 stdout/stderr 的精确 skip 锚点，并接收 TargetBundle。目标被 skip 是失败；
  非目标 skip 是 degraded；Scan 预测与宿主观察不一致是 evidence-conflict/pending。
- Verify 可完成 degraded 检查并保留完整证据，但 `readyToPromote=false`；Switch 仍只接受
  verified。公开报告只保留有界 bundle 名、stream、状态与计数，不复制敏感原始日志。
- BootGate 区分 warning、did-not-activate 与 startup-failed；startup log 只投影安全文件名和分类
  计数。既有 token、URL path/query、HOME/TEMP 脱敏边界不变。
- registry 按 npmjs→npmmirror 回退且只缓存成功。plugin=npm-latest 与 core=latest-tag（`latest` 是默认安装会拿到的版本；更高 tag 只记录不推荐，含
  prerelease）暂时保留为两种显式 selectionPolicy；本轮不借原因码统一改变升级渠道。

## 11. T5-B 多 profile 影响域与 T6 候选隔离（rc.14）

### 11.1 配置与选择

- 自 T6-R0 起，唯一用户配置源是 `$DSH_HOME/auto-upgrade/policy.yml`；其
  `coreImpact.skipProfiles` 是唯一的跳过来源，缺文件表示不跳过。`schemaVersion` 只接受 `1`，
  profile 名按现有 profile 命名规则校验。旧 `config.json` 已存在即 fail-closed 并提示迁移，
  不再双读。
- Core Verify 排除 target 自身与 Electron 独占的 `desktop`；其余带 `package.json` 的
  profile 全部进入影响域。被配置跳过的 profile 和 Desktop 都写入
  `coreImpact.selection.excluded` 及原因，不能从报告里消失。
- 影响 profile 不复制依赖树：`Copy-AutoUpgradeProfileState -SkipAllNodeModules` 复制状态，
  `Mount-AutoUpgradeProfileDependencies` 把 live `node_modules` 以 junction 挂入候选。
  每个 profile 先跑 bundle-layer dump，再跑 merged `--dump-config` 配置门（`Get-AutoUpgradeConfigText`），
  只有声明 `@deepseek-ai/dsh-web-app` 的 profile 才追加 boot。没有 web-app 的 headless profile
  标为 `runtime=config-only`：它证明配置层可加载，不证明 HTTP 运行时，也不伪称 boot 通过。
  注释-only 的 `cordis.patch.yml` 会被 merged config 门拒绝（YAML null 不是顶层数组）；这类
  旧测试 profile 必须显式进入 `coreImpact.skipProfiles`。任一影响 profile 的 dump/config/boot
  失败或降级，core 候选都不能 `readyToPromote`。

### 11.2 候选 bundle 隔离

- `Invoke-AutoUpgradeVerify.ps1 -TargetType Core -IsolateBundles` 从候选 `--dump-config`
  解析 entry 到声明 bundle 的映射；声明但无 entry 的 bundle 作为 inactive 单独记录，不冒充
  已测试，也不会被重新启用。未声明的 core entry 不参与禁用。
- 隔离矩阵先禁用 `@deepseek-ai/dsh-base`/`dsh-web-app` 之外的全部声明插件 bundle 作为基线，再按每批最多 5 个启用；批次失败时逐 bundle
  探测，若单独健康的 bundle 组合仍失败，则保守停用整批。最后必须用已验证集合再启动一次。
- 失败 bundle 的 entry 以 `disabled: true` 写入候选 profile 的 `cordis.patch.yml`，其余
  bundle 保持启用；报告记录 `coreIsolation`。
- `Invoke-AutoUpgradeStagedActivation` 仍是可复用的纯编排原语，但旧 Switch
  `-StagedActivation` overlay 不是默认完成链：它缺少真实 Host 的 live enabled-set attestation，
  不能替代 Supervisor baseline → ≤5 批次 → final → `live-activation-v1` → Commit。
  旧开关已在 N10.6 从 Switch 物理删除（参数、helper、Postcheck 分支），默认 runbook 只保留 Supervisor 路径。
  `BundleIsolation.Tests.ps1` 继续保护纯 helper 的成功、失败拆单、空集合和平台 keep-list。
- Desktop 不参与本机制。

## 12. v0.3 静默窗口与 live activation（N9 交付边界）

本节只记录现行事实；N8/N9 已完成项不再写成待办：

- 唯一用户配置源是 `$DSH_HOME/auto-upgrade/policy.yml`；旧 `config.json` fail-closed。N9.6 已扩展
  schedule/mode/scope/budget/retention/pins/excludes/exemptions/knownUnknowns 的强类型解析与校验；
  默认仍是每日 18:05 轻扫描、周一 03:05 深度判定、`Asia/Shanghai`。真实 scheduler 尚未运行。
- Supervisor 已用 worker PID/startTime 判断 owner，并在 adapter 副作用前执行 fencing 与身份检查；
  活 owner 超时也不会被第二 worker 接管。恢复承诺仍是持久 intent + 幂等 adapter，不是通用
  exactly-once；M4 的 contract/bootstrap 尚未嵌入 Switch/Supervisor 调用链。
- `AutoUpgrade.LiveActivation.psm1` 已编排 baseline → ≤5 批次 → final，Transaction Commit 要求
  绑定事务和 Host 身份的 `live-activation-v1`。默认 Core runbook 已切到
  `Supervisor -Kind live -Start -Confirm`；旧 Switch `-StagedActivation` 已在 N10.6 删除，
  传入会由参数绑定报错。
- Evidence writer 按 failedBundles 写 committed 或 committed-degraded，validator 校验其一致性；
  `tool-ab-v2` 与 scoped HostProbe fail-closed 已交付。活跃判断为 enabled 且 phase active。
- 原子 promote 与 rollback 都在第二个 rename 前重读身份。rollback 只以 quarantine 对齐 base、
  以 discarded 作为证据；不得把已移动 live 树的 runtime-only 写入与冻结 candidate 比较，也不得
  为“消重”删除 promote 的新鲜复查。
- Desktop Prepare 输出 schema v2 的 backup.path、preparedBackupHash、source/expected identity 和
  真实 terminal；Resume 接受 committed/committed-degraded，并校验 preparationApproval 的明确身份迁移。
  真实 Electron 操作始终需要独立 opt-in，默认测试只用 fake adapter。
- M5 InstallNew 只接受用户明确给出的精确包名，歧义即停，并复用 Verify `-AddBundle`；不新增安装引擎。
- `WebLive.Acceptance.ps1` 等真实宿主测试保持独立 opt-in，必须同时提供显式开关和隔离
  `AllowedRoot`，不进入默认 Run-All，不触 Desktop 或 ambient Web。当前代码版本是
  `0.1.5-agent.20`；施工版本按 `COLLABORATION.md` 递增 agent 序号，同版本不得换内容重复 pack。

- 真实演练：本地构建的 `0.2.2-rc.3` 候选 `core-20261113215829-30c8f2`（ambient 宿主仍为
  `0.2.2-rc.2`）的 16 个可隔离 bundle 在 baseline、3 个批次和 final 中全部通过，
  `failed=[]`、`patchApplied=false`；该候选只做 Verify，已 abort，未提升。同一轮 T5-B
  包含 `corecanary`/`webaccept` 两个 web-boot 和 `headless`/`headlessaccept` 两个
  config-only；`conc02`/`conc03`/`r9probe`/`coreprobe` 是显式配置跳过，Desktop 以
  Electron 独占排除。


