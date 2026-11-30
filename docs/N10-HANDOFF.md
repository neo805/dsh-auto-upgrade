## 0. N10.20（2026-12-01）：停用清单要看见平台预设的服务依赖

| 缺陷 | 实测症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| 停用清单只看 bundle 边界 | 停用 `bili-compaction-gate` 后四个内置预设全 `pending (waiting for service: biliBasicCompactionPolicy)`，续测建不出新会话 | `AutoUpgrade.ServiceDependency`：读 `inject:` 与 `provide(...)`（含别名绑定），把被预设注入的服务提供方移出停用集合并记 `keptEnabled` | `DesktopPresetDependency.Next`(25) |
| 提供方不可用时不拒绝 | 保留会炸首启、停用会锁死预设 | `PRESET_SERVICE_DEPENDENCY_CONFLICT` 拒绝出清单 | 同上 |
| 边界外条目静默 | profile patch `insert` 的 `ocr`/`mcp-*` 不在清单里，AC-6 未真正达成 | `uncoveredEntries` 显式上报 | 同上 |
| Desktop 续测缺 adapter | 只能手工调 `plugin_manager`，代码里没有 Electron 实现 | `DesktopResume.ps1 -ListAdapterContract` 打印 8 个 scriptblock 契约 + 手工路径，文档写成受支持路径 | `DesktopResume.Next`(111) |

未做：没有实现 Electron adapter（Desktop 由 Electron 独占，插件走平台工具是设计选择）；
`keptEnabled` 里的插件在续测结束后是否恢复原状态，仍由操作者按清单决定。
## 0. N10.19（2026-11-30）：core 提升的最后一公里

| 缺陷 | 实测症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| postcheck 索要矩阵 | promote 已成功，`Switch -Postcheck` 报 `postcheck requires pre-change tool A/B evidence`，事务停 promoted | `Test-AutoUpgradePostcheckMatrixRequired` 按目标取证据；core 不解析矩阵 | `CoreVerification.Next`(30) |
| commit 索要 v2 | live activation 通过后 live-commit 报 `commit requires tool-ab-v2 … boot-web-v1` | `Get-AutoUpgradeCommitPreflight` 仅对非 core 计算 `$requiredSuite` | `CoreVerification.Next`(30) |
| 自启宿主被判外来 | `Start-AutoUpgradeWebHost.ps1` 起的宿主没登记，Supervisor 报 `CONCURRENT_HOST_DETECTED` | 新增 `Register-WebHostAdapterStartedHost`，启动器返回前登记 | `WebHostStart.Next`(20) |

未做：bundle 被隔离后 `committed-degraded` 的措辞仍是“degraded”，后续可在报告里区分
`disabled-by-isolation`；`dsh-effort-router` 需等其运行时契约更新后再启用。## 0. N10.18（2026-11-30）：core 证据最终化

| 缺陷 | 实测症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| core finalize 仍要矩阵 | dump+boot+impact 全过、`phase=verified`，`Update-AutoUpgradeVerificationEvidence` 报 `verification report has no pre-change tool A/B matrix` 并 abort | `Get-AutoUpgradeToolAbCommitProblems` 对 core 直接返回空问题；Verify finalize 显式 `-DeferToolMatrix:$isCore` | `CoreVerification.Next`(23) |

未做：core 隔离 overlay 仍由 Verify 自动触发；提升仍走 `Start-AutoUpgradeSelfPromote.ps1`。
## 0. N10.17（2026-11-30）：注册状态（安装不等于加载）

| 缺陷 | 实测症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| 安装了但没注册 | `dsh-auto-upgrade` 仍在 web 的 `dependencies`，`dsh.profile.bundles` 里已无该项；宿主不加载 bundle，技能消失，事务执行到一半才报“未注册” | `Get-AutoUpgradeRegistrationState` 逐 profile 报告 `installed/bundled/version` 与 `unregistered`；部署状态附带 `unregisteredProfiles` | `RegistrationRepair.Next`(26) |
| 扫描沉默 | 该状态只被当作“未部署依赖”，没有待办项 | Scan 生成 `registration-not-registered`，首选项即修复命令 | `RegistrationRepair.Next`(26) |
| 没有修复入口 | 只能整包 `remove`+`add`，而这正是事故前后发生的操作 | `Repair-AutoUpgradeRegistration.ps1`：备份后只追加 bundle 项、幂等、未安装拒绝、`-DryRun` 安全 | `RegistrationRepair.Next`(26) |
| runbook 误导 | 文档建议 `remove`+`add` 更新 | 改为 `add` 新版本；注册缺失先修复并 `--dump-config` 确认 | 文档评审 |

未做：没有自动在 Scan 阶段改 profile —— 修复必须显式执行，避免扫描产生副作用。
## 0. N10.16（2026-11-30）：core 证据路线（boot 即证据，矩阵只约束插件）

| 缺陷 | 实测症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| core 被工具矩阵当硬闸门 | dump+真实 boot 全过、隔离探针 11 次，仍判 `rehearsed`、`readyToPromote=false`；`-SkipInstall` 重验报 `TOOL_PROBE_REQUIRED` | `$requiresToolProbe` 与“无矩阵即 rehearsed”两条判断排除 core（`CORE_EVIDENCE_IS_BOOT`） | `CoreVerification.Next`(20) |
| plan 生成器把 core 当 plugin | sceneA `dshHome` 落到 npm `node_modules`、`profilePath` 指向包目录，两个宿主都起不来，`-Check` 还报 `plan-current` | `New-/Test-AutoUpgradeToolProbePlan` 对 core 直接拒绝并说明证据是 boot | `CoreVerification.Next` 同文件 |
| 场景靠猜 profile | 宿主场景用目录叶子名当 `--profile` | plan 增加 `profile` 字段；`Invoke-AutoUpgradeHostProbeScene -ProfileName`；CLI 传递 | `CoreVerification.Next`(源码断言) + `HostToolProbe`(17) |
| 上一轮 rehearsal 挡住下一轮 | `state.json` 卡 ACTIVE，重验报 `transaction-active` | supersede 支持 `-TargetKind core`（同 profile + 同 core 版本 + 候选版本匹配），并清掉陈旧 state owner | `TransactionSupersede.Next`(12) + `CoreVerification.Next`(20) |
| 入口文件误报 | `AUTO-UPGRADE-START-HERE.md` 写“未启动宿主”，实际已 boot | 摘要分三档（`-NoBoot` / 缺矩阵仅 plugin / 其他） | 文档评审 |

未做：core 的隔离 overlay 仍由 Verify 默认自动触发（N10.9 已做）；提升仍走 `Start-AutoUpgradeSelfPromote.ps1`（N10.14）。

## 0. N10.12（2026-11-29）：模块自足、执行默认值与测试台账隔离

| 缺陷 | 实测症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| host probe 缺 Core 导入 | `genui` 升级在启动任何 probe 宿主前报“术语 `Resolve-AutoUpgradeExecutableShim` 不会被识别” | `AutoUpgrade.HostToolProbe.psm1` 自己导入 Core | `HostToolProbeCleanImport.Next`(3) |
| 默认值没写死 | 模型把“是否授权自举升级”抛回用户 | 两个 skill 增加“默认执行契约”：默认会话内自举，仅重启前告知 | 文档评审 |
| Start-Process 弹窗 | 测试时反复出现 Windows“选择应用”窗口 | WebHostAdapter 归一到 .cmd/.exe | `WebHostCommand.Next`(6) |
| 没有受支持的提升入口 | 模型自写 promote.ps1 按端口杀进程 | `Start-AutoUpgradeSelfPromote.ps1` + 预检拒绝外来进程 | `SelfPromote.Next`(39) |
| 隐藏启动重复实现 | 启动器自带一份 P/Invoke | 统一到 `Start-AutoUpgradeDetachedProcess` | `WebHostStart.Next`(19) |
| 可见 cmd 窗口 | 重启后出现 cmd.exe，关闭即停服 | 启动器改 CREATE_NO_WINDOW 单隐藏控制台 | `WebHostStart.Next` 18 |
| 历史台账污染测试 | 下一轮模型读到上一轮 PROMOTE/hand-off 并复用 | `Move-AutoUpgradeLedger.ps1` 归档证据、保留控制文件 | `LedgerArchive.Next`(27) |

未做：停宿主/提升/重启仍由操作链显式执行（N11 把它们移入分离 Supervisor）；插件自举升级自身的生产接线仍在 N11。
# N10 施工交接

## 0. N10.11（2026-11-29）：自举链闭环

| 结论 | 实机症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| 同事务续验 | 四步链第 4 步被 `transaction-active` 拒绝 | `Resolve-AutoUpgradeSupersededRehearsal` 以 `superseded` 终止同候选的 rehearsed 记录 | `TransactionSupersede.Next`(12) |
| 矩阵跨回合过期 | `.effort-router/state.json` 每请求重写 | sceneA 改绑 `install-graph-v1` | `ToolProbeStability.Next`(13) |
| probe 直启 `.ps1` | `%1 不是有效的 Win32 应用程序` | plan/probe 统一 shim 解析 | 同上 |
| 重启带控制台 | 关闭窗口触发 CTRL_CLOSE 杀进程树 | `Start-AutoUpgradeWebHost.ps1`（DETACHED + 无句柄继承） | `WebHostStart.Next`(15) |
## 0. N10.10（2026-11-29）：tool A/B 矩阵的官方生成路径

第二次 Web 实战把 `dsh-excel-chat 0.43.0 → 0.45.0` 推到 `rehearsed` 后停住，模型给出四条结论：

| 结论 | 复核 | 处理 |
|---|---|---|
| `tool-ab-v2` 是硬闸门 | 正确，AC-5 要求真实宿主内 A/B，闸门不放宽 | 保留闸门，补官方生成路径 |
| 没有官方生成矩阵的路径 | 正确，只有 `-ToolProbePath` 占位符 | 新增 `New-AutoUpgradeToolProbePlan.ps1`（从记录推导双场景，`-Check` 校验）+ `Test-AutoUpgradeToolProbePlan`；参考 `tool-ab-matrix.md` |
| 矩阵有了也无法在本会话内提升 | 正确，`promote` 需先停宿主（`Transaction.psm1` profile-in-use 检查） | Verify 的 `nextActions` 在宿主占用时追加 `stop-host-before-promote`，文档写明前置 |
| 既有 `ATTENTION` 干扰判断 | 实为旧事务 `close-failed-unverified`，不是阻断 | 文档说明 housekeeping；被取代的 rehearsed 事务用 `Restore-AutoUpgrade.ps1 -TxnId <old>` 关闭（never-promoted 候选 → `abort`，live 不动） |

- **新 CLI 语义**：`New-AutoUpgradeToolProbePlan.ps1 -DshHome -TxnId -ProbesPath -OutPath [-Check] [-Force]`；
  `-Check` exit 0=`plan-current`、3=`plan-stale`、1=参数/记录/阶段错误；只接受 `rehearsed|verified`；
  候选字节与记录指纹不符即拒绝（防止对已变的候选生成注定失败的矩阵）。
- **Verify 的余下链**：`Get-AutoUpgradeToolProbeNextActions` 输出
  `generate-tool-probe-plan` → `run-tool-probe` → `reverify-with-matrix` →（宿主占用时）
  `stop-host-before-promote`；`reverify-with-matrix` 用 `-SkipInstall -CandidatePath <记录候选>`，
  新事务复算的候选指纹与冻结值一致，故无需给 Verify 加 resume 模式。
- **验收**：`ToolProbePlan.Next`(43) 改动前红、改动后绿；`ToolProbe` 86、`BootIsolation.Next` 37、
  `N10ArchitectureContract` 18、`Scan` 94 不回归；实机对真实 `web-20261129043240-711d98`
  生成 plan（sceneA 哈希 `bd43cdcc…`、sceneB 冻结哈希 `a6c95be1…`）。
- 仍未做（N11）：probes 清单的自动采集（当前要求操作者提供只读探针）、把“停宿主→提升→起宿主”
  移进分离 Supervisor、插件自举握手接入生产切换链。

## 0.1 N10.9（2026-11-29）：rc.5 实战首轮修复

首次 Web rc.5 实战在 core 候选 boot 阶段中止，暴露四类缺陷，均已按测试先行修复：

| 缺陷 | 实测症状 | 修复 | 覆盖测试 |
|---|---|---|---|
| boot 失败无归因 | 报告只有 `fatal activation log: did not activate`，没有插件名与原因 | `AutoUpgrade.Gates` 解析 `failingEntries`/`refusalClass`/`activationDiagnostics`，`reasonCode` 区分 contract/declaration/startup | `BootAttribution.Next`(32) |
| 契约拒载被当“新型失败” | `dsh-effort-router` 白名单只到 rc.3，主动 Refusing to load，静态闸门放行 | 隔离判定 `Get-AutoUpgradeIsolationDecision` + 优先级 `nextActions`，Core Verify 默认自动隔离重试（`-NoAutoIsolate` 关闭）；失败族 F14 | `BootIsolation.Next`(37) |
| 运行时副本陈旧/缺失 | 演练实际用 `$DSH_HOME/auto-upgrade/scripts` 的 rc.1 副本，缺 `-IsolateBundles` | `Install-AutoUpgradeRuntime.ps1` 物化 + `.scripts-version`，陈旧副本 `DEPLOYED_SCRIPTS_STALE` 硬拒，Scan 报 `deployment-scripts-stale`；物化目标修正为文档路径（原先多嵌一层 `scripts`）、多 profile 版本联合判定、`-Check` 不能洗白漂移 | `DeploymentRuntime.Next`(44) |
| `failed` 终态像活事务 | 失败事务被计入 active，看不出该收敛什么 | `failed` 退出 active 计算，改报 `failed-transaction-unconverged` 与三条收敛选项 | `FailedTerminal.Next`(13) |

实机复检追加一条（2026-11-29）：在线 Scan 曾把最高 tag `alpha` 当推荐目标（`0.2.3-alpha.3`），
而默认安装拿到的是 `latest`（`0.2.2-rc.5`）。现 core 推荐固定取 `latest` tag
（`selectionPolicy=latest-tag`、`pickedVersion`、`availableTags` 全量记录），更高 tag 只记录不推荐；
已有 `HostCompatibility`(235) 覆盖，实机复验输出 `latest dist-tag 0.2.2-rc.5`。

仍未做（N11）：把“停宿主→提升→起宿主”移进分离 Supervisor、插件自举握手接入生产切换链。

## 1. 当前状态

- N10.1–N10.6 的生产实现已完成，先行测试全部转绿；N10.7 全量回归已通过（`PASS: 92 test file(s)`，退出码 0；Node `node --test "test/*.test.mjs"` 38/38），发布候选已打包并在隔离 Web profile 完成安装与只读扫描验证。**尚未升级任何真实 profile，尚未 push/tag。**
- 发布候选事实：`dsh-auto-upgrade@0.1.5-agent.6`，`npm pack` 53 个条目，tarball `dsh-auto-upgrade-0.1.5-agent.6.tgz`，SHA-256 `A5CD65961967896CD2EA12156D739B0F8FA701B4EE8A2C40CFDE56D1378DE0B9`；隔离安装后 `Invoke-AutoUpgradeScan.ps1` 跑通（status=completed，gatesOk=true，耗时 1113 ms），报告把该插件记为 file 来源、现值 `0.1.5-agent.6`、结论 hold，未伪报 npm-latest。
- 已知测试夹具调整（非放宽安全边界）：`New-TestToolAbEvidence` 默认产出 tool-ab-v2/v6 并保留 `-LegacyV1`；`HostIdentity` 的 profile 形态夹具（无 target 描述符）按生产规则显式使用 `-LegacyV1`，避免“Commit 要 v1、证据是 v2”的自造矛盾。
- `test/ps/N10RegistryDeadline.Tests.ps1` 去抖：原断言要求 1 ms 预算下“请求已到达 loopback”，在机器负载下会偶发失败（客户端可能在发出请求前就被取消），第二次全量回归即因此 1/9 红。改为两段式——先以 5000 ms 预算打一次真实回环请求，证明生产 HTTP 通路确实到达并解析出 `1.2.3`；再用 1 ms 预算断言 `REGISTRY_BUDGET_EXHAUSTED`、`selectedRegistry=null`、attempts=1、未记录成功，回环子进程延迟提高到 600 ms（大于预算、仍小于旧的整秒下限）。旧实现（整秒取整）在此夹具下依旧会接受 600 ms 响应而失败，判别力未削弱；连续 3 次运行 10/10 通过。
- 一次施工事故与恢复（须记录，勿静默）：隔离安装首次误用 `$home` 变量（PowerShell 只读自动变量），导致 `DSH_HOME` 落成 `C:\Users\KEI.NEO`，把 tarball 装进了旧目录 `C:\Users\KEI.NEO\profiles\web`。已用 `dsh plugin --profile web remove dsh-auto-upgrade` 还原该 profile 的 `package.json`（依赖段清空、bundles 回到 base+web-app）；残留的 `node_modules/` 与 `.plugin-manager/` 在 workspace 之外，被 Shadow Auditor 拦截无法自动删除，需人工清理。真实生产 home `C:\Users\KEI.NEO\.dsh` 未被触碰。
- 版本已递增为 `0.1.5-agent.6`（`package.json`、README、TECHNICAL-DESIGN、ROADMAP、CHANGELOG 同步）。
- HEAD 基线为 `df57fc6`，branch=master。工作树在本轮开始前已有大量 N9 修改和未跟踪文件；本轮又增加 N10 文档/测试/实现。**禁止 reset、clean、stash 或覆盖既有工作。**
- 权威任务书是 `docs/DEVELOPMENT-PLAN.md`；竞品裁决见 `docs/COMPETITOR-REVIEW-2026-11.md`；实战手册见 `docs/N10-PRODUCTION-EXERCISE.md`；长期顺序见 `ROADMAP.md`。

## 2. 施工原则

1. 先让当前红灯因生产实现而转绿，不得删除断言、放宽安全边界或把旧行为改回测试预期。
2. 保持 N9 原子事务边界：两次 rename 前重读、quarantine=base 重证、profile/core 两资源域、job/profile/foreign-host 三边界、fresh validator、active/corrupt retention 跳过、external-state watch 与 JobObject 清理。
3. 不顺手重写 Registry、hash、bounded capture 或 Transaction 主链。没有测量证据不做“大扫除”。
4. 普通测试不访问真实生产 scheduler、不安装插件、不升级 DSH；真实 Desktop/生产实战必须用户另行触发。
5. 每完成一项运行对应测试；最后跑全量，不接受用单个绿灯代替全量回归。

## 3. 红灯清单与施工结果

下表“原红灯”是 N10 冻结时的失败数，现已全部转绿；“落地要点”记录施工实际改动，便于复审。

| 测试 | 原红灯 | 施工结果 | 落地要点 |
|---|---:|---|---|
| `test/ps/N10PluginEvidenceClosure.Tests.ps1` | 3/10 | 10 PASS | 新增 `Test-AutoUpgradeToolAbV2Required`，Evidence/Transaction 两处共用同一判定；plugin 新写 v1 被拒且零证据，legacy v1 只读 |
| `test/ps/ActivationEvidence.Next.Tests.ps1` | 2/8 | 8 PASS | liveRpc.ok=false 在写 raw/main 前抛错，零 pair |
| `test/ps/N10SupervisorSafety.Tests.ps1` | 8/25 | 25 PASS | 同 ID 新进程必须查活；lease 记 workerPid+workerStartedAt，过期不等于死亡；RollbackCore 传播 adapter/事务结果 |
| `test/ps/N10WebHostRecovery.Tests.ps1` | 10/22 | 22 PASS | Resume 前按 dshHome+profile 回收遗留 owned host，foreign 永不 kill |
| `test/ps/DesktopPrepare.Tests.ps1` | 2 项 | PASS | disable/enable 集合均含 `dsh-auto-upgrade` |
| `test/ps/DesktopPreparationContract.Next.Tests.ps1` | 2/17 | 17 PASS | DTO 恒 `orchestratorStaysEnabled=false`，file-backed Resume 证明自身参与全禁用/分批 |
| `test/ps/Scan.Tests.ps1` | 11/94 | 94 PASS | updateAvailable 三态；git/file 为 source-baseline/pickedTag=null；undeclared 进 pending |
| `test/ps/HostCompatibility.Tests.ps1` | 2/227 | 227 PASS | 已检查同版本=false，registry failure=null；registry 夹具改用注入 `-RegistryQuerier` |
| `test/ps/N10RegistryDeadline.Tests.ps1` | 4/9 | 9 PASS | HttpClient+毫秒 CancellationToken，1ms 预算不再被放大为 1s |
| `test/ps/SelfUpdateHandshake.Next.Tests.ps1` | 3/30 | 30 PASS | captureError 先于 exit/JSON 判定；真实 Contract 结构化 reasonCode 不再压平 |
| `test/ps/N10ArchitectureContract.Tests.ps1` | 7/18 | 18 PASS | 退役 StagedActivation 物理删除，现役 live 路径保留，Scan 只走 Registry |

配套回归（均为施工后实跑）：`test/ps/WebHostLifecycle.Tests.ps1` 42 PASS（baseline 回滚后新增 restart+probe，`BASELINE_ROLLBACK_UNVERIFIED` 才判 attention）、`test/ps/LiveActivation.Tests.ps1` 35 PASS、`test/ps/CliContract.Tests.ps1` 174 PASS、Node 38/38 PASS。

共享测试夹具 `test/ps/ToolEvidenceFixture.ps1` 的 `New-TestToolAbEvidence` 现默认产出 tool-ab-v2（新增 `-LegacyV1` 保留旧只读路径）；因此 `Evidence`/`Workflow` 中“新写证据为 v1/v5”的断言改为 v2/v6——这是跟随协议升级，不是放宽断言。

## 4. 推荐施工顺序

### A. N10.1 证据协议闭合

- `scripts/lib/AutoUpgrade.Evidence.psm1`：新写 plugin 与 core 同样只接受 tool-ab-v2；v1/v5 仅历史显式只读，不能自动降级转换。
- `scripts/lib/AutoUpgrade.Transaction.psm1:2139-2145`：plugin Commit 的 requiredSuite 改为 tool-ab-v2，candidate-content-v2 不放宽。
- `scripts/lib/AutoUpgrade.Evidence.psm1:1116-1195`：liveRpc.ok=false 在写 raw/main 前失败并给明确原因。

### B. N10.2 Supervisor 与 owned-host 生命周期

- `scripts/lib/AutoUpgrade.Supervisor.psm1`：sameWorker 只有 workerPid 等于当前 PID 才可续跑；其他 PID 先查活，活则拒，死亡接管才 fencingToken+1。profile lease 到期也先查 ownerPid/startTime。
- `scripts/Invoke-AutoUpgradeSupervisor.ps1:211-215`：RollbackCore 先检查 adapter ok，false/throw 不调用文件回滚；adapter+事务成功返回 ok=true，让 LiveActivation 正确判定恢复。
- `scripts/lib/AutoUpgrade.WebHostAdapter.psm1`：StartHost 前按 registry 的 profile/home+PID+startTime+commandLine 恢复并清理旧 owned host；无法确认身份 fail closed，foreign 永不 kill。

### C. N10.3 Desktop 含自身全禁用

- `scripts/Invoke-AutoUpgradeDesktopPrepare.ps1`：删除 dsh-auto-upgrade 豁免和 orchestratorStaysEnabled 语义；Prepare 的 disable 集合、分批恢复集合、operator 文案一致。
- 复用既有包外 Resume，不新增 UI，不把 Web/core 证据外推为 Desktop 实机证据。

### D. N10.4 Scan 与 Registry

- `scripts/Invoke-AutoUpgradeScan.ps1`：updateAvailable=true/false/null；undeclared decision=pending 并进入 pending；npm 离线 pickedTag=null，git/file 等 selectionPolicy=source-baseline、pickedTag=null。
- 删除只被旧测试引用的 Get-NpmDistTags/TagCache，生产只走 Registry。HostCompatibility 已迁移到真实 `Invoke-AutoUpgradeRegistryScan`，不要恢复旧 helper 来凑绿。
- Registry HTTP 使用剩余毫秒取消，不在每次 fallback 重新获得整秒；总预算语义保持，未查询与查询失败均不伪装无更新。

### E. N10.5 握手边界

- `scripts/lib/AutoUpgrade.SelfUpdate.psm1`：在解析 JSON/exit code 前检查 captureError；超限即 canSwitch=false。
- 真实 Contract 非零但输出结构化错误时保留 CONTRACT_VERSION_MISMATCH/CONTRACT_ACTION_INVALID 等 reasonCode；只有 exit0+完整握手校验才成功。
- N10 仍不接 Switch 自动化，不 import N+1，不创建真实 schedule。

### F. N10.6 物理删除退役路径

- 删除 Switch 的 `-StagedActivation`、旧 overlay helper、相关 Postcheck/证据分支；同步 `skills/dsh-auto-upgrade-apply/SKILL.md` 的现行退役说明。
- 保留 `Invoke-AutoUpgradeLiveStagedActivation` 及 Supervisor 的 baseline→≤5 batch→final、health/attestation/Commit/rollback 全链；名称相似不代表同一路径。

## 5. 验收命令

```powershell
node --test "test/*.test.mjs"
pwsh -File test/ps/Run-All.ps1
```

当前测试清单为 Node 38 项、PowerShell 92 个 `*.Tests.ps1` 文件；施工后不得靠删除/改名测试减少分母。全量红灯阶段不宣称整仓通过。

随后按 `docs/COLLABORATION.md` 完成 plugin_check、53-entry tarball/内容 hash、隔离 Web 安装和实机验收。真实 Electron、真实 scheduler、生产升级都不由施工代理自行触发。

全绿后做一次代码 diff 审查，确认没有把测试改成旧行为，也没有误删 N9 安全边界。可本地 commit；push/tag 必须再次取得用户明确批准。

## 6. 实战启动条件

N10 全绿、发布候选和 Web 验收完成后，由用户触发 `docs/N10-PRODUCTION-EXERCISE.md`：先只读 Online Scan，再 Web 第三方插件，再显式 `0.2.2-rc.5` 的 Web Core。Desktop 另行批准；本插件自更新必须等 N11 的 M4 生产接线完成。

