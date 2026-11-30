# DSH Auto Upgrade — 开发计划

> 当前基线：`0.1.5-agent.20`（N10 收尾 + rc.5 实战六轮修复；本轮改动待全量回归与 Web 重装）。
> N9 已完成代码、测试、打包与 Web 影子验收；N10.7 全量为 Node 38/38、`PASS: 92 test file(s)`。真实 Desktop、真实 scheduler 仍待执行。
> 当前阶段：**N10.8 的 Web 优先实战已执行八轮**：运行时契约拒载未归因（N10.9）、tool A/B 无生成路径（N10.10）、自举链断裂与重启方式错误（N10.11）、host probe 模块缺 Core 导入 + 模型把升级授权抛回用户（N10.12）、重启窗口可见（N10.13）、自举提升入口缺失（N10.14）、headless gate 崩溃（N10.15）、core 被工具矩阵误挡（N10.16）、插件从 bundles 消失（N10.17）、core 最终化仍要矩阵（N10.18）、停用清单砍掉被预设依赖的服务提供方（N10.20）。剩余步骤是 N10.20 全量回归 → 重打包 → 更新 Web/Desktop 安装 → 用户在干净会话重跑 rc.5 实战。需求以 `docs/REQUIREMENTS.html` 为准；竞品逐项裁决见 `docs/COMPETITOR-REVIEW-2026-11.md`，施工入口与结果见 `docs/N10-HANDOFF.md`。
> 本文 N10 部分是当前施工清单；后半部分 N9 内容仅作历史设计依据。任何 push/tag 和真实生产变更仍需项目需求者逐次批准。

## 当前阶段：N10 安全收口与 rc.5 实战

### 审查结论

1. **先修真实阻断，不做大扫除。** plugin 新写 tool-ab-v2 却在 Commit 要 tool-ab-v1，会在真实升级最后一步拒绝；Supervisor 同 ID/过期 lease 可双 owner，RollbackCore 丢失成功/失败结果，Resume 可遗留 owned host。这些比新增扫描维度更优先。
2. **截弯取直只删已证明的旁路。** 物理删除 Switch 的旧 `-StagedActivation` 参数、helper 和 Postcheck 分支，删除 Scan 无调用的旧 npm dist-tag helper；保留 `Invoke-AutoUpgradeLiveStagedActivation` 这一现役算法及全部二次身份校验。
3. **不引入第二套激活/事务路线。** N10 继续复用 Switch prepare/postcheck → Supervisor baseline→batch→final→evidence→Commit；M4 不塞进 core-only Supervisor，plugin/profile 也不复制 Core activation。
4. **效率优化以计数和测量为准。** 保留流式 journal、SemVer 和有界 capture；现有 1MiB capture 微基准为 133.144/32.889/45.612ms，没有重写依据。Rollback AC-4 另做冷/热各 20 次 p50/p95/max，不在普通单测写负载敏感硬阈值。
5. **真实 scheduler 是独立里程碑。** N9 的 fixed-id fake port 不能直接接 Host-generated id/CAS；N10 只补 handshake capture 错误等安全边界，不把 M4 生产接线伪装成已完成。

### N10.0 基线、任务书与红灯冻结

- **技术路线：** 保存既有未提交 N9 工作，记录 Node/PowerShell 基线；为 N10.1–N10.7 每项建立先因目标行为缺失而红的测试，再允许施工者改生产代码。版本号、CHANGELOG 和发布序号在实际施工时递增。
- **验收目标：** 新测试的失败原因可逐项映射到本计划；旧测试只有固化错误行为的断言被修改，其余兼容性和历史只读 fixture 保留。不得用删除测试、放宽断言或 skip 变绿。

### N10.1 插件证据协议与 live 证据真实性

- **技术路线：** 统一 plugin/core 新写证据为 tool-ab-v2 + candidate-content-v2，Commit preflight 接受当前协议且仍要求 v6 activation/outcome；v1/v5 只在显式 legacy fixture 中只读，绝不降级转换。liveRpc.ok=false 在写 attestation 前失败，保持零 pair。
- **验收目标：** plugin v2 能通过真实 Commit 前置校验；plugin 新写 v1 与 core 一样失败；liveRpc=false 返回失败且证据/响应文件均不创建。既有 foreign host、fresh validator 和 active/corrupt retention 测试不退化。
- **先行测试：** `test/ps/N10PluginEvidenceClosure.Tests.ps1`、`test/ps/ActivationEvidence.Next.Tests.ps1`。

### N10.2 Supervisor owner、lease、rollback 与 owned-host 恢复

- **技术路线：** 只有 sameWorker 且 workerPid==当前 PID 才能按同 owner 续跑；同 ID 不同 PID 仍做活进程检查，死亡接管才 fencing+1。profile lease 绑定 txn+workerPid+startTime，时间过期不能覆盖活 PID。生产 RollbackCore wrapper 传播 adapter 结果，adapter false/throw 时零 rename，事务成功才 ok=true。新 WebHostAdapter 按 profile/home 和进程身份采用并停止旧 owned host，foreign 永不 kill。
- **验收目标：** 活 owner 的 handler/adapter 零副作用；过期 lease 不授权并发；rollback 不再把成功报 `BASELINE_ROLLBACK_FAILED`；连续三个 adapter 模拟崩溃 Resume 后仅最后一个 owned host 存活。双 rename 前重读、quarantine=base、stale token 和 foreign-host 既有测试全部保留。
- **先行测试：** `test/ps/N10SupervisorSafety.Tests.ps1`、`test/ps/N10WebHostRecovery.Tests.ps1`。

### N10.3 Desktop 含自身全禁用

- **技术路线：** Prepare 不再跳过 `dsh-auto-upgrade`，删除 orchestratorStaysEnabled 的相反语义；恢复依赖已批准的包外 Resume、备份和 Preparation DTO。批次按稳定规则包含自身，不依赖“最后启用自身”来维持执行器生命。
- **验收目标：** disable 集合包含自身，平台 base 仍保留；全部 enable 项仍分批且自身不丢失。真实 Prepare DTO 直接喂 file-backed fake Resume 时，baseline enabled-set 为空、后续批次包含自身并成功恢复；普通测试不启动 Electron/安装器。
- **先行测试：** `test/ps/DesktopPrepare.Tests.ps1`、`test/ps/DesktopPreparationContract.Next.Tests.ps1`。

### N10.4 Scan 三态、来源选择与在线 deadline

- **技术路线：** updateAvailable 用 true/false/null 区分有更新/无更新/未检查或不适用；npm 记录真实 npm-latest/pickedTag，git/file 等来源记 selectionPolicy=source-baseline、pickedTag=null，不能伪装 npm 查询。无 update declaration 进入 pending/human-review，而不是伪装无更新。删除旧 `Get-NpmDistTags`，只保留 Registry 总预算适配器；HTTP 查询用毫秒取消而非向上取整秒。
- **验收目标：** 离线 npm 项为 null，已检查无更新为 false，git/file 不伪报 npm 结果，undeclared 进入 pending 且没有自动升级；1ms 查询不会被放大为 1 秒等待，fallback 仍受同一 deadline。显式 `0.2.2-rc.5` 满足当前 engines.dsh，不为一次实战扩默认 prerelease 通道。
- **先行测试：** `test/ps/Scan.Tests.ps1`、`test/ps/HostCompatibility.Tests.ps1`、`test/ps/N10RegistryDeadline.Tests.ps1`、`test/ps/Efficiency.Next.Tests.ps1`。

### N10.5 自更新握手边界补强（不等于 M4 接线）

- **技术路线：** 复用独立 pwsh、30s 和 1MiB capture；在解析 JSON/exit code 前检查 captureError。真实 Contract 的结构化非零错误保留 reasonCode，不一律改报 CHILD_FAILED；只有 exit0、单 JSON、版本/action/ok/capabilities 全匹配才 canSwitch=true。
- **验收目标：** 超限空白后附合法 JSON 仍失败；CONTRACT_VERSION_MISMATCH/CONTRACT_ACTION_INVALID 不错误归因；既有 mismatch/invalid/crash/timeout 不变。N10 不创建真实 schedule、不把 N+1 import 到 N、不宣称 Switch 自动化已接通。
- **先行测试：** `test/ps/SelfUpdateHandshake.Next.Tests.ps1`、`test/fixtures/fake-contract-child.ps1`。

### N10.6 物理删除退役 StagedActivation

- **技术路线：** 删除 Switch 参数、早退、旧 overlay helper、调用及 Postcheck 分支，把 runbook 的“下一版删除”落实为代码事实。同步更新 `skills/dsh-auto-upgrade-apply/SKILL.md` 的现行说明，历史 N9 记录保留。保留名字相近但现役的 `Invoke-AutoUpgradeLiveStagedActivation` 和默认 Supervisor 路径。
- **验收目标：** `-StagedActivation` 不再是接受的参数，旧 helper/分支无源码引用；默认 Core prepare→postcheck→Supervisor 与 evidence 硬门不变化，插件/Profile Switch 不经过 Core activation。
- **先行测试：** `test/ps/N10ArchitectureContract.Tests.ps1`、`test/ps/DefaultPathContract.Next.Tests.ps1`。

### N10.7 全量回归与发布候选

- **技术路线：** 依次跑 Node、PowerShell、plugin_check、npm pack、隔离 Web 安装/哈希和既有 WebSession 验收；保存新文件清单和 tarball hash。沿用 rollback 的 physicalMs/healthMs/totalMs 字段，AC-4 的冷/热各 20 次独立采样留在 N14，不在本轮伪报性能达标。
- **验收目标：** 标准测试全绿且无 skip；pack 包含全部新 runtime 文件；Web 实机仍遵守每版本 30 分钟开发预算；所有未完成实机项明确 not-run，不能写 PASS。本地 commit 可准备，push/tag 暂停等用户批准。

### N10.8 DSH 0.2.2-rc.5 / 第三方插件实战（用户触发）

- **技术路线：** 按 `docs/N10-PRODUCTION-EXERCISE.md` 执行。N10.7 全绿后，先只读 Online Scan；逐插件独立 candidate→Verify→Switch prepare/postcheck→Commit。Web Core 显式 `-Spec 0.2.2-rc.5`，必须 real boot→Supervisor→committed，`-NoBoot` 无效；取得 rc.5 候选后逐版阅读 rc.3→rc.4→rc.5 迁移指南。第三方插件逐台/逐项升级，失败独立回滚。
- **验收目标：** 每个 live 升级有 txn、live target、终端状态、journal 和当前安装版本证据；失败不会阻止其他独立项。Desktop 仅在 Web 通过后由用户另行批准并点击应用更新，包外 Resume 含自身全禁用；本轮不借实战开放全局 prerelease 自动升级。

### N10.9 rc.5 实战首轮修复（2026-11-29）

实战在 core 候选 boot 阶段中止：`dsh-effort-router` 的运行时契约白名单（只认到 rc.3）主动
Refusing to load，而本插件把 `did not activate` 只存成短语，报告里既没有插件名也没有原因；
安装器也没物化运行时脚本副本，缺了 `-IsolateBundles`；`failed` 事务还被当成活事务。

- **技术路线：** ① `AutoUpgrade.Gates` 解析宿主激活诊断 → `failingEntries`/`refusalClass`/
  `activationDiagnostics`/`reasonCode`；② `AutoUpgrade.Isolation` 判定可归因失败并生成
  优先级 `nextActions`，Core Verify 默认自动回退一次 bundle 隔离（`-NoAutoIsolate` 关闭）；
  ③ `Install-AutoUpgradeRuntime.ps1` 物化 + `.scripts-version` 标记，陈旧副本
  `DEPLOYED_SCRIPTS_STALE` 硬拒，Scan 报 `deployment-scripts-stale`；④ `failed` 退出 active
  计算，改报 `failed-transaction-unconverged` 与三条收敛选项。失败族补 F14，README 与两个
  skill 补“先物化运行时副本”“停宿主是提升前置”“点名拒载=隔离并继续”。
- **验收目标：** `BootAttribution.Next`(32)、`BootIsolation.Next`(37)、
  `DeploymentRuntime.Next`(44)、`FailedTerminal.Next`(13) 全绿且改动前为红；Gates 87、
  HostCompatibility 230 不回归；全量 `Run-All` 与 Node 不减少分母。仍未做：把“停宿主→提升→
  起宿主”移进分离 Supervisor（N11）、插件自举生产接线（N11）。

### N10.11 自举链闭环：同事务续验、稳定安装图、无窗口重启（2026-11-29）

第三轮实机（dsh-excel-chat 0.43.0→0.45.0）跑通，但暴露三处插件缺陷与一处重启方式错误：

1. **同事务续验**：`Resolve-AutoUpgradeSupersededRehearsal`（`AutoUpgrade.Transaction.psm1`）
   在 `-SkipInstall -CandidatePath` 且同一 profile/plugin/spec、候选字节与 rehearsed 记录一致时，
   把旧记录以 `superseded` 终止；字节或规格不符则不动，生命周期守卫照旧拒绝。
2. **稳定安装图**：`Get-ProfileInstallGraphFingerprint`（`install-graph-v1`）取代 sceneA 的
   profile 全字节哈希；ToolProbe plan/test 与 Verify 的 sceneA 绑定同一算法。
3. **shim 解析**：plan 生成器与 host probe 统一走 `Resolve-AutoUpgradeExecutableShim`，
   默认 `dsh` 不再直启 `.ps1`。
4. **无窗口重启**：`Start-AutoUpgradeWebHost.ps1` 用 `CreateProcessW` +
   `DETACHED_PROCESS|CREATE_NO_WINDOW`、不继承句柄，`.cmd` 包装器内层 pwsh 自行重定向日志；
   关闭终端窗口不会再连带杀死宿主。

验收：`TransactionSupersede.Next`(12)、`WebHostStart.Next`(15)、`ToolProbeStability.Next`(13)
全绿；ToolProbe 86 / ToolProbePlan.Next / HostToolProbe 17 / BootIsolation.Next 37 /
N10ArchitectureContract 18 不回归；全量套件数 97→99，Node 38/38。

### N10.20 停用清单要看见平台预设的服务依赖（2026-12-01，rc.5 Desktop 实战第九轮）

实测：准备清单把 `bili-compaction-gate` 停用后，重启时 `plugin_manager` 对四个内置预设都报
`pending (waiting for service: biliBasicCompactionPolicy)`，新会话一个都建不出来——而续测恰恰需要新会话；
模型手工回退并把 `bili-native`/`bili-compaction-gate` 写进 `preparation.keptEnabled`（此前代码里没有这个字段）。

技术路线：

1. **静态发现依赖**：新增 `AutoUpgrade.ServiceDependency`。demands 来自 profile 与各 bundle 的
   `dsh.bundle.patch.yml`/`cordis.patch.yml` 的 `- id:` + `inject:` 行（只统计 `^preset-` 行，记来源）；
   providers 在 bundle 自身文件里找 `provide(...)`，支持字面量与 `var NAME="..."` 别名绑定两种写法；
   只 inject 不 provide 的消费者不算提供方。
2. **停用集计算**：`Resolve-AutoUpgradeStagedDisableSet` 把“提供服务且被预设注入”的 bundle 移出停用集合，
   产出 `keptEnabled[{name,reason,services,rows}]`；该提供方未被预演证明可用时抛
   `PRESET_SERVICE_DEPENDENCY_CONFLICT`（停用锁死预设、保留炸首启，拒绝出清单而不是猜）。
3. **接线**：preparation 用该函数生成 `disable[]` 与 `keptEnabled[]`，并在 `DESKTOP-UPGRADE-READY.md` 里
   用自然语言说明为什么某些插件不在停用清单；rehearsal 在出 `desktop-roster-plan` 时就把这类 bundle 的
   decision 改成 `keep` 并记录 `stagedDisableBundles`，冲突则提前 attention。
4. **覆盖不到的条目显式上报**：`uncoveredEntries` 列出 profile patch `insert` 进来、bundle 边界管不到的
   第三方条目（`ocr`、`mcp-*`），把“首启零第三方”从假设变成测量。
5. **adapter 缺口改口径**：不提供 Electron adapter；`DesktopResume.ps1 -ListAdapterContract` 打印所需 8 个
   scriptblock 契约与 `plugin_manager` 手工路径，文档把它写成受支持路径而不是“缺件”。

验收：`test/ps/DesktopPresetDependency.Next.Tests.ps1`（25 断言，改动前红 14 条；含别名 provide、
消费者不误判、冲突拒绝、三个脚本接线）→ 全绿；`DesktopPrepare`、`DesktopPreparationContract.Next`(17)、
`DesktopRehearse`、`DesktopResume.Next`(111)、`ReleaseDiscipline`(93) 不回归。
### N10.19 core 提升的最后一公里：postcheck、commit 与宿主归属（2026-11-30，rc.5 Web 本体实战第八轮）

**实测链路**：`core-20261130212810-4307b3` 在真实 Web profile 上完成 Verify（dump+boot+隔离），
随后 promote 重命名成功，但三处门依次误报：Switch 的 postcheck 要工具矩阵、Supervisor 的
live 激活被自己刚启动的宿主判成并发外来宿主、Commit preflight 又问 core 要 `tool-ab-v2`。
结果生产已经跑在 rc.5 上，事务却停在 promoted，直到三处都修掉才提交。

**技术路线**：
1. postcheck 按目标取证据：新增 `Test-AutoUpgradePostcheckMatrixRequired -Record`（core 返回
   `$false`），Switch 只在需要时才解析矩阵，否则 `$toolProbe = $null`；Evidence 的
   `$requiresV2` 对 core 放开 v1。
2. 提交按目标取套件：`Get-AutoUpgradeCommitPreflight` 只在非 core 时计算
   `$requiredSuite`；core 的证据是 boot suite + live activation，不再要求插件矩阵。
3. 自启宿主登记：新增 `Register-WebHostAdapterStartedHost`，`Start-AutoUpgradeWebHost.ps1`
   启动成功后把真实 node 宿主登记进 owned-hosts registry，Supervisor 的并发检测不再把
   自己启动的宿主判成外来。
4. 语义补注：bundle 被隔离或显式禁用时，`CommitEnabledSet` 会把它记进 `failedBundles`，
   终态显示 `committed-degraded` 属于预期（隔离的就是不启用），不是提交失败。

**验收**：`CoreVerification.Next` 30 断言（先红后绿，覆盖三处守卫）、`WebHostStart.Next`
20、`WebHostAdapter` 6、`WebHostLifecycle` 42、`N10WebHostRecovery` 22 全绿；真实 Web profile
事务 `phase=committed`、`dsh --version` = `0.2.2-rc.5`、宿主在 3080 上以 rc.5 运行。
### N10.18 core 证据最终化：同一道门收口到一处（2026-11-30，rc.5 Web 本体实战第八轮）

**实测阻断**：agent.15 的 core Verify 已能通过 dump、真实 boot、5 个 impact profile 与
F14 自动隔离，`phase=verified`、`readyToPromote=true`，随后在 `Update-AutoUpgradeVerificationEvidence`
处 abort：`verification report has no pre-change tool A/B matrix (tool-ab-v1)`。core 的
`report.toolProbe` 必然为 null，而该函数只在 Verify 的“降级为 rehearsed”分支被豁免过一次。

**技术路线**：
1. 判定收口：`Get-AutoUpgradeToolAbCommitProblems` 识别 `targetKind='core'`/`target.kind='core'`
   且报告**没有矩阵**时返回空问题，覆盖 finalize、Switch preflight 与 self-promotion，不再
   逐处开豁免；矩阵一旦存在仍按原规则校验（core 允许 v1，错绑候选仍拒绝），避免把“缺矩阵”
   的豁免误扩成“坏矩阵也放行”。
2. 显式传参：Verify 的 finalize 调用补 `-DeferToolMatrix:$isCore`，让调用点自身也表达意图。
3. 回归保护：`CoreVerification.Next` 增加“core 无矩阵可提交 / plugin 仍必须矩阵 / finalize
   传参存在”三条；`CoreIdentityClosure` 的两条旧契约改为“缺矩阵的 core 可提升且保留
   quarantine / 错绑候选的矩阵仍在 Promote 前被拒 / boot-only v4 仍不能 Commit”。

**验收**：`CoreVerification.Next` 23 断言先红后绿、`CoreIdentityClosure` 27 断言；`Transaction`、
`CommitReadiness`、`ToolEvidence`、`M1EvidenceClosure`、`HostIdentity`、`SelfPromote.Next`
不回归；全量套件数 107→107。
### N10.17 注册状态：安装不等于加载（2026-11-30，rc.5 Web 本体实战第七轮）

**实测阻断**：升级会话在中途发现 `dsh-auto-upgrade` 仍是 web profile 的依赖，但
`dsh.profile.bundles` 里已经没有它。宿主不加载该 bundle，技能注册器不运行，会话只能从
磁盘读 `SKILL.md`；事务执行到一半才暴露“未注册”。Scan 当时没有任何相关待办项。

**技术路线**：
1. 状态先行：`Get-AutoUpgradeRegistrationState -DshHome` 逐 profile 给出
   `declared`/`installed`/`bundled`/`version`，并汇总 `unregistered`；部署状态附带
   `unregisteredProfiles`，但 `driftReason` 仍只描述脚本副本，`-Check` 语义不变。
2. 报告可行动：Scan 对每个未注册 profile 生成 `registration-not-registered` 待办，
   第一个选项直接给出修复命令。
3. 修复只追加：`Repair-AutoUpgradeRegistration.ps1` 备份后追加 bundle 项，保留其余字段；
   对未安装的 profile 拒绝写入；`-DryRun` 只报告；幂等。
4. runbook 改口：更新改用 `add` 新版本，不要再 `remove`+`add`；Scan 报注册缺失时先修复，
   并用 `--dump-config` 确认宿主真的加载了本插件。

**验收**：`RegistrationRepair.Next` 26 断言先红后绿；`Scan` 94、`DeploymentRuntime.Next` 50、
`ReleaseDiscipline` 93、`N10ArchitectureContract` 18 不回归；全量套件数 106→107。
### N10.16 core 证据路线：boot 即证据，矩阵只约束插件（2026-11-30，rc.5 Web 本体实战第二轮）

**实测阻断**：core 事务 `core-20261130031037-938040` 的 dump 与真实 boot 都通过（HTTP 200 + marker，
隔离探针跑了 11 次），却因“缺工具 A/B 矩阵”被判 `rehearsed`、`readyToPromote=false`；
`-SkipInstall` 重验被 `TOOL_PROBE_REQUIRED` 拒绝。唯一可用的 plan 生成器又把 core 的
`packageRoot` 当 profile 推导，sceneA 的 `dshHome` 落到 npm `node_modules`、`profilePath` 指向包目录，
两个宿主场景都起不来，`-Check` 却报 `plan-current`。生产未动，但 `state.json` 卡在 ACTIVE。

**技术路线**
1. `Invoke-AutoUpgradeVerify.ps1`：`$requiresToolProbe` 与“无矩阵即 rehearsed”两条判断排除 core
   （注释标记 `CORE_EVIDENCE_IS_BOOT`），core 的证据固定为 dump + boot（含拒绝新 core 时的隔离 overlay）。
2. `AutoUpgrade.ToolProbe.psm1`：`New-AutoUpgradeToolProbePlan` 见 `target.kind='core'` 即报
   “core 没有工具 A/B 矩阵，证据是真实 boot”；`Test-AutoUpgradeToolProbePlan` 对 core 记录返回同一问题，
   不再把包目录当 profile。
3. plan 的 `sceneA`/`sceneB` 显式带 `profile`；`Invoke-AutoUpgradeHostProbeScene` 新增 `-ProfileName`
   （回退目录名），`Invoke-AutoUpgradeHostToolProbe.ps1` 传递该字段。
4. `Resolve-AutoUpgradeSupersededRehearsal` 支持 `-TargetKind core`：同 profile、同 core 版本
   （候选 `package.json.version` 等于 `-Spec`）的旧 rehearsed 事务标为 `aborted`/`superseded`，
   避免上一轮 rehearsal 用 `transaction-active` 挡住下一轮。
5. `AUTO-UPGRADE-START-HERE.md` 的摘要分三档（`-NoBoot` / 缺矩阵仅 plugin / 其他），不再误写“未启动宿主”。

**验收**：`CoreVerification.Next`(19) 改动前红（11 失败）/改动后绿；`HostCompatibility`(235)、
`ToolProbe`(86)、`ToolProbePlan.Next`(47)、`Transaction`(100)、`TransactionSupersede.Next`(12) 不回归；
全量套件数不减少。

### N10.15 Gate 报告单源化（2026-11-30，rc.5 Web 本体实战）

**实测阻断**：Web 本体 rc.5 实战在影响面 gate 处崩掉——`Invoke-AutoUpgradeVerify.ps1:722` 给
“无 dsh-web-app 的 profile”手写了 boot 对象，缺 `failingEntries`；`ConvertTo-GateEvidence` 在
严格模式下读该属性即抛错。触发 profile：`headless`、`headlessaccept`。

**技术路线**
1. `AutoUpgrade.Gates.psm1` 新增 `New-AutoUpgradeGateReport -Gate -Status -Ok -Reason`（在
   `New-GateReport` 之上），所有“没真正跑过”的 gate 都从这里来。
2. `ConvertTo-GateEvidence` 入口调用 `Complete-AutoUpgradeGateReport`：以工厂形状为底、以调用方
   现有值为准补全，严格模式下不再因缺字段抛错；`note` 回退链加 `reason`。
3. `Invoke-AutoUpgradeVerify.ps1` 两处手写 boot 字面量（影响面 gate、报告 `gates.boot`）全部改为
   工厂 + `ConvertTo-GateEvidence`。

**验收**：`GateReportShape.Next`(20) 改动前红/改动后绿；`Gates`(87)、`HostCompatibility`(235)、
`BootAttribution.Next`(32)、`ToolProbePlan.Next`(47)、`DeploymentRuntime.Next`(50) 不回归；
全量套件数不减少。
### N10.14 Agent 面向的自举提升入口（2026-11-29）

- 现象：第五轮实战（genui 0.17.0）成功，但链末的“停宿主 → Switch → Commit → 重启”是模型自己写
  的 `promote.ps1`，它按端口 PID 直接杀进程。能用，但不是受支持的路径，也无法保证只杀自己的宿主。
- 借鉴：`RestartDSH.bat` + `DSH-Hidden-Launcher.vbs` 长期可靠，因为它固定 shim、把宿主输出重定向到
  日志、等播报 URL，并且**先判定端口监听者是不是 DSH Web 宿主**（`bin.js`、非 `dsh-desktop-host`）。
- 路线：
  1. `AutoUpgrade.SelfPromote.psm1`：`Start-AutoUpgradeDetachedProcess`（隐藏启动唯一实现）、
     `Get-AutoUpgradePortOwner`（none/running/foreign，含 profile 匹配）、记录读取与预检；
  2. `Start-AutoUpgradeSelfPromote.ps1`：预检 → 脱离 worker → 停宿主 → postcheck → commit → 静默重启，
     结果 JSON + 日志 + 退出码；外来端口占用直接拒绝（exit 3）；
  3. `Start-AutoUpgradeWebHost.ps1` 改用共享启动器，删除重复 P/Invoke；
  4. `Verify` 在 `verified` 时把 `promote-verified-transaction` 列为 `nextActions` 首条。
- 验收：`SelfPromote.Next`(39) 改动前红（模块缺失）改动后绿；`WebHostStart.Next`(19)、
  `WebHostCommand.Next`(6)、`WebHostAdapter`(6)、`ToolProbePlan.Next`(47) 不回归；全量 103→105、
  Node 38/38。
### N10.13 重启窗口不可见（2026-11-29）

- 第五轮实战（genui 0.16.0 → 0.17.0 成功）之后仍出现一个可见 `cmd.exe`：启动器此前用
  `DETACHED_PROCESS | CREATE_NO_WINDOW`，而脱离控制台的进程树里子 `pwsh` 会**自己分配新控制台**，
  于是出现可见窗口；关闭它还会用 CTRL_CLOSE 带走宿主。
- 修法：启动器只用 `CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP`，让 `cmd -> pwsh -> dsh`
  共享一个隐藏控制台；`WebHostStart.Next` 增加 `MainWindowHandle = 0` 的运行时断言。
- 验收：`WebHostStart.Next`(18) 改动前后恒绿且新增窗口断言；全量套件数维持在 103；Node 38/38。
### N10.12 模块自足、执行默认值与测试台账隔离（2026-11-29）

第四轮实机（genui 0.16.0→0.17.0）在 tool A/B 链第一步就失败，且模型把“是否授权自举升级”又抛回给用户：
两个都是插件自身的默认值问题，不是模型判断问题。

1. **模块自足**：`AutoUpgrade.HostToolProbe.psm1` 只导入兄弟模块 `AutoUpgrade.ToolProbe.psm1`，
   兄弟对 Core 的导入不传播到本模块作用域，`Resolve-AutoUpgradeHostProbeExecutable` 解析 shim 时
   报“术语 `Resolve-AutoUpgradeExecutableShim` 不会被识别”。改为本模块自己导入 Core，并用
   `HostToolProbeCleanImport.Next` 在干净 pwsh 里只导入这一个模块来锁定。
2. **执行默认值**：两个 skill 增加“默认执行契约”——用户要求升级即默认当前会话内自举跑完整条链，
   不把“是否执行升级/是否授权自举”当待决问题；唯一需要先告知的是“即将停宿主并重启、可能打断其他会话”。
3. **宿主启动不再走 ShellExecute**：`Get-Command dsh` 在本机先解析到 `dsh.ps1`；把它交给
   `Start-Process` 会走 ShellExecute，在没有 .ps1 关联时弹出 Windows“选择应用”窗口（测试时多次
   打扰用户）。`AutoUpgrade.WebHostAdapter.psm1` 新增 `Resolve-AutoUpgradeWebHostCommand`，
   `StartHost` 先归一到同目录 `.cmd/.exe`，与 Gates / host probe 保持一致。
4. **测试台账隔离**：`Move-AutoUpgradeLedger.ps1` 把 `reports/tx/shadow/candidates/journal` 与根目录
   链式脚本、PROMOTE 文档移入 `<home>/auto-upgrade-archive/<stamp>/`，保留 `policy.yml`、`state.json`、
   `locks/`、`scripts/`、`.scripts-version`；有可续事务时拒绝（exit 3），`-WhatIf` 不动盘。

验收：`HostToolProbeCleanImport.Next`(3)、`LedgerArchive.Next`(27)、`WebHostCommand.Next`(6) 改动前红/改动后绿；
HostToolProbe 17 / ToolProbe 86 / ToolProbePlan.Next / WebHostStart.Next 15 不回归；
全量套件数 99→102，Node 38/38。

### N10.10 tool A/B 矩阵的官方生成路径（2026-11-29）

第二次实战把 `dsh-excel-chat 0.43.0 → 0.45.0` 推到 `rehearsed` 后停住：`tool-ab-v2` 是硬闸门，
但没有任何受支持的路径生成矩阵；报告只给 `-ToolProbePath` 占位符。闸门本身是对的（AC-5 要求
真实宿主内 A/B），缺的是“从一条已验证事务走到矩阵”的正式链路与面向操作者的余下步骤。

- **技术路线：** ① `AutoUpgrade.ToolProbe.New-AutoUpgradeToolProbePlan` 从记录推导
  sceneA=live（当前内容指纹）与 sceneB=冻结候选（`shadow/<txn>/home`、记录指纹），identity
  互异；候选字节已变则拒绝并提示重验；② `Test-AutoUpgradeToolProbePlan` 复算全部绑定，
  返回问题列表；③ 新 CLI `New-AutoUpgradeToolProbePlan.ps1` 写 plan 并支持 `-Check`
  （0=current、3=stale）；④ `Get-AutoUpgradeToolProbeNextActions` 把“生成 plan→双宿主 probe→
  `-SkipInstall -ToolProbePath` 重验→（宿主占用时）停宿主再提升”按优先级写进 Verify 的
  `nextActions`；⑤ 新增参考 `tool-ab-matrix.md`，并把旧 `ATTENTION` 说明为 housekeeping
  （用 `Restore-AutoUpgrade.ps1` 关闭被取代的 rehearsed 事务，而非升级阻断）。
- **验收目标：** `ToolProbePlan.Next`(43) 全绿且改动前为红；`ToolProbe` 86、
  `BootIsolation.Next` 37、`N10ArchitectureContract` 18、`Scan` 94 不回归；实机对真实
  `web-20261129043240-711d98` 生成 plan 成功（sceneA `bd43cdcc…`、sceneB `a6c95be1…`）。
  仍未做：把“停宿主→提升→起宿主”移进分离 Supervisor（N11）、插件自举生产接线（N11）、
  矩阵的自动采集（当前仍要求操作者提供 probes 清单）。

## N10 之后的路线（先讨论技术方案，再各自测试先行）

| 顺序 | 内容 | 建议与决断点 |
|---|---|---|
| N11 | M4 Switch 硬门与真实 scheduler adapter | 在首次 rename 前从 candidateProfile 内调 N+1 Contract/Automation；任一失败零 SWITCHING、零 rename。先修 Host-generated id 与 stable logical key 分离、expectedUpdatedAt CAS、manualCommand 可重放，再接 loopback `/api/schedule/*`。真实 canary 需自然到期、重启持久性、CAS 清理和零误伤，不能用 `run` 代替。 |
| N12 | Web 插件渐进激活 | 当前普通 Web 插件只有 Switch→Postcheck→Commit，core 的 Supervisor 和 Desktop Resume 不能冒充其回滚证据。若需求者要求第三方插件也有 baseline→≤5→final，应单立路线，不复制 core-only 代码。 |
| N13 | capability / provenance / bounded approval | 按竞品裁决分别定义 schema、来源语义和时效；不能用“扫描无结果”表示安全，也不能把 approval 变成可无限重放的 token。 |
| N14 | InstallNew 实战前收口与 AC-4 性能 | Confirm 前把 PolicyPath/InstallTimeoutMs/Boot/Probe 原样传 Verify；冷/热各 20 次覆盖 passed/failed/unknown/not-run 和超时，数据后再决定是否优化。 |

**当前建议：** N10 完成后即可由用户触发 Web 第三方插件和 Core rc.5 实战；涉及本插件自更新的实战必须等 N11，因为生产 handshake/automation 尚未接线。该取舍不需要推翻需求，只是把“能升级其他目标”和“能安全自更新”分开验收。

## N9 历史施工状态（2026-11-17）

以下记录已交付，保留为历史基线；当前未完事项以顶部 N10 为准。

### 1. 审查结论与技术路线

### 1.1 需求对齐

- **M1 主链已交付，N9.1 已闭合恢复边界。** rollback 第二次 rename 前重读 quarantine，普通 Restore 用 `PERSISTENCE_FAILED` 保留基础设施失败语义；证据 writer/validator 已接受并校验 committed-degraded。
- **M2 默认完成链已切换到 Supervisor。** 公开 runbook 的 Core 路径固定为 Switch prepare/postcheck → `Supervisor -Kind live -Start -Confirm`；旧 `-StagedActivation` 返回迁移错误，下一受控版本再删除。真实生产切换仍需人工执行。
- **M3 Desktop Preparation DTO 已闭环。** Prepare 输出 backup.path/preparedBackupHash、schema v2、source/expected identity 与真实 terminal；Resume 接受 committed/committed-degraded 并校验审批身份。真实 Electron 完整事务未执行。
- **M4 核心契约已交付，生产接线未完成。** N→N+1 handshake、全量 policy.yml、automation bootstrap/窗口幂等与失败清理已实现；目前由模块和薄入口提供，尚未嵌入 Switch/Supervisor 的切换流程。
- **M5 显式新装已交付。** Verify 的 `-AddBundle` 仍是唯一 candidate 安装底座；InstallNew 只接受用户明确的精确包名，歧义或策略不允许即停。

### 1.2 需要截弯取直的地方

1. **Switch/Supervisor 双语义 → 单一默认 live-activation 路径。** 旧 staged overlay 不再作为第二套生产路线；先给迁移错误，再按发布节奏删除。
2. **Supervisor lease/CAS 当互斥 → owner identity + fencing + idempotency。** 存活 owner 排除第二 worker；死 owner 通过持久 intent 和幂等 adapter 恢复，不宣称跨进程崩溃的数学 exactly-once。
3. **Desktop Prepare/Resume 布尔拼接 → 版本化 Preparation DTO。** 准备产物、备份证明、期望 identity 和恢复责任由同一对象承载。
4. **配置 tail 当完整配置 → 有界完整结构化流。** 诊断 tail 与门输入分离；超出明确总预算必须 fail closed，不能简单放大 tail 常数。
5. **串行 registry 请求 → 有总 deadline 的适配器。** 先解决 N×registry×timeout 的无界等待；有界并发待测量后决定。
6. **重复安装路线 → 复用 Verify。** M5 只产生经过确认的 Verify 参数，安装仍只发生在 candidate。

### 1.3 明确保留的安全设计

不得为了“消重”删除 promote 第二次 rename 前重读、live enabled-set 原子提交、foreign host/PID 检查、写后 fresh validator、retention 对 active/corrupt 的跳过、candidate 隔离、external-state watch 或 JobObject 清理。不得用 UI、service hook 或 engine hook 绕过既定边界。

## 2. 任务、技术路线与验收目标

### N9.0 基线、事实源与先行测试

- **技术路线：** 保存 Node/PowerShell 基线；将 ROADMAP、技术设计、默认 runbook 和发布契约统一到 N9。新增测试必须先因缺少目标行为而红，不能用修改断言来迁就旧缺陷。
- **验收目标：** 计划中的每项施工任务均有独立测试文件；文档不再把已交付 N8 功能写成待办，也不把 M4/M5 伪写为已交付；真实 Electron、真实 scheduler 和真实生产升级均非默认测试。
- **先行测试：** `test/ps/ReleaseDiscipline.Tests.ps1`、`test/contract.test.mjs`。

### N9.1 事务恢复、终态证据与失败归因

- **技术路线：** rollback 在 live→discarded 后、quarantine→live 前重新读取；quarantine 必须等于 record 的 base manifest/ownership，discarded 只作为候选现场证据，不把已移动 live 树的 runtime-only 写入与冻结 candidate 比较。为 Restore 失败建立稳定 `reasonCode`，区分领域拒绝和意外持久化 I/O；证据 writer 接受真实 committed/committed-degraded，validator 校验 failedBundles 与终态一致；baseline 恢复返回 `ok=false` 时不得写成 rolled-back。
- **验收目标：** foreign quarantine 在第二次 rename 前被拒绝且现场可恢复；注入 Save-Record I/O 返回 exit 1 + `PERSISTENCE_FAILED`；degraded 证据可写入并通过真实 validator，committed+非空 failedBundles 被拒绝；RollbackCore 失败进入 rollback-failed/attention 并保留错误。
- **先行测试：** `test/ps/TransactionRecovery.Next.Tests.ps1`、`test/ps/ActivationEvidence.Next.Tests.ps1`、`test/ps/LiveActivationRollback.Next.Tests.ps1`、`test/ps/AdapterRollbackFailure.Next.Tests.ps1`。

### N9.2 Supervisor owner、fencing 与幂等恢复

- **技术路线：** job.json 增加 owner PID、process start time、worker identity 与单调 fencingToken；只有确认旧 owner 已死才允许接管；所有外部副作用经过统一的 fenced action，并以事务/阶段/动作生成稳定 idempotencyKey；checkpoint 先持久化 intent，再调用幂等 adapter。幂等 receipt 由 adapter 实现，Supervisor 不虚构跨进程 exactly-once。
- **验收目标：** 即使 lease 数字过期，存活 A 仍排除 B，B 的 handler 和 adapter 均为零副作用；stale token 在 action 前拒绝；杀死已完成首次 fake action 的 A 后，B 用相同 key 恢复，外部效果仍只有一次；文档只承诺可证明的幂等恢复。
- **先行测试：** `test/ps/SupervisorOwnership.Next.Tests.ps1`。

### N9.3 进程创建、daemon 身份与配置完整流

- **技术路线：** Windows 以 suspended create 启动，创建即 AssignProcessToJobObject，再 resume，并输出可验证的顺序元数据；daemon 实例绑定 PID+startTime+executable，每个必需 bundle 至少一个健康实例；配置捕获区分完整结构化 stdout 与有界诊断 tail，完整流使用 StringBuilder/stream 和明确字符/字节预算，溢出给稳定错误。
- **验收目标：** 立即派生子进程的父进程仍满足 assign-before-resume，子进程属于指定 Job；超过 262144 字符的合法配置首尾依赖均保留，超预算抛 `CONFIG_CAPTURE_TRUNCATED`；PID 重用/启动时间不符给 `DAEMON_IDENTITY_MISMATCH`，任一必需 daemon 缺失使整体失败。
- **先行测试：** `test/ps/Gates.Next.Tests.ps1`、`test/ps/Sandbox.Next.Tests.ps1`。

### N9.4 M2 默认 live-activation 路径收口

- **技术路线：** 默认 runbook 明确 Switch prepare/postcheck 后进入 `Supervisor -Kind live -Start -Confirm`，由 baseline→batch→final→live evidence→Commit 完成；普通 Core 仍要求人工 approve；旧 `-StagedActivation` 在 N9 先变成带迁移命令的错误，下一受控版本再物理删除，不允许静默走无 evidence 的 overlay。
- **验收目标：** 默认技能不再引导 `Switch -Commit` 或旧 staged flag；全部禁用/最多 5 个一批由默认完成链执行；协议能力声明使用现行 live-activation-v1，不虚构 tool-ab-v2；既有 Switch prepare 与 evidence 硬门保持。
- **先行测试：** `test/ps/DefaultPathContract.Next.Tests.ps1`，并回归既有 LiveActivation/CommitReadiness/ProfileActivation 测试。

### N9.5 M3 Desktop Preparation DTO 与恢复一致性

- **技术路线：** 引入版本化 preparation DTO，Prepare 写入 backup.path、preparedBackupHash、source/expected identity、terminal 和 preparationApproval；Resume 只消费该 DTO，接受 committed 与 committed-degraded；准备造成的 identity 变化必须精确匹配用户批准的 expectedLiveIdentity，其他漂移仍拒绝；baseline 恢复失败不得返回成功。Desktop 自身不豁免全禁用，仍由包外 Resume 与备份证明承担恢复。
- **验收目标：** 真实 Prepare 输出不经测试补字段即可直接交给 Resume；degraded 与 committed 走同一契约；只有带 approvedBy/approvedAt/expectedLiveIdentity 的准备变更可通过，任意漂移失败；包含 Desktop 自身的全禁用基线必须真实执行；全程 file-backed fake adapter，无真实 Electron 或安装器。
- **先行测试：** `test/ps/DesktopPreparationContract.Next.Tests.ps1`，并回归 DesktopSafety/DesktopResume.Next。

### N9.6 单一 policy.yml、策略草案与人工确认

- **技术路线：** 扩展 Core 配置 parser，纳入 schedule/mode/scope/budget/retention/pins/excludes，缺省值与需求一致；core 永远 approve，newInstall 永远 explicit；拒绝非法 cron/timezone、零/负预算和未知字段；新增纯函数 PolicyDraft，只比较 CurrentText/ProposedText，输出 diff 和待确认配置，不直接写文件。
- **验收目标：** 缺省为每日 18:05 轻扫描、每周一 03:05 深扫、Asia/Shanghai、dedicated；core:auto 与 newInstall:auto fail closed；合法草案 requiresConfirmation=true 且 policy.yml 未被触碰；自然语言只由模型生成草案，用户确认后才落盘，不新增第二配置源或自然语言 parser 服务。
- **先行测试：** `test/ps/PolicySchema.Next.Tests.ps1`、`test/ps/PolicyDraft.Next.Tests.ps1`。

### N9.7 M4 自更新 handshake 与 automation bootstrap

- **技术路线：** 新增独立 Contract 入口，显式解析 `--contract-version 1 --action handshake`，输出单 JSON、能力和结构化参数错误；N 只以有超时/输出上限的子进程调用 N+1，不导入其业务模块；新增 Automation 模块与薄入口，通过注入 Scheduler port 计划 light/deep 两任务，以 state.json 保存 policySnapshot、owned task identity 和 windowAnchors；默认只 DryRun，Confirm 才写。
- **验收目标：** mismatch/invalid/crash/timeout 分别稳定归因且 canSwitch=false；首建两个 `new_once` 任务，重复 bootstrap 不重复，窗口按 windowKey+kind 幂等；scheduler 或 state 持久化失败给 `AUTOMATION_REBUILD_FAILED`、canSwitch=false、人工命令，并清理本次已创建任务；测试绝不创建真实计划任务。
- **交付边界：** 本轮交付的是 Contract/SelfUpdate/Automation 模块与薄入口；“Switch 前硬门/切换后 attention”尚未嵌入 Switch/Supervisor 生产调用链。真实 scheduler 未运行，因此 M4 只能报告为核心契约已交付、生产接线未完成。
- **先行测试：** `test/ps/SelfUpdateHandshake.Next.Tests.ps1`、`test/ps/AutomationBootstrap.Next.Tests.ps1`、`test/fixtures/fake-contract-child.ps1`。

### N9.8 M5 显式新装，复用 candidate 管线

- **技术路线：** InstallNew 只把用户明确给出的精确包名/版本转换为 Verify Plugin+Spec+AddBundle 参数；无明确包名、多个候选或策略非 explicit 即停；薄入口只调用既有 Verify，不直接运行 npm/pnpm，不修改 live。
- **验收目标：** `@scope/demo@1.2.3` 形成确定计划且 changed=false；缺名给 `INSTALL_EXPLICIT_NAME_REQUIRED`，歧义给 `INSTALL_NAME_AMBIGUOUS`，禁用给 `INSTALL_POLICY_DISABLED`；后续仍走同一 candidate install、boot、probe、证据和人工 Switch。
- **先行测试：** `test/ps/InstallNew.Next.Tests.ps1`、`test/contract.test.mjs`。

### N9.9 Scan 总在线预算、发布清单与交付

- **技术路线：** 抽取 Registry 适配器，注入 querier/clock，以单调 deadline 限制全扫描；每请求只使用剩余预算，保留 npmjs→npmmirror、稳定输入顺序、去重缓存和 registry-unavailable；将 Contract/Automation/InstallNew 三个入口及 Registry/Policy/SelfUpdate/Automation/InstallNew 五个模块加入 REQUIRED_SCRIPT_FILES。
- **验收目标：** 逻辑时钟下预算耗尽后不再发起后续 I/O，未查询项明确 `REGISTRY_BUDGET_EXHAUSTED`，重复包只查一次；npm pack 包含八个新文件，审查后的 entryCount=53；Node、全部 PowerShell、plugin_check、pack dry-run 和获批的 Web 影子验收通过后才可请求推送。
- **先行测试：** `test/ps/ScanOnlineBudget.Next.Tests.ps1`、`test/contract.test.mjs`、既有部署/回滚测试。

## 3. 本阶段不做与后续候选

- 不做 UI，不注册 service/engine hook，不自动更新 Electron 安装器，不默认运行真实 Desktop/scheduler。
- 不把 self 当作 Core；self 指本插件，Core 仍 approve。
- 不在没有测量时重写 Core/Transaction/Evidence 大文件，不为缩短文件而合并安全门。
- 后续测量候选：同次评估内 evidence/hash 复用、CLI OutputPath 的重复 JSON 序列化、retention parser 复用、registry 有界并发、直接 reparse fixture、固定路径部署 rename 窗口。它们不属于 N9 承诺范围，须另行测量、列测试再施工。

## 4. 实施顺序与完成定义

1. N9.0 → N9.1/N9.2/N9.3：先阻止错误提交、双 owner 和进程树逃逸。
2. N9.4/N9.5：统一 Web 默认路径与 Desktop DTO，不再叠加兼容补丁。
3. N9.6 → N9.7/N9.8：在单一 policy 上实现 M4/M5。
4. N9.9：预算、打包、全回归和获批实机验收。

每个任务按“红灯证据 → 最小生产实现 → 聚焦绿 → 全量回归 → 文档/证据更新”完成。不得为通过测试删除故障注入、放宽安全断言或把缺失功能测试改成静态存在性检查。最终报告须列出仍需人工决定的事项、未做的真实验收和回滚位置。

**当前实施结果：** N9.0–N9.9 均已施工。恢复/进程/证据三条安全边界已闭合；M2 默认 runbook、M3 DTO 已收口；M4 的契约层、M5 的显式新装、Scan 总预算已交付。M4 生产接线、真实 Desktop、真实 scheduler 和真实生产升级仍明确未做，不属于本轮已完成项。

## 5. 已批准的需求决断

以下四项已由项目需求者于 2026-11-17 明确批准，均为 N9 施工约束，不再作为开放问题：

1. **Desktop 自身不豁免“含自身全禁用”。** 继续使用包外 Resume 与备份证明完成包含 Desktop 自身的全禁用验收；不得为绕过全禁用而增加自身例外。
2. **真实值守任务默认仅 DryRun，只有用户明确 Confirm 才创建。** schedule 默认值可以交付，但升级或 bootstrap 不得静默创建真实任务。
3. **automation 重建失败作为 self-update Switch 前硬门。** 若切换后才发生失败，则进入 attention，保留人工命令与回滚证据；不得静默成功，也不得擅自新增自动回滚语义。
4. **旧 `-StagedActivation` 在 N9 先给迁移错误，下一受控版本再物理删除。** N9 不并行维护两套 live 路径。

## 6. 施工结果与测试证据

- 施工前基线：旧 PowerShell 套件 `PASS: 72 test file(s)`；Node 38 项中 3 项按预期红（新入口/发布清单尚未实现）。红灯记录保留在 git 历史，不再代表当前状态。
- 当前行为测试：15 个 N9 专项文件全部转绿；Node 38/38；`ReleaseDiscipline.Tests.ps1` 75 项断言通过。关键计数包括 TransactionRecovery 9、ActivationEvidence 6、LiveActivationRollback 8、AdapterRollbackFailure 19、SupervisorOwnership 13、Gates.Next 10、Sandbox.Next 6、DesktopPreparation 13、PolicySchema 31、PolicyDraft 11、SelfUpdateHandshake 24、AutomationBootstrap 27、InstallNew 17、ScanOnlineBudget 21。
- 回归修复：Efficiency 的旧 fixture 与完整捕获字段兼容；Transaction rollback 第二边界只校验 quarantine=base，discarded 作为证据；WebHostLifecycle 的旧 rolled-back 断言按 rollback-failed 契约更新。三者均保留故障注入，未删除安全断言。
- 打包与安装：`npm pack` 得到 `entryCount=53`，包含 3 个新入口和 5 个新模块；`plugin_check` 未报告本项目问题，但宿主同时报告 3 个既有的 `dsh-excel-chat` 依赖区间过旧问题（coreprobe/desktop/web），与 N9 包无关。
- Web 影子：隔离 profile `webaccept-n9` 从 N9 tarball 安装 `0.1.5-agent.4`；真实 DSH Web gateway 会话的 skill catalog 含 `dsh-auto-upgrade`，安装 SKILL.md 与 workspace 源哈希一致；未安装、升级或修改真实 profile。
- 首次完整 PowerShell 套件的 3 个失败均已修复；修复后在最终代码上重跑完整套件，结果为 `PASS: 87 test file(s)`。最终 tarball 重新打包为 53 entries，并在隔离 `webaccept-n9` 中强制安装；安装副本的 SKILL.md 哈希与工作区一致，最终包可启动 Web 影子并返回 HTTP 200。
- 未做的真实验收：真实 Desktop Electron 完整事务、真实 scheduler 创建/重建、真实生产升级。真实宿主测试仍只能显式 opt-in。


