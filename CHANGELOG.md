## [0.1.5-agent.20] - 2026-12-01

### Fixed
- **停用清单不再砍掉被内置预设依赖的服务提供方**。Desktop 预演/准备只按 bundle 边界排停用集，
  而 `billion-context` 提供 `biliBasicCompactionPolicy`、被 `preset-standard` / `preset-ptc` /
  `preset-minimal` / `preset-cordis` 注入；停用它后每个预设都停在
  `pending (waiting for service: ...)`，续测需要的新会话根本建不出来（第八轮实战人工发现）。
  新增 `AutoUpgrade.ServiceDependency`：从 profile/bundle 的 patch 行读 `inject:`、从 bundle 自身
  代码读 `provide(...)`（字面量与别名绑定两种写法），把“提供被预设注入的服务”的 bundle 移出
  停用集合，并在清单里以 `keptEnabled` 说明原因；提供方本身没被预演证明可用时拒绝出清单
  （`PRESET_SERVICE_DEPENDENCY_CONFLICT`：停用锁死预设、保留炸首启，不猜）。
- **清单之外的第三方条目被显式上报**。`uncoveredEntries` 列出 profile patch `insert` 进来、
  停用清单覆盖不到的条目（`ocr`、`mcp-*` 等），不再把“首启零第三方”当成假设。
- **Desktop 续测的 adapter 缺口改为受支持的显式路径**。仓库不提供 Electron adapter；
  `Invoke-AutoUpgradeDesktopResume.ps1 -ListAdapterContract` 打印所需 scriptblock 契约
  （`GetLiveIdentity/GetEnabledSet/CommitEnabledSet/StopHost/StartHost/ProbeHost/RollbackCore/DetectConcurrentHost`）、
  `shippedAdapter=null` 与 `plugin_manager` 手工路径，文档同步写明“续测走平台工具”是受支持路径。

### Tests
- `test/ps/DesktopPresetDependency.Next.Tests.ps1`（25 断言）：demands/providers 归因、别名 provide、
  消费者不误判、停用集保留提供方、`keptEnabled` 原因、冲突拒绝、三个脚本的接线断言。
## [0.1.5-agent.19] - 2026-12-01

### Documentation
- **Desktop 参考写清两个版本号**。`references/desktop-upgrade.md` 原来把
  `-TargetCoreVersion` 写成 `0.2.2-rc.3`，且没有说明扫描报告的 `DSH 版本` 是 PATH 上的
  CLI、不是 Desktop 应用自带的核心。新增「0. 两个版本号别搞混」：当前核心读
  `plugin_manager.list_bundles` 的 `@deepseek-ai/dsh-base`，目标核心必须显式传参，
  刚装过新版本插件时要先重启应用再开测试会话。
- **纠正 Desktop 自身的启用状态**。旧文写「`dsh-auto-upgrade` 自身保持启用」，与
  FR-5.1 / AC-6 相反：预演清单把编排者也放进 `disable[]`，续测改用平台自带
  `plugin_manager` 逐批启用。
## [0.1.5-agent.18] - 2026-11-30

### Fixed
- **core 的 postcheck 不再索要工具矩阵**（rc.5 实战第八轮）。真实 Web profile 上 promote
  重命名已经成功，`Switch -Confirm -Postcheck` 却因为 core 报告里没有 `toolProbe` 而报
  “postcheck requires pre-change tool A/B evidence: the verification report has no tool
  matrix”，把一台已经起来的新 core 判成失败。新增 `Test-AutoUpgradePostcheckMatrixRequired`
  区分目标：core 用 boot suite 作证据，plugin/profile 仍要求矩阵；attestation 对 core 允许
  v1 工具证据。
- **core 的 Commit 不再索要 `tool-ab-v2` 套件**。`Get-AutoUpgradeCommitPreflight` 原先对所有
  目标算 `$requiredSuite`，于是 Supervisor 的 live-commit 在 live activation 证据通过后仍报
  “commit requires tool-ab-v2 pre-change A/B evidence; latest live-candidate attestation is
  'boot-web-v1'”。现在只在非 core 目标上计算套件要求；core 由 boot suite 与
  live-activation-v1 证据负责。
- **core 不再新铸 v1 工具证据**。core 的 `$requiresV2` 放行只表示“不要求 v2”，不等于允许新写 v1：
  core 目标写 `tool-ab-v1` 仍被拒（v1 是只读遗留格式），避免 Commit 读到一对永远不该再产生的旧格式证据。
- **终态释放 profile 所有者**。Supervisor 在 live commit 或 rolled-back 之后调用
  `Clear-AutoUpgradeActiveTransaction`，避免 `state.json` 留着 ACTIVE 的幽灵 owner
  让下一次升级被 `transaction-active` 拒绝；worker 同时导入 `AutoUpgrade.Artifacts`。
- **自启宿主登记为 owned host**。`Start-AutoUpgradeWebHost.ps1` 启动的宿主没进 owned-hosts
  registry，Supervisor 的并发检测把它判成外来宿主并 `ATTENTION /
  CONCURRENT_HOST_DETECTED`。新增 `Register-WebHostAdapterStartedHost` 解析真实 node 子进程
  并登记，启动器在返回前调用它。

### Tests
- `CoreVerification.Next` 19→35 断言（矩阵守卫、commit 套件、state 释放先红后绿）、`WebHostStart.Next` 15→20 断言。

### Notes
- 被隔离或显式禁用的 bundle 会进入 `failedBundles`，终态显示 `committed-degraded`；这是
  “隔离的不启用”，不是提交失败。本轮 `dsh-effort-router` 因运行时契约白名单不含 rc.5 被
  禁用，升级后仍保持禁用，需要等插件自身更新后再决定是否重新启用。
## [0.1.5-agent.17] - 2026-11-30

### Fixed
- **“缺矩阵”与“坏矩阵”分开处理**。agent.16 让 core 无条件跳过工具 A/B 判定，回归里
  `CoreIdentityClosure` 立刻暴露：错绑候选的矩阵也不再被拒。现在 core 只在**报告没有矩阵**
  时豁免（证据是真实 boot），矩阵一旦存在仍按原规则校验，且 core 允许 v1；错绑候选的
  Promote 仍被拦在 rename 之前。
- **旧的 core 契约断言改写**。`CoreIdentityClosure` 里“core 缺矩阵必须拒绝 Promote/Commit”
  是 agent.16 修复前的行为，现改为：缺矩阵的 core 正常提升并保留 quarantine、错绑候选仍
  拒绝且 base core 不动、boot-only v4 仍不能 Commit。

### Notes
- 同版本 `dsh plugin add` 不会重新解包（pnpm 认为版本未变），因此本次以 agent.17 交付；
  安装仍用 `add`，不要 `remove`+`add`。
## [0.1.5-agent.16] - 2026-11-30

### Fixed
- **core 证据最终化不再要求插件矩阵（rc.5 实战第八轮阻断）**。`Verify` 在 core 上已经
  放行了“无矩阵不降级”，但最后一步 `Update-AutoUpgradeVerificationEvidence` 仍按
  plugin 规则校验报告，`Get-AutoUpgradeToolAbCommitProblems` 见到 `report.toolProbe=null`
  就记一条问题并抛错，事务从 `verified` 直接 abort。于是 core 在任何机器上都到不了
  `verified`，上一轮只是把同一个门从第 2 步挪到了第 4 步。
- **收口在唯一的判定函数**。`Get-AutoUpgradeToolAbCommitProblems` 对
  `targetKind='core'`（或 `target.kind='core'`）**只在报告没有矩阵时**返回空问题：core 的
  证据是真实 boot（`CORE_EVIDENCE_IS_BOOT`），矩阵只约束 plugin/profile。矩阵一旦存在就
  照常校验（v1 可用、错绑候选仍拒绝），所以“缺矩阵”放行不等于“坏矩阵”放行。Verify
  finalize 同时显式传 `-DeferToolMatrix:$isCore`，Switch、SelfPromote 经由同一函数自动获得
  同一语义。

### Tests
- `test/ps/CoreVerification.Next.Tests.ps1` 增加 3 条：core 报告无矩阵时提交问题为 0；
  plugin 仍要求矩阵；Verify 的 finalize 调用带 `-DeferToolMatrix:$isCore`。该文件 23 断言。
- `test/ps/CoreIdentityClosure.Tests.ps1` 的两条旧契约（“core 缺矩阵必须拒绝 Promote /
  Commit”）改为新契约：缺矩阵的 core 正常提升并保留 quarantine，而错绑候选的矩阵仍在
  Promote 前被拒、base core 不被替换；boot-only v4 仍不能 Commit。该文件 27 断言。
## [0.1.5-agent.15] - 2026-11-30

### Fixed
- **“已安装但没注册”不再是静默状态（rc.5 实战第七轮阻断）**。真实升级把
  `dsh-auto-upgrade` 留在 web profile 的 `dependencies`，却从 `dsh.profile.bundles` 里丢了；
  宿主因此根本不加载这个 bundle，技能消失、事务无法执行，而 Scan 只把它当作“未部署的
  依赖”沉默处理。新增 `Get-AutoUpgradeRegistrationState`，逐 profile 报告
  `installed`/`bundled`/`version`，并列出 `unregistered`；`Get-AutoUpgradeDeploymentState`
  同时返回 `unregisteredProfiles`（不改变 `driftReason`/`-Check` 的既有含义）。
- **Scan 不再漏报注册缺失**。出现 `installed 且未 bundled` 的 profile 时，报告新增
  `registration-not-registered` 待办项（`auto-upgrade/registration:<profile>`），第一个选项就是
  修复命令，第二个是重装插件，第三个是“该 profile 故意不加载”。
- **新增注册修复 CLI**。`Repair-AutoUpgradeRegistration.ps1` 只追加 bundles 项：先备份
  `package.json.bak-au-registration-<stamp>`，保留依赖、锁文件和其他字段；对未安装的 profile
  拒绝写入（否则下次宿主启动会失败）；`-DryRun` 不落盘；重复执行返回
  `already-registered`，不产生第二份备份。
- **更新指引改为 `add` 新版本**。不再建议“先 `remove` 再 `add`”：真实事故里正是这类
  连续操作之后 bundles 项消失。skill 与 runbook 同时写明：若 Scan 报
  `registration-not-registered`，先跑修复 CLI，确认 `dsh --profile <p> --dump-config`
  出现本插件后再继续升级。

### Tests
- 新增 `test/ps/RegistrationRepair.Next.Tests.ps1`(26)：注册状态、Scan 待办项、dry-run 不写、
  追加且保留顺序、备份唯一、幂等、未安装拒绝、`-AllProfiles`、部署状态前后一致。
## [0.1.5-agent.14] - 2026-11-30

### Fixed
- **core 候选不再被工具 A/B 矩阵卡死（rc.5 实战阻断）**。`Invoke-AutoUpgradeVerify.ps1` 的
  `$requiresToolProbe` 与“无矩阵即 rehearsed”两条判断原本对 core 也成立，于是 core 候选
  即便 dump + 真实 boot 都通过、隔离探针跑了 11 次，仍只能停在 `rehearsed`，`readyToPromote`
  永远是 false，`-SkipInstall` 重验还会被 `TOOL_PROBE_REQUIRED` 直接拒绝。现在 core 的证据
  就是 boot（`CORE_EVIDENCE_IS_BOOT`）：矩阵只约束 plugin 目标，core 既不需要它也不因缺它降级。
- **plan 生成器对 core 明确拒绝**。`New-AutoUpgradeToolProbePlan` 认 `target.kind='core'` 后
  直接报 “a core transaction has no tool A/B matrix: core evidence is the real boot gate …”，
  `Test-AutoUpgradeToolProbePlan` 对 core 记录同样给出该问题；不再把 core 的 `packageRoot`
  当 profile 推导，产出两个起不来的宿主场景（sceneA 的 `dshHome` 落到 npm `node_modules`、
  `profilePath` 指向包目录）。
- **宿主场景显式携带 profile**。plan 的 `sceneA`/`sceneB` 新增 `profile` 字段，
  `Invoke-AutoUpgradeHostProbeScene` 新增 `-ProfileName`（回退到目录名），
  `Invoke-AutoUpgradeHostToolProbe.ps1` 传递该字段，场景启动不再靠猜叶子目录名。
- **core 重验会收敛同类 rehearsal**。`Resolve-AutoUpgradeSupersededRehearsal` 新增
  `-TargetKind {'plugin','core'}`；core 分支要求 `target.kind='core'`、profile 相同、候选
  `package.json` 版本等于本次 `-Spec`，命中即把旧 rehearsed 事务标为
  `aborted`/`superseded` 并释放守卫，避免“上一轮 rehearsal 把下一轮挡在 `transaction-active`”。
- **收敛后清掉陈旧的 state owner**。事务记录变成终态后 `state.json` 仍可能把它记成 `activeTransaction`，让后续 Scan/Verify 以为一个已死事务还活着。两个 supersede 分支现在都调用 `Clear-AutoUpgradeActiveTransaction`，收敛完成后状态回到 `IDLE`。
- 入口文件不再误写“未启动宿主”：`AUTO-UPGRADE-START-HERE.md` 的摘要按 `-NoBoot`、
  缺矩阵（仅 plugin）、其他三类分别措辞。

### Tests
- 新增 `test/ps/CoreVerification.Next.Tests.ps1`(19)：core 计划被拒、core 计划不可用于证据、
  plugin 计划带 profile、host probe 解析 profile 且带 `-ProfileName`、Verify 两处 core 豁免、
  core 同版本 rehearsed 被 supersede 而不同版本不动。

## [0.1.5-agent.13] - 2026-11-30

### Fixed
- **Gate 报告只允许一个构造来源（rc.5 实战阻断）**。`Invoke-AutoUpgradeVerify.ps1` 为“没有
  `@deepseek-ai/dsh-web-app` 的 profile”（headless、headlessaccept）手写了一个 boot 对象，
  `ConvertTo-GateEvidence` 在 `Set-StrictMode -Version Latest` 下读 `failingEntries` 时抛
  “找不到属性 failingEntries”，整轮 verify 直接崩掉。现在 skip / config-only 的 gate 报告由
  `New-AutoUpgradeGateReport` 统一构造，`ConvertTo-GateEvidence` 会先补全缺失的可选字段
  （`Complete-AutoUpgradeGateReport`），因此旧持久化证据或第三方传入的瘦对象不再能中断一轮验证。
- Gate 证据的 `note` 现在回退到 `reason`，headless 的 “configuration-only evidence” 与
  `NoBoot` 的跳过原因不再在证据里丢失。
- `Invoke-AutoUpgradeVerify.ps1` 第二处手写 boot 字面量（报告 `gates.boot`）改为同一工厂 +
  `ConvertTo-GateEvidence`，证据形状与主路径一致。

### Tests
- 新增 `test/ps/GateReportShape.Next.Tests.ps1`(20)：严格模式下 config-only / skipped / 瘦对象
  三种 gate 都能转换，`Get-AutoUpgradeCoreImpactRuntime` 的 web-boot 与 config-only 分类与工厂一致，
  且 `Verify` 不再出现手写 gate 字面量。
## [0.1.5-agent.12] - 2026-11-29

### Added

- `scripts/Start-AutoUpgradeSelfPromote.ps1`：面向 Agent 的自举提升入口。预检（记录必须
  `verified`、profile 相符、端口监听者必须是本 profile 的 DSH Web 宿主，外来进程直接拒绝）→
  以 `CREATE_NO_WINDOW` 脱离启动 worker → 停宿主 → `Switch -Confirm -Postcheck`（要求
  `promoted` 且 attestation `passed`）→ `-Commit` → 用 `Start-AutoUpgradeWebHost.ps1` 静默重启。
  写 `promote-<txn>.json` 与 `promote-<txn>.log`；退出码 0/2/3/4；`-Wait` 同步等结果。
- `scripts/lib/AutoUpgrade.SelfPromote.psm1`：`Start-AutoUpgradeDetachedProcess`（隐藏控制台
  启动的唯一实现，P/Invoke 从启动器搬到这里）、`Get-AutoUpgradePortOwner`（none/running/foreign
  三态，借鉴 `RestartDSH.bat` 的宿主识别规则：`bin.js`、非 `dsh-desktop-host`、profile 相符）、
  `Get-AutoUpgradeSelfPromoteRecord`、`Test-AutoUpgradeSelfPromotion`。
- `Get-AutoUpgradePromoteNextActions`：`Verify` 在事务到达 `verified` 时把
  `promote-verified-transaction` 列为 `nextActions` 第一条，命令即上面那个脚本。此前这条链只能由
  模型现场编写。

### Changed

- `Start-AutoUpgradeWebHost.ps1` 改为调用共享的 `Start-AutoUpgradeDetachedProcess`，删除自己的
  `Add-Type`/P/Invoke 副本；启动器与提升入口现在是同一份隐藏启动逻辑。
- 两个 skill 与 `tool-ab-matrix.md` 明确：走到 `verified` 后只运行
  `Start-AutoUpgradeSelfPromote.ps1`，不要自写停宿主脚本。
## [0.1.5-agent.11] - 2026-11-29

### Fixed

- 重启 Web 宿主的启动器改为 `CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP`，不再用
  `DETACHED_PROCESS`。第五轮实战（genui 0.17.0 成功）后仍有一个可见 `cmd.exe` 窗口：脱离
  控制台的进程树里，子 `pwsh` 会自己分配一个**新的可见**控制台。`CREATE_NO_WINDOW` 让
  `cmd -> pwsh -> dsh` 共享一个隐藏控制台，测例同时断言包装进程 `MainWindowHandle = 0`。
- 两个 skill 明确“重启只走 `Start-AutoUpgradeWebHost.ps1`”：不要用 `cmd /c start` 或
  `Start-Process cmd.exe` 包一层，那会重新引入可见控制台；关闭该窗口会向整个进程树发
  CTRL_CLOSE，连带停掉宿主。
## [0.1.5-agent.10] - 2026-11-29

### Fixed

- Host probe 模块现在自己导入 `AutoUpgrade.Core.psm1`。第四轮实战里 `genui` 升级在 tool A/B
  链第一步就报“术语 `Resolve-AutoUpgradeExecutableShim` 不会被识别”：兄弟模块的 Core 导入
  不会传播到本模块作用域。`HostToolProbeCleanImport.Next` 用干净 pwsh 只导入该模块来锁定。
- `AutoUpgrade.WebHostAdapter.psm1` 在 `StartHost` 前把命令归一到 `.cmd/.exe`：`Get-Command dsh` 会先给 `dsh.ps1`，`Start-Process` 收到 `.ps1` 会走 ShellExecute 并弹出“选择应用”窗口（测试中被多次报告）。
- 两个 skill 增加“默认执行契约”：升级请求默认在当前会话内自举跑完整条链；不要把“是否执行升级/
  是否授权自举”当待决问题，唯一需要先告知的是“即将停宿主并重启、可能打断其他会话”。

### Added

- `scripts/Move-AutoUpgradeLedger.ps1`：把 `reports/tx/shadow/candidates/journal` 与根目录链式脚本、
  PROMOTE 文档移入 `<home>/auto-upgrade-archive/<stamp>/`，保留 `policy.yml`、`state.json`、
  `locks/`、`scripts/`、`.scripts-version`；有可续事务时 exit 3 拒绝，`-WhatIf` 不动盘。
  用于在每轮实战前得到干净的测试环境（上一轮的 PROMOTE/hand-off 曾被下一轮模型读到并复用）。
# Changelog

All notable changes to this project are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/); versioning follows
`X.X.X-agent.X` for new entries, with the rules in [docs/COLLABORATION.md](docs/COLLABORATION.md); historical rc entries are unchanged.

## [0.1.5-agent.9] - 2026-11-29

### Fixed
- The tool A/B chain no longer dead-ends: re-verifying the same frozen candidate with
  `-SkipInstall -CandidatePath ... -ToolProbePath ...` now supersedes the rehearsed
  transaction (`terminalOutcome=superseded`) instead of tripping the lifecycle guard, so the
  documented four-step chain needs no manual copy plus `Restore`.
- Scene A of the tool A/B plan binds the live **install graph** (`install-graph-v1`: declared
  dependencies, their installed versions, `dsh.profile.bundles`) instead of the profile's byte
  content. Runtime files the host rewrites on every request (`.effort-router/state.json`,
  `settings.yaml`, `cordis.yml`) no longer invalidate a plan between steps.
- `New-AutoUpgradeToolProbePlan.ps1` and the host probe resolve `dsh` through the
  `.cmd`/`.exe` shim, so a default `dshCommand: "dsh"` no longer fails with
  `%1 is not a valid Win32 application`.

### Added
- `scripts/Start-AutoUpgradeWebHost.ps1`: windowless, console-detached host restart
  (`DETACHED_PROCESS | CREATE_NO_WINDOW`, no inherited handles, `.cmd` wrapper writes the log
  through PowerShell redirection). Closing a terminal window can no longer kill the host, and
  the launcher reports `{ok,pid,port,url,log,waitedMs}` after the port answers.
- `nextActions` and the apply skill now state the restart command and ask the user before a
  host stop that interrupts their session.
## [0.1.5-agent.8] - 2026-11-29

N10.10: the second real exercise proved `tool-ab-v2` is a hard gate with no supported way to
produce the required matrix. The gate stays; the missing path now exists.

### Added

- **`New-AutoUpgradeToolProbePlan.ps1` builds the A/B plan from a transaction record.** It
  fills both scenes itself: scene A is the live profile (current content fingerprint), scene B
  is the frozen candidate (`shadow/<txn>/home/...`, recorded `candidateContentFingerprint`), and
  each scene gets a distinct host identity. A candidate whose bytes changed since verification
  is refused with an explicit re-verify instruction instead of producing a plan that can only
  fail. `-Check` re-validates an existing plan (exit 0 current, exit 3 stale).
- **`Test-AutoUpgradeToolProbePlan`** re-derives every binding and reports the problems in
  order, so a tampered or stale plan is rejected before two hosts are started.
- **Verify now tells the operator the whole remaining chain.** A plugin verification that stops
  at `rehearsed` returns `nextActions`: generate the plan, run the two-host probe, re-verify
  with `-SkipInstall -ToolProbePath`, and — only when a process holds the live profile —
  stop the host before promoting. Previously the report stopped at "rehearsed" with no path
  forward.
- **`skills/dsh-auto-upgrade/references/tool-ab-matrix.md`** documents the four-step chain, the
  binding table, the read-only probe rule, and how to close the superseded transaction with
  `Restore-AutoUpgrade.ps1` so a second active transaction does not look like a blocker.

### Fixed

- **A stale runtime copy can refresh itself.** The drift remedy told the operator to run the
  *deployed* copy, which then failed with a self-overwrite error. When the caller *is* the
  deployed copy the installer now re-seeds from the newest installed package
  (`<home>/profiles/*/node_modules/dsh-auto-upgrade`), so the documented remedy works.
- **The probes file accepts the documented wrapper.** `{ "schemaVersion": 1, "probes": [...] }`
  was documented but the CLI only parsed a bare array; both shapes now work, and an unsupported
  `schemaVersion` is rejected.
- A stale `ATTENTION` line is explained as housekeeping (an older transaction that closed
  unverified) rather than an upgrade blocker.

## [0.1.5-agent.7] - 2026-11-29

N10.9: fixes the four defects the first real rc.5 exercise exposed. The upgrade itself was
correctly refused by a plugin, but the tool could not say which plugin or what to do next.

### Fixed

- **A boot failure now says which bundle refused the candidate core.** `did not activate` used
  to be stored as a bare phrase, so the report lost the entry, package and reason. The gate
  now parses the host's activation diagnostics into `failingEntries`, `refusalClass` and
  `activationDiagnostics`, and sets `reasonCode` to `BUNDLE_REFUSED_CONTRACT`,
  `BUNDLE_REFUSED_DECLARATION` or `STARTUP_FAILED`.
- **A plugin that refuses the new runtime is a known family, not a new one.** A plugin that
  ships its own runtime-contract whitelist (`unsupported DSH runtime ... Refusing to load`)
  is classified as `runtime-contract` even though its declared `engines.dsh` is wide. This is
  the most common core-upgrade failure and now has its own family (F14).
- **Core verification isolates instead of stopping.** When the boot gate fails and names the
  refusing entries, Verify retries the same candidate once with bundle isolation enabled
  (`coreIsolation.mode=auto`; `-NoAutoIsolate` opts out) and reports `nextActions` in priority
  order, with "isolate the incompatible bundles and continue" first and "hold the core
  upgrade" as the fallback.
- **The runtime scripts are materialised, versioned and drift-checked.** `Install-AutoUpgradeRuntime.ps1`
  deploys `auto-upgrade/scripts` with a `.scripts-version` marker; a stale copy refuses to run
  (`DEPLOYED_SCRIPTS_STALE`) instead of upgrading a new core with old gates, and Scan reports the
  drift as a pending item. The materialiser now writes exactly to the documented
  `auto-upgrade/scripts` directory (it used to nest a second `scripts` level, so the runbook path
  was empty and the deployed copy could not re-deploy itself), reports the versions of every
  installed profile so an older profile no longer makes a fresh copy look drifted, and `-Check`
  can no longer cancel a drift just because it was run from the package that produced it.
- **A `failed` transaction no longer looks like a running one.** It is excluded from the active-owner
  calculation and reported as `failed-transaction-unconverged` with the convergent options
  (retry Verify / close with Restore / keep the scene and read the journal).
- **The core recommendation follows the default install tag.** Scan used to recommend whichever
  dist-tag sorted highest, so a host running `0.2.2-rc.3` was pointed at `0.2.3-alpha.3` while the
  published `latest` (`0.2.2-rc.5`) — the version a default install actually gets — went
  unmentioned. Core now recommends the `latest` tag (`selectionPolicy=latest-tag`), records every
  tag in `availableTags`, and names a higher tag as "only recorded, not recommended"; a package
  without a `latest` tag still falls back to the highest tag.

### Documentation

- README and both skills now state that the deployed script copy must be materialised before first
  use, that stopping the host is a precondition for promotion, and that a named refusal means
  "isolate and continue" rather than "hold and ask".

## [0.1.5-agent.6] - 2026-11-23

N10: closes the blockers that made a real DSH upgrade unreliable, without widening the
feature surface. Every change below was driven by a pre-written failing test.

### Fixed

- **Plugin postcheck evidence is no longer written in the legacy `tool-ab-v1` shape.**
  Core records and any record naming a plugin now require `tool-ab-v2`, matching what
  Commit already demanded. Commit no longer rejects evidence this build just produced.
- **Live activation never writes an attestation for a failed host RPC.** A `liveRpc.ok`
  of `false` now aborts before any directory or file is created.
- **Supervisor ownership is decided by process identity, not by worker id alone.** A
  resumed worker whose previous PID is still alive is refused instead of racing it, and
  fencing tokens only roll forward when the previous owner is provably gone.
- **A profile lease cannot be taken over while its owner process still runs**, even after
  the lease deadline expires.
- **`RollbackCore` reports what actually happened.** An adapter failure now stops before
  any transaction rename and reports `ok=false` with its stage; a successful rollback is
  no longer flattened into `BASELINE_ROLLBACK_FAILED`.
- **A baseline rollback must prove the host recovers.** After restoring base bytes the
  Supervisor restarts and probes the host; a host that does not come back becomes
  `rollback-failed` with `BASELINE_ROLLBACK_UNVERIFIED` instead of a silent
  `rolled-back`.
- **Resume stops stale owned hosts instead of accumulating them.** Every Stop/Start first
  reaps registry entries for the same DSH home and profile, killing only hosts this plugin
  owns; unknown processes are still left alone.
- **Desktop preparation disables this plugin too.** The first-in-new-core batch includes
  `dsh-auto-upgrade`; the DTO reports `orchestratorStaysEnabled = false` and later batches
  re-enable it with the rest.
- **Scan no longer pretends to know.** `updateAvailable` is `null` when the registry did
  not answer, `pickedTag` is only set for real npm dist-tags, git/file sources report
  `source-baseline`, and `undeclared` compatibility now lands in `pending` instead of a
  silent `hold`.
- **Registry queries honour millisecond budgets.** The lookup uses an `HttpClient` with a
  cancellable timeout instead of `Invoke-RestMethod -TimeoutSec`, which rounded 1 ms up to
  1 s and made a global budget meaningless.
- **Candidate contract failures keep their own reason code.** `CONTRACT_CAPTURE_TRUNCATED`,
  `CONTRACT_VERSION_MISMATCH` and `CONTRACT_ACTION_INVALID` are reported as themselves
  rather than as a generic `CONTRACT_CHILD_FAILED`; only a clean exit that answers the
  exact question can authorise a switch.

### Removed

- The retired `-StagedActivation` Switch parameter, its overlay helper and its Postcheck
  branches. The candidate-overlay path could never produce commit-eligible live evidence;
  core activation stays on `Supervisor -Kind live -Start -Confirm`.
- The unused `Get-NpmDistTags` helper and its tag cache in the scan CLI.

## [0.1.5-agent.5] - 2026-11-17

Documentation and repository-layout release. No runtime behavior changes.

### Changed

- Moved the human–AI collaboration norms to `docs/COLLABORATION.md` and rewrote them as a
  current-state contract: removed dated incidents and version lineage, kept only the rules,
  safety traps and the version-migration footnote.
- Rewrote both READMEs around the current N9 delivery state, the Supervisor-based Core
  completion path, explicit M4 contract boundaries and current testing commands. Historical
  release narratives and per-version authorship moved out of the README.
- Archived historical tarballs, run logs, review fixtures and scratch directories under the
  ignored local `artifacts/` tree; the repository root now contains only product and
  governance entry points.
- Updated collaboration references, release-discipline contracts and the version baseline
  for `0.1.5-agent.5`.

## [0.1.5-agent.4] - 2026-11-16

Agent-channel migration, N8 execution baseline and N9 recovery/automation work. The project
version now uses the `X.X.X-agent.X` channel defined in [docs/COLLABORATION.md](docs/COLLABORATION.md);
the last rc release and every historical rc artifact remain unchanged for compatibility.

### Added

- N8 execution plan and test-first red baselines for core final activation evidence,
  HostProbe isolation, Desktop safety/resume, evidence durability, tool-ab-v2,
  bounded efficiency changes and test-runner timeouts.
- N9 contract entry for the N→N+1 handshake, explicit-version new-install planning, and a
  dry-run-first automation bootstrap with injected scheduler port and window idempotency.
- Full `policy.yml` schema for schedule/mode/scope/budget/retention plus a pure policy-draft
  diff command; no second configuration source or natural-language parser service.
- Bounded registry scan adapter with one total deadline per online scan and stable
  `REGISTRY_BUDGET_EXHAUSTED` results.

### Changed

- Project versioning uses free numeric agent increments for agent work; an
  producer-approved push increments the third component and resets the agent suffix.
- Managed Windows processes now start suspended, enter the Job Object before resume, and
  verify membership; gate configuration capture keeps a complete structured stream separate
  from the diagnostic tail.
- Supervisor ownership uses worker PID/start time and refuses successors while a live owner
  remains; fencing is checked before adapter actions.
- Default Core runbook uses Supervisor live activation. The old `-StagedActivation` switch
  returns a migration error and is scheduled for removal in the next controlled release.

### Fixed

- Rollback re-reads the quarantine before its second rename and no longer promotes foreign
  content; restore persistence failures exit 1 with `PERSISTENCE_FAILED`.
- Live evidence records `committed-degraded` when `failedBundles` is non-empty and rejects
  contradictory terminal evidence.
- Desktop Prepare emits the schema-v2 backup/identity DTO that Resume consumes; Resume accepts
  committed and committed-degraded plans and validates approved identity transitions.
- Daemon health requires a matching live instance for every required bundle; PID alone is not
  accepted.
- Baseline rollback failures from LiveActivation, WebHostAdapter and DesktopResume no longer
  report `ok=true` or `rolled-back`.

### Notes

- N9.7 handshake/automation modules are delivered as module and entrypoint contracts; they are
  not yet wired into the Switch/Supervisor production transition. Real Desktop acceptance, real
  scheduler creation and real production upgrades remain explicit, human-triggered actions.

## [0.1.5-rc.3] - 2026-11-16

Daemon-isolation and readiness fix after the second real acceptance. Upgrading
`billion-context` 0.1.214 → 0.1.215 was rehearsed on the Desktop shadow profile and on Web;
both candidates installed and booted, but the candidate host shared the production daemon state:
the 0.1.215 instance registered itself next to 0.1.214, the production proxy received
`rotation-requested` and shut down, and for ~36 s two versions wrote the same session index.
No upgrade was committed; the production files were never swapped. This pack makes every
pre-commit candidate host write to a private state root and proves it stayed there.
Supersedes the non-reusable `0.1.5-rc.2`; rc.2 is not reused.

### Added

- `scripts/lib/AutoUpgrade.Sandbox.psm1` - per-boot private `XDG_STATE_HOME`/`XDG_DATA_HOME`/
  `XDG_CACHE_HOME`/`XDG_CONFIG_HOME`/`TEMP`/`TMP` under the transaction's `sandbox/` directory,
  plus a fingerprint of the production daemon state (`instances/`, `port-zone.json`,
  `proxy-origin`; log and session files are excluded because production itself changes them).
- Boot gate and rehearsal refuse to start a known daemon bundle without a sandbox
  (`DAEMON_ISOLATION_UNPROVEN`) and fail the gate when production daemon state changed during
  the candidate boot (`EXTERNAL_STATE_TOUCHED`), or when the sandboxed daemon never came up
  (`DAEMON_NOT_HEALTHY`).
- `scripts/lib/AutoUpgrade.DependencyDrift.psm1` - compares the candidate's root `node_modules`
  against the live profile and blocks a major-version downgrade caused by hoisting
  (`dependencyDrift` in the report; `-AllowDependencyDrift` is an explicit override).
- Newly installed plugins are added to the candidate `dsh.profile.bundles` (or verification
  refuses with a clear message); `bundleActivation` records what was added, so a boot gate can
  no longer pass without ever running the plugin under test.
- `test/ps/BootIsolation.Tests.ps1` and `test/ps/VerifyReadiness.Tests.ps1` cover the sandbox
  containment, the external-state tripwire, the daemon-health path, bundle activation, drift
  blocking and the cause-specific next-step text.

### Changed

- Verify's `nextLine` now distinguishes `-NoBoot` rehearsal, missing tool A/B evidence (pointing
  at `Invoke-AutoUpgradeHostToolProbe.ps1`), degraded gates and drift; the ToolProbe header no
  longer claims the real transport is unimplemented.
- Switch's postcheck boot gate and the rehearsal host use the same sandbox and tripwire as Verify.
## [0.1.5-rc.2] - 2026-11-16

Readiness-coverage fix after the real Desktop acceptance. The Desktop core upgrade itself
completed and the plugin roster converged, but the first post-upgrade sessions could not start:
the profile carried a frozen `preset-cordis` override copied from `0.2.1-rc.2` that still named
`@deepseek-ai/dsh-tool-subagent-control/list-agents`, a subpath `0.2.2-rc.3` no longer exports.
Every plugin fiber still reported `active`, so the previous rehearsal saw nothing wrong. This
pack adds the two checks that would have caught it, both proven in an isolated host; it does not
modify Desktop. Supersedes the non-reusable `0.1.5-rc.1`; 0.1.5-rc.1 is not reused.

### Added

- `scripts/lib/AutoUpgrade.LoaderResolution.psm1` - resolves every loader `name:` in the profile
  patch, `preset-*` overrides and bundle agent presets against the target core's `exports` map
  (exact keys and `*` patterns; file fallback when a package has no exports map). Preset-scoped
  references are blocking: the rehearsal stops with `LOADER_ENTRY_UNRESOLVED` before any host
  starts. Host-plane patch rows stay advisory because the boot gate already fails closed there.
- `Invoke-AutoUpgradeHostSessionProbe` in `AutoUpgrade.HostProbe.psm1` - mints the cookie, POSTs
  `/api/session/create` and requires a session id. The rehearsal runs it after a terminal
  commit; a failure overrides the terminal state to `ATTENTION` / `PRESET_SESSION_FAILED`.
- Roster plans gain `loaderRisks`, `loaderBlockingRisks` and `sessionSmoke`; the pending manifest
  gains per-plugin `pluginVersions`. The resume protocol pins those versions and forbids
  on-the-spot `install_bundle` upgrades - the clearai 0.5.5 -> 0.6.0 zod conflict during the real
  resume came from exactly that unplanned upgrade.
- `test/ps/LoaderResolution.Tests.ps1`; `DesktopRehearse.Tests.ps1` gained a stale-preset
  scenario, a failing-session scenario and the passing session-smoke assertion.

### Fixed

- A nested `Import-Module -Force` inside a module unloads that module from the caller's session
  state; the new module reads JSON itself instead of re-importing `AutoUpgrade.Core.psm1`.

### Verified

- Real Desktop profile resolution against `0.2.2-rc.3`: 99 references, 67 blocking preset
  references, 0 failures; a synthetic frozen override is reported as
  `subpath './list-agents' is not exported by '@deepseek-ai/dsh-tool-subagent-control@0.2.2-rc.3'`.
- Full PowerShell suite and Node `36/36` (counts recorded in the acceptance report).
## [0.1.5-rc.1] - 2026-11-15

Desktop prepare/resume feature candidate. DSH Desktop profiles are owned by the Electron
application and their core lives inside a read-only `app.asar`, so the plugin never replaces
the Desktop core. It now rehearses the Desktop plugin roster in an isolated home against the
target core and turns the result into a "ready" manifest that the post-restart session
resumes. Supersedes the non-reusable `0.1.4-rc.3`; 0.1.4-rc.3 is not reused.

### Added

- `scripts/Invoke-AutoUpgradeDesktopRehearse.ps1` - copies a profile into an isolated
  `$DSH_HOME` under a non-reserved name (directory junction for `node_modules`), composes it
  against the target core (`--dump-config`), and runs the staged activation (baseline disabled,
  batches, per-batch RPC probes). Emits a roster plan (JSON + Markdown) with per-bundle
  decisions and the incompatible list; the source profile is never modified.
- `scripts/Invoke-AutoUpgradeDesktopPrepare.ps1` - converts a committed roster plan into
  `desktop-upgrade-pending.json` (disable list, incompatible list, batched enable list, entry
  ids, backup paths), byte-identical backups of `package.json` / `cordis.patch.yml`, and a
  root-level `DESKTOP-UPGRADE-READY.md` reminder. The orchestrator bundle stays enabled so the
  post-restart session can resume.
- `skills/dsh-auto-upgrade/references/desktop-upgrade.md` and a runbook section describing the
  order: rehearse -> prepare -> user clicks the app update -> restart -> resume batches.
- `test/ps/DesktopRehearse.Tests.ps1` (fake target core and host) and
  `test/ps/DesktopPrepare.Tests.ps1` (manifest, batches, backups, fail-closed inputs).

### Verified

- Rehearsal against the real Desktop roster and the `0.2.2-rc.3` core: `committed`, 16 bundles
  enabled across four batches, 3 incompatible (`dsh-lit-search`, `dsh-secret-scrub`,
  `dsh-agent-teams-concourse`), platform keep-list untouched, source profile byte-identical.
- Full PowerShell suite `62 files`, Node `36/36`.

## [0.1.4-rc.3] - 2026-11-15

Live-path completion pack. `0.1.4-rc.1` is the build the model-delivered Web
sessions accepted (scan, core `0.2.2-rc.2 → 0.2.2-rc.3`, genui `0.14.0 →
0.16.0`); `0.1.4-rc.2` is the docs-final pack of that same code; `0.1.4-rc.3`
adds the two fixes found by the isolated real-host live acceptance. No version
is packed twice.

### Fixed

- The web host adapter recognises the node listener it started through the
  `dsh.cmd` wrapper as part of its own process tree. A phase-boundary
  concurrency check no longer reports the rollout's own host as a foreign user
  host, which previously froze every real live rollout at the second phase.
- The live supervisor derives the target profile path from the transaction
  journal instead of the caller's `DSH_HOME`, so a production launcher that
  names only the queue root and transaction id can start its worker.

### Verified

- `test/ps/WebLive.Acceptance.ps1 -RealWeb` passed against an isolated real
  `0.2.2-rc.3` host (profile `webaccept`, `%TEMP%` home, 600 s budget): job
  state `committed`, durable `candidateVersion` `0.2.2-rc.3`, `finalHost`
  process alive with `rpc.ok` and the committed active set, transaction
  `weblive-205252`.

## [0.1.4-rc.2] - 2026-11-15

Documentation-final pack of the Web-accepted candidate. The code is identical to
the `0.1.4-rc.1` acceptance build; only the READMEs, this changelog and the
release-discipline identity assertion changed after that build. No version is
packed twice: `0.1.4-rc.1` remains the acceptance artifact that the real Web
profile ran.

### Fixed

- `WebHostLifecycle.Tests.ps1` now uses a hermetic `webhost-lc` profile, so a
  real production host serving the `web` profile is correctly treated as a
  foreign user host instead of failing the rollout's own preflight.
- The owned-host registry prunes entries whose PID no longer matches the
  recorded command line and start time, so recycled PIDs cannot be mistaken
  for rollout-owned hosts.
- The zero-settle boot gate keeps a 500 ms late-exit window, so a host that
  exits shortly after its probe is still reported unhealthy on a loaded
  machine instead of racing a 200 ms window.

## [0.1.4-rc.1] - 2026-11-15

Feature candidate for the real Web acceptance. This identity replaces the
planning-only gap tracked in `docs/DEVELOPMENT-PLAN.md`: the tool A/B matrix,
host identity direction, durable supervisor, live activation policy and the
web host adapter are now one tested chain instead of fixtures that only proved
the primitives.

### Added

- `tool-ab-v1` pre-change evidence is a hard gate: Verify refuses a staged
  candidate without it, a rehearsed fresh install may attach it right before
  the first rename, and Promote/Postcheck/Commit refuse any upgrade that has
  no matrix naming the candidate. Attestations are suite v5 and their
  `planHash` covers the full matrix (scenes, probe ids, tools, argument
  hashes); boot-only v3/v4 evidence can never commit an upgrade.
- Reverts accept `-ToolProbePath`; a revert may defer its matrix at creation,
  but Promote/Postcheck/Commit still require it.
- The supervisor persists immutable intent (kind/profile/payload), rejects a
  changed re-submission, restores persisted live intent on Resume, serialises
  one profile across transactions with a lease, and fences out a late owner.
  Unknown handler outcomes become durable ATTENTION instead of a silent throw.
- The live supervisor accepts only a promoted core transaction and drives the
  real transaction journal; the web host adapter proves stops, redacts
  tokens/cookies/absolute paths, keeps the final host alive and reports
  durable `candidateVersion` / `finalHost` evidence. Hosts owned by another
  auto-upgrade rollout are recognized instead of treated as a user host.

### Changed

- Core Postcheck, Confirm Postcheck, StagedActivation and revert creation
  re-resolve the host identity from the actual package root: an upgrade
  commits only the promoted artifact and a revert only the restored base.
- Batch activation failure rolls back and re-probes, isolates single culprits
  with a solo probe, never commits a set that was never probed as a set, and
  treats start/commit/stop exceptions as infrastructure ATTENTION rather than
  plugin evidence.
- Rehearsal semantics: a fresh install stays `rehearsed` (not promotable)
  until staged tool A/B evidence is attached at promotion time.

### Fixed

- A declared bundle with no loader entry now fails closed unless the user's
  own patch explicitly disabled it (pre-disabled bundles stay a no-op).
- Legacy test fixtures that built verified reports by hand now carry the
  same tool matrix as production reports.

### Verified

- Model-delivered DSH Web sessions produced the acceptance evidence: a read-only
  scan (`session-e1306cf8-4911-4be8-9184-1b668c32c2b0`, 24 skills,
  `dsh-auto-upgrade-apply` still `modelInvocable=false`), a core upgrade
  `0.2.2-rc.2 → 0.2.2-rc.3` (`session-0f9e3094-0957-49d7-8e28-2b09da58dd03`,
  committed), and `@changfenhuang/dsh-genui` `0.14.0 → 0.16.0`
  (`session-fbbfbefa-5d6c-4e7a-9824-88ffd24a7f7d`, committed). Each upgrade
  carried a real two-host `tool-ab-v1` matrix run against the promoted core
  candidate; no fixture evidence was used for the final decision.
- `dsh-tool-ocr` `0.1.3` was refused by the boot gate: it imports
  `installSettingsSection` from `@deepseek-ai/dsh-settings`, which the 0.2.2
  core no longer exports. The candidate was aborted and the live profile stays
  on `0.1.1` — the gate did what it is for.
- Full suites: 60 PowerShell files / 3,666 assertions and 36 Node tests pass.

## [0.1.3-rc.5] - 2026-11-15

Release-closeout candidate. No runtime code changes from `0.1.3-rc.4`; this
identity fixes the live configuration migration left by the rc.4 review and
removes the release-provenance drift where the tarball carried documentation
from an earlier build.

### Fixed

- The test-shadow DSH_HOME now uses only
  `$DSH_HOME/auto-upgrade/policy.yml`. The legacy `config.json` values
  (`coreprobe`, `conc02`, `conc03`, `r9probe`) were migrated, the legacy file
  was moved aside, and `Get-AutoUpgradeConfig` reads the policy successfully.
- Release documentation now matches the rc.5 identity: the stale
  "normal-Web adapter not connected" wording and the old `82a8d54` code
  baseline were corrected.
- rc.5 is packed only after the final documentation pass. The package
  deliberately does not embed its own tarball hash, so a later hash update
  cannot make the tarball differ from the source tree.

### Verified

- Real plugin Verify after the policy migration:
  `dsh-markitdown@0.2.2` on profile `web` reached `verified` /
  `evidenceComplete=true` / `readyToPromote=true`, txn
  `web-20261115020622-3dea14`; both dump and boot gates passed. The verified
  candidate was then aborted, so production was never displaced.
- Node 29/29; AST 23/23.
- Full PowerShell suite on this final tree: 55/55 files, 3,392 assertions,
  exit 0.

## [0.1.3-rc.4] - 2026-11-15

R4 normal-Web activation adapter and isolated live acceptance. This candidate
wires the durable supervisor's `live` kind to real `dsh` hosts: it stops the
managed host, atomically commits the enabled set into the live profile, starts
the host, probes `pluginInventory/list`, and restores the prior patch on
rollback. The isolated Web acceptance now reaches `committed` instead of the
previous unconditional `SUCCEEDED`. `0.1.3-rc.3` was an unpublished local
candidate superseded by this identity before commit.

### Added

- `AutoUpgrade.WebHostAdapter.psm1` supplies the six live-activation callbacks
  for a real Web profile. It identifies only actual `dsh` hosts (excluding its
  own supervisor), parses the authenticated URL without swallowing the log
  prefix, and can be tested with injected process rows.
- `Invoke-AutoUpgradeSupervisor.ps1 -Kind live` copies a fixture profile into an
  isolated home, reads its bundle list and policy batch size, runs
  `Invoke-AutoUpgradeLiveStagedActivation`, and persists `committed` /
  `committed-degraded` / `rolled-back` as the job terminal state.
- `AutoUpgrade.ProfileActivation.psm1` replaces a top-level YAML `[]` with a
  valid managed sequence and restores the exact prior bytes on rollback.
- `test/ps/WebHostAdapter.Tests.ps1` covers host identification, candidate
  commit, valid empty-sequence replacement and byte-exact rollback.

### Verified

- Focused suites: ProfileActivation 21, WebHostAdapter 6, SupervisorQueue 79,
  SupervisorCli 11, SupervisorProcess 8, LiveActivation 35, FailurePolicy 26,
  ToolEvidence 12, ReleaseDiscipline 27.
- Isolated real-Web acceptance:
  `PASS web-live acceptance: committed, txn=live-0695ba0454e2446e9d96b7e4b634afcc`;
  the job recorded `committedEnabledBundles=["dsh-auto-upgrade"]`,
  `checkpoint.probes=3` and `reasonCode=LIVE_ACTIVATION_COMMITTED`, with no
  orphan host left behind.
- `dsh-auto-upgrade-0.1.3-rc.4.tgz` (38 files, 232,825 bytes, shasum
  `8e1abfcb1d29b42e2474ec1be40f5dbffead842a`) installed into `web` and
  `webaccept`; the shadow `web` BootGate passed with HTTP 200, 227 inventory
  entries / 197 active, `include:auto-upgrade-skill` active, in 44,341 ms.
- Full PowerShell Run-All on this code: 55/55 files, 3,392 assertions, exit 0;
  Node 29/29; AST 23/23.
- This validates the normal-host adapter in the test shadow. It does not yet
  prove a promoted-core-candidate A/B or the default Switch path; both remain
  open.

## [0.1.3-rc.2] - 2026-11-14

v0.3 orchestration base. This development candidate implements the approved
policy, durable supervisor, live-activation primitive, failure layering and
tool-A/B matrix/evidence contracts, and adds the real host-side tool transport.
The normal-host activation adapter and a promoted-candidate live A/B remain open.
`0.1.3-rc.1` was never published; this identity supersedes it before release.

### Added

- `AutoUpgrade.Core.psm1` reads only `$DSH_HOME/auto-upgrade/policy.yml`
  (`schemaVersion: 1`, `coreImpact.skipProfiles`,
  `rollout.batchSize/heartbeatSeconds/recovery`). A legacy `config.json` is
  rejected with a migration error instead of becoming a second source.
- `AutoUpgrade.Supervisor.psm1` and `Invoke-AutoUpgradeSupervisor.ps1` persist
  `queue/<txnId>/job.json` with revision, lease/fencing token, heartbeat,
  terminal idempotency and ATTENTION reconciliation for an unacknowledged
  business intent. The launcher detaches the worker; `Start-Job` is not used as
  a durable queue.
- `AutoUpgrade.LiveActivation.psm1` orchestrates baseline → batches of at most
  five → final through injected `CommitEnabledSet / StopHost / StartHost /
  ProbeHost / RollbackCore / DetectConcurrentHost` boundaries. The managed host
  is stopped before the enabled set is committed, and every start follows a
  durable commit. `dsh-auto-upgrade` is activated last.
- Failure layering: baseline failure rolls back the core; a batch failure is
  split to individual bundles and the remaining batches continue; final failure
  degrades to the verified subset (`committed-degraded`) or ATTENTION. A foreign
  or PID-reused host is reported as `CONCURRENT_HOST_DETECTED` and is never
  killed or blindly rolled back.
- `AutoUpgrade.ToolProbe.psm1` performs a same-plan, same-request A/B matrix
  with regression / official-absorption / pre-existing / warning /
  invalid-evidence classification. `Invoke-AutoUpgradeToolProbe.ps1` drives the
  matrix from relative local fixtures, rejects traversal/absolute fixture names,
  omits credentials from the report and exits 2 on a veto when requested. A
  passing report is written as `tool-ab-v1` suite v5; boot evidence v3/v4
  remains readable. A real DSH tool transport is still outstanding.
- `AutoUpgrade.ProfileActivation.psm1` writes one managed disable block into a
  live profile's `cordis.patch.yml`, atomically, and can restore the exact prior
  bytes. It keeps the platform keep-list enabled and refuses a profile without a
  loader entry.
- `lib/host-probe.js` and `Invoke-AutoUpgradeHostToolProbe.ps1` load an
  auto-upgrade subpath plugin through a temporary `--patch` overlay and create a
  scoped Agent before calling `ctx.tools.execute`. The agent is disposed after
  the scene. A real test-shadow A/B of `markitdown` passed with identical
  `tool-ab-v1` evidence; it is not yet wired into Postcheck and has not run
  against a promoted core candidate, so it is not a substitute for the live
  activation adapter.

### Verified

- Focused v0.3 suites: CoreImpact 30, LiveActivation 34, FailurePolicy 26,
  SupervisorQueue 79, SupervisorCli 11, SupervisorProcess 8, ToolProbe 86,
  ToolProbeCli 17, ToolEvidence 12, ProfileActivation 18, HostToolProbe 17,
  ReleaseDiscipline 27.
- Full PowerShell Run-All: 54/54 files, 3,382 assertions, exit 0; Node 29/29;
  AST parsing clean for 22 scripts/modules.
- Real test-shadow host A/B: two isolated `web` hosts, scoped agent created and
  disposed, `markitdown` both sides passed (`tool-ab-v1`, 0 veto). This proves
  the transport, not a promoted-candidate A/B or live AC-6.
- `dsh-auto-upgrade-0.1.3-rc.2.tgz` (37 files, shasum
  `2e84a87b80d81170cbfb5e319175cd58c3c84e1f`) installed into `web` and
  `webaccept`. The test-shadow `web` BootGate passed with HTTP 200, 227
  inventory entries / 197 active and `include:auto-upgrade-skill` active.
- The normal-host activation adapter remains open; the WebLive acceptance script
  is still explicitly opt-in.

## [0.1.2-rc.14] - 2026-11-14

T5-B/T6 candidate-impact and bundle-isolation work. Core verification can now enumerate every
profile sharing the global npm core and gate each one, then optionally isolate the exact
profile bundles that crash the candidate. The staged sequence is also available inside core
Switch Postcheck behind opt-in `-StagedActivation`; the default path and full AC-6 rollout
evidence remain open.

### Added

- `AutoUpgrade.Core.psm1` reads `$DSH_HOME/auto-upgrade/config.json`
  (`schemaVersion: 1`, `coreImpact.skipProfiles`) and enumerates every non-target, non-Desktop
  profile with `package.json`. The target and Desktop are always excluded; skipped profiles are
  reported as explicit evidence, never silently dropped.
- Core verification copies each impact profile without dependency trees, mounts the live
  `node_modules` by junction, and runs a bundle-layer dump plus a merged `--dump-config`
  gate for every included profile. Profiles declaring `dsh-web-app` also boot; headless-only
  profiles are reported as `runtime=config-only`, because a missing HTTP server must not be
  recorded as a passed boot. Any failed or skipped impact profile blocks `readyToPromote`;
  the report records `coreImpact`. Comment-only `cordis.patch.yml` profiles fail the merged
  config gate and must be listed explicitly in `coreImpact.skipProfiles`.
- `AutoUpgrade.Isolation.psm1` parses `dsh --dump-config`, maps loader entries to declared
  bundles, and plans bounded batches. It disables every isolatable plugin bundle for the
  baseline while keeping the `dsh-base` and `dsh-web-app` runtime bundles enabled, then enables
  plugin batches of at most five, splits failures to individual bundles, and records
  conservative batch failures when individually healthy bundles still fail together.
  Declared bundles with no loader entry are reported as inactive and are not falsely tested.
- `Invoke-AutoUpgradeVerify.ps1 -TargetType Core -IsolateBundles` runs that matrix through
  native ordered `--patch` overlays, writes failed bundle entry ids as `disabled: true` into
  the candidate profile patch, and re-runs dump+boot with every other bundle enabled.
- `Get-AutoUpgradeConfigText` captures the full merged config (not the 8 KB process tail) so
  entry maps are not truncated.
- `Invoke-AutoUpgradeStagedActivation` factors the all-disabled → bounded batches → final
  probe sequence into a host-free orchestration primitive with injected overlay writer and
  boot probe.
- `Invoke-AutoUpgradeSwitch.ps1 -StagedActivation` runs that sequence inside Postcheck after
  the two renames for core transactions only: the promoted core profile is booted with all isolatable bundles disabled,
  then in batches of at most five. Probe records and before/after bundle snapshots
  (`snapshot.before`/`snapshot.after`) are stored under the transaction's
  `shadow/<txn>/staged/` directory. A failed stage fails Postcheck and follows the existing
  rollback path. The flag is opt-in; a plain `-Confirm`/`-Postcheck` still performs only the
  single boot gate.

### Verified

- PowerShell: 3,347 assertions across 52 files, 52/52 files passing; AST parsing is clean.
- Node: 24/24; packed surface now includes `AutoUpgrade.Isolation.psm1` (28 files).
- Real core candidate `core-20261113215829-30c8f2` (`0.2.2-rc.3`) completed `-IsolateBundles`:
  16 isolatable bundles, baseline plus three batches plus final all passed, `failed=[]`,
  `patchApplied=false`; the candidate was aborted without promotion.
- Real impact-domain run included `corecanary` and `webaccept` as web-boot, and `headless`
  plus `headlessaccept` as config-only; `conc02`/`conc03`/`r9probe`/`coreprobe` were explicit
  config skips and Desktop was excluded as Electron-managed.
- Real impact-profile materialization (copy + dependency junction) succeeded for `conc02`,
  `conc03`, `corecanary`, `headlessaccept`, `r9probe` and `webaccept`; `headless` has no
  dependencies and mounts none.
- Real `web --dump-config` contains 224 entries; all 16 isolatable bundles map to entry ids,
  while 206 core entries stay outside the disable set.
- Real live staging rehearsal on the test-shadow `web` profile (current core `0.2.2-rc.2`):
  with the host stopped, a native ordered `--patch` overlay disabled every isolatable plugin,
  then enabled four batches of at most five plus a final confirmation; all six probes returned
  HTTP 200, `failed=[]`, and `auto-upgrade` itself was enabled in the final batch. This is a
  rehearsal of the staging sequence, not the Switch integration or an AC-6 production switch.
- `test/ps/BundleIsolation.Tests.ps1` covers entry mapping, platform keep-list, batching,
  exact failing-bundle attribution, interaction fallback and baseline failure.

### Limits

- Staged activation is wired into Switch as an opt-in `-StagedActivation` flag; it is not the
  default for every core switch, and it has not yet been exercised on a promoted 0.2.2
  candidate. The real 0.2.2 switch used the earlier all-stop→promote→restart path. Do not
  claim full AC-6/M2 until the default path runs this sequence and its evidence is reviewed.
- Desktop remains Electron-managed and disabled; this release does not install into it.

## [0.1.2-rc.12] - 2026-11-13

Plugin-upgrade delivery and the T0–T7 convergence work. This artifact supersedes the rc.11
acceptance candidate, includes a real switch to DSH 0.2.2-rc.2 in the test-shadow `web` profile, two post-switch
plugin upgrades, and the final scan/executor-guard fixes; batch enable/disable and
code-enforced all-profile impact closure remain open. Submitted for producer acceptance.

### Added

- Plugin candidates now copy the complete live profile except the top-level `node_modules`:
  hidden state, `.plugin-manager`, `.effort-router`, ledgers, backups, empty directories and
  nested dependencies survive promotion. Any other reparse point fails closed instead of being
  followed.
- A boot-only silent overlay (`- id: <entry>` plus `disabled: true`) is written under the
  transaction shadow directory and passed to
  `Invoke-BootGate` as ordered `--patch` arguments. Dump no longer accepts patches because
  `--dump-default-config` rejects them.
- `AutoUpgrade.HostProbe.psm1` calls `pluginInventory/list` with a plain-object `args` payload,
  normalises `{entryId,moduleName,enabled,fiberPhase}` and fails closed on transport/auth/RPC
  errors. `live-candidate` Postcheck evidence is suite v4 and requires this probe; `live-base`
  remains v3, and the validator accepts both.
- Core live-base health now resolves the real profile path (`$DSH_HOME/profiles/<profile>`)
  instead of the packageRoot, so rollback probes no longer rewrite and fail to restore the
  production profile's `settings.yaml`/`compatibility.json`.
- Core Postcheck attestation and validation require the fresh `HostDescriptor.packageRoot` to
  equal the transaction `livePath` after normalisation. Legacy profile records and core revert
  records keep their existing contract.
- Boot log evidence is incremental: the gate records each log's length and 64-byte prefix hash
  before launch, then reads only appended bytes or new files. Rotation/truncation explicitly
  restarts from zero rather than silently accepting a stale failure.
- Core Node compatibility is read from the candidate's own `engines.node`; the fixed
  `>=24.9`/“core 0.2.2” text is gone.
- Promote preflight rejects a profile while a DSH process for the same profile is running.
  Shorthand (`dsh web`), `--profile <name>`, `--profile=<name>`, `bin.js` shorthand and
  `profiles\<name>` command lines are recognised; `dsh plugin` is not a host. `cmd.exe`
  launchers and the Electron executor's `dsh-subprocess-local` wrapper are ignored, so a
  nested command string cannot masquerade as a live host.
- Scan reads `dsh.profile.bundles`: a dependency that remains installed but is no longer
  deployed is reported as `hostStatus=not-deployed` with `evidenceStatus=not-observed` and does
  not enter `pending` as a runtime conflict.
- Plugin verification retargets the candidate's pnpm `virtualStoreDir` to the post-promotion
  profile path before the swap. This fixes `ERR_PNPM_UNEXPECTED_VIRTUAL_STORE`, which previously
  left every promoted profile unable to run `dsh plugin add` because its metadata still pointed
  into the old shadow directory.

### Verified

- Real test-shadow `web` upgrade: `dsh-markitdown` 0.2.0 → 0.2.2 through Verify, Promote,
  Postcheck (host RPC inventory 217 entries / 190 active) and Commit. The restarted host reports
  `include:markitdown` active. Transaction `web-20261113003623-7c03cc`.
- Real test-shadow core switch: after the `web` profile removed
  `dsh-lit-search`, `dsh-secret-scrub` and `dsh-agent-teams-concourse` from
  `dsh.profile.bundles`, candidate `core-20261113073549-4df916` verified with 0 skipped
  bundles, `dsh --version` reported `0.2.2-rc.2`, Postcheck passed, and Commit completed.
  The normal web host restarted with host inventory 226 entries / 197 active.
- Real post-switch plugin upgrade: `clearai-dsh` 0.5.6 → 0.6.0 verified, promoted,
  postchecked and committed on 0.2.2 (txn `web-20261113081412-c38877`); the restarted host
  serves 3080 and the installed manifest is 0.6.0.
- rc.12 was installed into both `webaccept` and the live `web` profile. The live host runs
  DSH `0.2.2-rc.2` with `dsh-auto-upgrade` rc.12; its inventory probe reports 227 entries /
  198 active and `include:auto-upgrade-skill` active. The rc.10 → rc.12 upgrade was also the
  real reproduction of the pnpm virtual-store defect and its fix.
- `dsh-tool-ocr` 0.1.3 remains the known `did-not-activate` negative; GenUI 0.16.0 remains
  held for missing client evidence.
- The earlier `clearai-dsh` 0.6.0 target-skip result was specific to 0.2.1-rc.2; on 0.2.2 it
  now verifies. The scan no longer mislabels disabled-but-installed bundles as loaded.

### Tests

- Node: 24/24.
- PowerShell: 2,962 assertions across 41 files, 41/41 files passing; AST parsing is clean
  (13 scripts/modules).
- The packed surface includes `AutoUpgrade.HostProbe.psm1`; the deliberate file-count
  baseline is 27.
- The rc.11 acceptance candidate was installed into the independent `webaccept` profile and booted with a host
  inventory probe (194 entries / 166 active); a real Web RPC session created via
  `session/create`, listed both skills, and ran a read-only scan prompt that produced
  `20261112-183134-311-scan.json`. Desktop install was refused by the CLI because the profile
  is Electron-managed; its existing `auto-upgrade-skill` patch already disables the row.

## [0.1.2-rc.10] - 2026-11-12

R15 terminal and host-evidence release. It closes the repeated recovery-patch hotspot by making
`closed-unverified` durable and owner-aware, gives both Postchecks a real apply authorization gate,
and absorbs DSH 0.2.2's bundle-skip/startup-log behavior without changing the upgrade channel.

### Changed

- `Restore -CloseFailed` now persists `terminalOutcome=closed-unverified` with phase `aborted` and
  a `close-failed` step before publishing entry/state. A retry can finish the terminal state from
  that durable step alone; until the terminal files are written, the record cannot be mistaken for
  a healthy IDLE transaction.
- Terminal, restore and switch entry points share the recovery planner, close-intent and repair-owner
  helpers. A stale self-owner followed by a newer non-terminal transaction is `OWNER_CONFLICT`/exit 3
  with zero writes; a pure foreign-owner no-op still succeeds without touching files.
- Both `POSTCHECK_LIVE_CANDIDATE` and `POSTCHECK_LIVE_BASE` require Preview or Apply authorization;
  a rolled-back live base with a retained candidate is a ready no-op, while quarantine or
  candidate+discarded ambiguity is denied instead of being treated as healthy.
- `DumpGate -TargetBundle` distinguishes exact target skips from non-target skips, records only
  exact bundle names, and exposes `degraded`/`reasonCode`/`skippedBundles`. A target skip fails
  verification without booting; a non-target skip boots but yields `verificationLevel=degraded`
  with `readyToPromote=false`.
- Boot evidence reads bounded startup-log summaries and classifies failures before warnings.
  Scan exposes per-dependency `hostStatus`/`evidenceStatus`/`decision`; registry lookups try npmjs
  then npmmirror and report attempts. Core keeps `highest-tag` (prereleases included) while plugins
  keep `npm-latest`, both with explicit `selectionPolicy`/`pickedTag` and stable reason kinds.
- Executor trees reject reparse points; retention keeps snapshots whose `profile`/`files` shape is
  malformed; default TEMP paths are redacted before USERPROFILE in both slash forms.

### Fixed

- A record write failure during CloseFailed is an I/O failure (exit 1), not a domain "not
  applicable" (exit 2), and leaves the original record and live tree untouched.
- A committed switch retry against a foreign active transaction is an idempotent no-op instead of
  overwriting the newer entry; a stale self-owner is still rejected.
- Blank `DshHome` overrides are rejected by all five CLIs instead of falling back to the
  environment/default home.

### Tests

- **2,826 PowerShell assertions across 36 files + 24 Node tests.**
- Added `TerminalDecision` and `HostCompatibility` suites, plus junction/reparse, retention-shape,
  TEMP-redaction and blank-home cases in the existing Node/Core/Artifacts/Readiness/CliContract
  suites.

### Verified

- Candidate tarball: 26 files. Its SHA-256 and the full install/RPC evidence are recorded in the
  external delivery-evidence report so the artifact does not have to contain its own hash.
- **Web**: installed into the `web` profile after a timestamped profile backup; all 26 packaged
  files matched the installed tree. The restarted host loaded the rc.10 package, and a live RPC
  session listed both skills with `dsh-auto-upgrade-apply` non-model-invocable. The agent ran one
  read-only scan (`gatesOk=true`, 6 pending) that added journal entries and left state `IDLE` with
  no active transaction.
- **Desktop**: installed into the `desktop` profile through its host plugin manager after a
  timestamped profile backup; all 26 files matched. The `auto-upgrade-skill` entry remains
  `disabled: true`, and the disable patch is unchanged from the backup.
- `plugin_check`: no finding for `dsh-auto-upgrade`. The same profile reports a pre-existing
  dependency-drift error for `dsh-excel-chat`; it is unrelated to this release and was not changed.

### Compatibility

- Transaction schema remains v5; `terminalOutcome` is optional and older readers ignore it.
  Verification reports remain v3, attestations schema v1 / `boot-web-v1` suite v3.
- No evidence migration is required. Core still selects the highest published tag including
  prereleases; plugins still select npm `latest`. This release does not introduce a stable-only
  channel.

## [0.1.2-rc.9] - 2026-10-31

R14 recovery and evidence-boundary release. It fixes the post-rc.8 review findings without adding a
product surface: manual CloseFailed can no longer masquerade as healthy production, Restore previews
share executable planning, promotion compensation ignores unrelated candidate reads, readiness and
the executor use one first-Commit proof, malformed SemVer/snapshot input fails closed, and executor
backup housekeeping cannot negate a published readiness result.

### Fixed

- `Restore -CloseFailed` now returns `status=closed-unverified` and `liveHealth=unknown`, writes
  ATTENTION state/entry, and states that live was neither verified nor modified. Routine candidate
  aborts keep their IDLE / production-untouched wording.
- `Restore -DryRun` returns `canExecute`: manual and committed plans are failures (exit 2) with the
  committed next step pointing to independent revert; normal abort/no-op/restore plans remain
  previewable. `-DryRun -CloseFailed` is a structured argument conflict (exit 3).
- Promotion compensation proves only the quarantine directory against the recorded base manifest
  and ownership. An unrelated live/candidate read failure can no longer block restoration of a
  proven base.
- First Commit now uses one shared preflight for readiness and the executor: activated shape,
  live=candidate, quarantine=base and current live-candidate evidence are all required. A valid
  attestation cannot authorize Commit after quarantine loss, candidate reappearance or base drift.
- When ownership-v1 matches both base and candidate (runtime-only profile differences), the live
  identity is classified by phase/scene instead of always as candidate.
- Readiness returns a closed deny envelope for an unreadable persisted record and for state/owner I/O
  failures. All mutating actions share the preview/apply rule, so preview no longer requires apply.
- Split comparators such as `> = 1.2.3` / `< = 2.0.0` are rejected instead of being normalized into
  valid ranges; legal operator whitespace remains supported.
- Snapshot integrity validates the manifest/files shape, path, hash and real Boolean `stored` field.
  Malformed evidence returns `ok=false` with a mismatch instead of throwing or passing zero checks.
- Executor backup cleanup is a separate error domain: tree/stamp publication remains ready and the
  model is not shown `EXECUTOR_NOT_READY`; the cleanup failure is exposed as `cleanupError`.

### Tests

- **2,213 PowerShell assertions across 34 files + 22 Node tests.**
- Added `CloseFailedOutcome`, `RestoreDryRun`, `PromoteCompensation`, `CommitReadiness`,
  `ReadinessContract`, `SemVerBoundary` and `SnapshotManifest` suites, plus the Node
  backup-cleanup readiness regression.

### Verified

- Candidate tarball: 26 files, SHA-256
  `C93384FA4CF6CCB0A9F347D067C8D9127EE5A26D984F64BE9ED9CAA5FC190FD3`.
- **Web**: backed up the profile at `20261031-120538-web`; installed rc.9 and matched all 26
  expected files (25 byte-identical; `package.json` semantically equal), with the patch hash
  unchanged. Restarted the command-line-verified Web host and created RPC session
  `session-f9614caa-8efe-49cf-9ab9-143705beda36`: both skills were visible and
  `apply.modelInvocable=false`. The read-only scan
  `20261031-040915-722-scan.{json,md}` returned `ok=true`, `status=completed`, `gatesOk=true`,
  6 pending, 2,824 ms; journal seq 260 `scan.end ok=true`, state `IDLE`, no active transaction,
  executor stamp `0.1.2-rc.9 4dc941b9…`, and the report passed the privacy check.
- **Desktop**: backed up the profile at `20261031-120935-desktop-pre-rc9`, installed the same
  candidate through `plugin_manager` (`application=applied`), matched all 26 expected files with
  `package.json` semantically equal, kept patch hash `CC173D70…` and
  `auto-upgrade-skill disabled: true`. Desktop restart and producer acceptance remain outstanding.
- `plugin_check`: only the existing unrelated `dsh-excel-chat` peer-range findings and private/local
  package registry notices; this bundle reports no problem.
- External machine evidence: `$DSH_HOME/auto-upgrade/reports/rc9-delivery-evidence.json`.

### Compatibility

- Transaction schema remains v5, verification report v3, attestation schema v1 / `boot-web-v1`
  suite v3. No evidence migration is required.
- A promoted transaction created before rc.9 still needs a current passed suite-v3 live-candidate
  attestation and a valid activated shape/ownership site before Commit.
- CloseFailed/state consumers must treat `status=closed-unverified` / `liveHealth=unknown` as
  “live not verified”, not as a health claim. Restore DryRun callers must honor `canExecute` and the
  documented exit codes.

## [0.1.2-rc.8] - 2026-10-30

R13 safety-boundary release. It closes the boundaries found in the post-rc.7 code review:
composite credentials and embedded JSON keys share one redaction rule, dump documents cannot hide
a central `---`, promotion re-proves every resource before each rename, terminal repair checks the
newest owner before any probe, readiness reuses executor preflight, and evidence/retention bind the
actual executable and embedded transaction id. No product surface is added.

### Fixed

- Authorization/Proxy-Authorization/Cookie/Set-Cookie values are redacted as one logical header
  line, and embedded JSON keys using whitespace or JSON escapes use the same sensitive-key rule
  as complete JSON documents.
- A YAML document marker after sequence content is rejected as a second document instead of
  passing as one valid dump.
- `Invoke-Promote` revalidates live/base and candidate identity before the first rename, then
  candidate manifest/ownership/content, quarantine/base and live vacancy before the second.
  Compensation restores only a proven base; drifted quarantine stays for manual recovery and is
  never mislabeled `rolled-back`.
- Restore, Switch Rollback and readiness resolve the newest terminal owner before health work.
  An older terminal retry now returns `transaction-authority` / `OWNER_CONFLICT` with zero probe
  and zero evidence writes, and failed actions report `changed=true` when the transaction record
  really changed.
- `REVERT_CREATE` readiness receives Home/DataDir and distinguishes preview from execute
  authorization; readiness reuses transaction context/lifecycle for critical actions; CloseFailed
  requires the recovery planner's `manual` decision.
- Host descriptor and Gates share `.ps1 → .cmd/.exe/.bat` normalization. The attestation writer
  refuses a Gate/descriptor executable mismatch before writing files, and the validator checks the
  raw gate executable.
- Evidence retention decides attestation ownership from the parsed record `txnId`, so a
  filename/txnId mismatch cannot delete still-owned evidence; genuine orphans are still removed.

### Tests

- **1,995 PowerShell assertions across 27 files + 21 Node tests.**
- Added `InputBoundary`, `PromoteBoundary`, `TerminalRepairBoundary`, `ReadinessExecutor` and
  `EvidenceBoundary` suites covering the complete pre-implementation red set.

### Verified

- **Web**: backed up the profile at `20261030-234940-web`; installed the rc.8 candidate tarball
  and matched all 26 expected files (25 byte-identical; `package.json` semantically equal), with
  the patch hash unchanged. Restarted the proven Web host and ran an RPC session
  `session-dbe87e43-2cfb-4051-bbe0-e3800858eb56`: both skills were visible,
  `apply.modelInvocable=false`; the read-only scan
  `20261030-155239-305-scan.json` returned `ok=true`, `gatesOk=true`, 6 pending, 2,253 ms.
  Journal seq 249–254, state `IDLE`, no active transaction, executor stamp
  `0.1.2-rc.8 cf423f39…`, and the report passed the privacy check.
- **Desktop**: installed the same candidate through `plugin_manager`
  (`application=applied`), 26/26 expected files matched, the profile patch hash remained
  `CC173D70…`, `auto-upgrade-skill` stayed disabled, and the shared executor stamp is rc.8.
  Desktop restart and producer acceptance remain outstanding.
- `plugin_check`: only the existing unrelated `dsh-excel-chat` peer-range findings; this bundle
  reports no problem.

### Compatibility

- Transaction schema remains v5 and report schema v3. Postcheck attestation schema remains v1 /
  suite `boot-web-v1` v3; evidence whose raw Gate executable does not match its descriptor must be
  regenerated. A drifted terminal transaction is now refused before evidence mutation rather than
  repaired under a newer owner.

## [0.1.2-rc.7] - 2026-10-30

R12 acceptance-repair release. It closes the boundaries found after the first R12 review:
explicit hosts no longer borrow an ambient identity, readiness and recovery validate evidence
against the same current host, v3 candidate evidence is always attempt-bound, and a failed
executor stamp publication restores the previous tree and stamp. No new product surface is added.

### Changed

- **Explicit-host fail-closed at every entry point.** Scan and Verify now resolve an explicit
  `-DshCommand` before writing a report or creating a transaction; a command without its own
  owning installation returns `status=host-descriptor-invalid` / `HOST_BINDING_INVALID` instead
  of using ambient version/source.
- **Current-host evidence is one decision.** `AutoUpgradeReady(COMMIT)`, fresh Postcheck
  validation, reused live-base evidence in Restore/Switch and the natural terminal retry all
  compare evidence with the current `HostDescriptor`.
- **Attempt-bound v3 evidence.** The writer and validator require an `attemptId` for
  `scene=live-candidate` evidence, and reject missing, one-sided or mismatched bindings.
- **Atomic executor stamp publication.** `deployScripts()` writes the stamp through a sibling
  staging file, keeps the previous executor tree until publication succeeds, and restores the
  old tree/stamp if publication fails. Failure readiness still reports the source hash.

### Fixed

- Scan returning `ok=true` with an ambient host after a missing explicit command.
- Readiness returning `ready/OK` when the direct validator rejected the current host.
- A terminal `passed` live-base reference being treated as a successful noop without
  revalidating its host/evidence freshness.
- A coherently re-hashed v3 attestation without an `attemptId` passing validation and Commit.
- A stamp write failure leaving the new executor tree paired with the old stamp, after deleting
  the known-good backup.

### Tests

- **1,877 PowerShell assertions across 22 files + 21 Node tests.**
- Added explicit-host no-write checks for Scan/Verify, readiness-vs-validator host mismatch,
  terminal current-host evidence refresh, missing attempt binding, old suite-v2 rejection, and
  a read-only-stamp deployment failure that proves old-tree/stamp restoration.

### Verified

- **Web**: backed up the profile, installed the rc.7 tarball, and matched all 26 expected files
  (25 byte-identical; `package.json` semantically equal) with the patch unchanged. RPC sessions
  confirmed both skills (`apply.modelInvocable=false`) and completed a read-only scan:
  `ok=true`, `gatesOk=true`, 6 pending, 2.81 s, state `IDLE`, no active transaction.
- **Desktop**: installed through `plugin_manager` with all 26 files matched, patch unchanged,
  and `auto-upgrade-skill` still disabled. The shared executor tree matches the rc.7 scripts
  12/12 and its stamp is rc.7. Desktop restart and producer acceptance remain outstanding.

## [0.1.2-rc.6] - 2026-10-30

R12 readiness and evidence-hardening release. Adds a closed per-action readiness projection,
makes one owning host installation part of Postcheck/Commit evidence, completes the transaction
manifest around Postcheck attempts, and exposes executor deployment readiness to the model. It
does not add N/N+1 handoff, CandidateArtifactSnapshot, tool-level A/B or M2.

### Added

- **`Get-AutoUpgradeReadiness`.** A zero-write projection over the nine standard actions
  (`SCAN`, `VERIFY`, `REVERT_CREATE`, `PROMOTE`, `POSTCHECK_LIVE_CANDIDATE`, `COMMIT`,
  `RECOVER`, `CLOSE_FAILED`, `POSTCHECK_LIVE_BASE`) with six families, three decisions,
  closed reason codes/facts/next actions, and structured schema/identity/evidence gates.
  Unknown actions, unsupported schemas, missing facts and evaluation exceptions never return
  `ready`.
- **Owning-host descriptor.** `Resolve-AutoUpgradeHostDescriptor` derives version/source/
  packageJson/packageRoot/nodeModulesRoot/node/pnpm from the executable's own installation.
  An explicit `-DshCommand` fails closed instead of falling back to an ambient installation.
  Postcheck attestations persist the complete descriptor, and a fresh validator/Commit compares
  it with the current host.
- **Postcheck attempt/intent.** A durable `postcheck-intent` step records the attempt id before
  the probe; the raw document, main attestation and transaction reference carry the same
  attemptId. Raw/main/tx reference and the write-after validator now share one success criterion.
- **Structured executor deployment readiness.** `deployScripts()` returns
  `ready/published/path/sourceHash/targetHash/error`. A failed or invalid deployment keeps the
  last known-good tree and stamp, still registers the skills provider, and appends an
  `EXECUTOR_NOT_READY` / `model-required` warning to the runbook.

### Changed

- **Probe suite v3.** The postcheck plan hash now binds executable, version, source and
  packageRoot. Older suite-v2 attestations are intentionally invalid and must be re-run.
- **Postcheck/drift semantics.** A probe that returns success but whose fresh validator rejects
  the evidence stops at `ATTENTION` without rolling back a now-foreign live; it never offers
  Commit.
- **Live-base health retry.** A rolled-back transaction whose latest live-base evidence did not
  pass is re-probed on a natural retry instead of being reported as a successful noop. Health
  timing now covers the exception path, and `totalMs = physicalMs + healthMs`.
- **Future-schema gates.** Postcheck and Commit reject unsupported record schemas independently,
  before any record, entry, evidence or rename write.
- **Redaction/dependency boundaries.** Redaction parses complete JSON and conservatively masks
  embedded container values, and covers `X-API-Key`/`X-Auth-Token`. Declared dependency names are
  validated before path construction; an invalid name is reported as `broken/invalid-name`
  without reading outside `node_modules`.
- **Evidence reads.** One identity snapshot derives both manifest and ownership vectors, so the
  seven allowlist files are hashed once per attestation. Scan report/CLI expose
  `retentionMalformedSkipped`.

### Fixed

- Gate success alone could report a passed candidate/live-base while the fresh validator
  disagreed; both candidate entry points and restored-base health now require the validator.
- Future-schema promoted records could run Postcheck and Commit.
- An evidence-write exception reported `healthMs=0`, hiding where recovery time was spent.
- Container-valued secrets and credential headers could persist through journal/report
  projections.
- Executor deployment failures were returned as `null` and were invisible to the model.

## [0.1.2-rc.5] - 2026-10-27

Quality-only R11 release: credential redaction covers more real key names, transaction identity is
read once and bound across Promote/Revert, DryRun uses the same ownership decision as mutation,
rollback now records a separate live-base health decision, and CLI/finalization outputs are rebuilt
from persisted facts. No A/B matrix, body upgrade, dual-end orchestration or new product surface is
added.

### Added

- **Post-rollback live-base health evidence.** `Restore`, `Switch -Rollback` and automatic rollback
  after a failed candidate Postcheck now run the `boot-web-v1` probe against the restored profile,
  write `scene=live-base` attestation bound to base ownership, and expose
  `rollback.physicalMs / healthMs / totalMs / healthStatus`. A failed base probe keeps the physical
  `rolled-back` fact, clears ownership and moves the root entry to `ATTENTION`; it never re-promotes.
- **Single-pass identity snapshot.** `Get-ProfileIdentitySnapshot` reads each allowlist file once
  and derives the unchanged `manifest-v1` and `ownership-v1` vectors from the same records.
- **CLI boot contract.** All five entry points return one privacy-safe JSON line for an invalid
  explicit `-DshHome`; expected domain failures remain exit 2 while unreadable state and unexpected
  I/O return exit 1.
- **Snapshot staging publication.** Snapshot files and `manifest.json` are assembled in a sibling
  staging directory and published by one directory move; manifest-less leftovers are counted as
  malformed evidence by retention.

### Changed

- **DryRun authority.** Switch and Restore DryRun now apply the same lifecycle/owner decision as a
  real mutation; no-id Restore refuses to guess between multiple active records.
- **Postcheck command guidance.** A Commit refused for missing health evidence now points to the
  standalone `-Postcheck` command instead of Restore.
- **npm partial comparators.** `>=1.2`, `>1.2`, `<=1.2`, `<1.2` and major-only forms follow npm
  boundary semantics while preserving this project's explicit prerelease participation.
- **Future-schema recovery.** A future-schema `committed` record is classified as manual before the
  committed shortcut, so it is no longer routed to a doomed Revert path.
- **Derived finalization views.** A failed Verify report no longer remains `ok=true`; when evidence
  is already durable but entry/Markdown publication fails, owner-aware views are repaired without
  downgrading the transaction.

### Fixed

- `sessionToken`, `privateKey`, `secretAccessKey`, `passphrase` and related key material leaking
  through structured, quoted-JSON, query or assignment redaction paths.
- Promote ignoring a mismatched live ownership fingerprint, and Revert failing to cross-bind T2
  ownership to the source proof it had just validated.
- Install capture/pipe-cleanup failures being ignored after a pnpm exit 0.
- A second YAML document marker being accepted as a valid dump sequence.

### Tests

- **1,373 PowerShell assertions across 18 files + 17 Node tests.**
- New `CliContract.Tests.ps1`, `InstallGate.Tests.ps1` and `RollbackHealth.Tests.ps1`; added
  known fingerprint vectors, one-read identity assertions, real construction-window injection for
  Revert, snapshot copy/manifest failure injection, and live-base health evidence in real CLI
  flows.

### Verified

- `node --test "test/*.test.mjs"`: 17/17 pass, exit 0.
- `pwsh -File test/ps/Run-All.ps1`: 18/18 files, 1,373/1,373 assertions, exit 0
  (26.3 minutes wall clock).
- Candidate tarball `dsh-auto-upgrade-0.1.2-rc.5.tgz`: 25 files, SHA-256
  `44A5B15CE3065769888CE54CFF15A6A39B58FBE429B5AF3A1E50EF8A929193DA`.
- **Web:** backup `20261027-090247-web`; 25/25 expected files present, 24 byte-identical and
  `package.json` semantically identical after npm key reordering. RPC session
  `session-2344d01f-37e2-4fe4-9785-ee89f884cd5c`: `dsh-auto-upgrade` modelInvocable=true,
  `dsh-auto-upgrade-apply` modelInvocable=false. Read-only scan
  `reports/20261027-010548-959-scan.json`: `ok=true`, `phase=SCANNED`, `gatesOk=true`,
  6 pending, 2,218 ms (collection 1,502 ms), journal scan.end seq 242; the report contains no real
  Home path or username. Executor stamp starts `0.1.2-rc.5`.
- **Desktop:** backup `20261027-090601-desktop`; installed through `plugin_manager`
  (`application=applied`). After the final documentation-only reinstall all 25 expected files
  are present, 24 are byte-identical and `package.json` is semantically identical after pnpm
  key reordering. `auto-upgrade-skill` remains `disabled: true`. No real Desktop transaction is
  claimed.
- `plugin_check` on Web/Desktop reports only the pre-existing unrelated `dsh-excel-chat`
  peer-range issue.
- Final documentation-only tarball hash and post-documentation reinstall comparison live in the
  machine delivery report because a package cannot contain its own hash. No real production
  transaction, push or tag is part of rc.5.

## [0.1.2-rc.4] - 2026-10-27

Quality-only R10 release: gate semantics now match the documented token rule, candidate shape
is revalidated after the gates, recovery refuses unsupported schemas/phases before touching
directories, Revert finalization is derived from durable evidence, invalid executor sources
cannot erase the last known-good tree, and evidence retention uses embedded UTC instants.
No A/B matrix, body upgrade, dual-end orchestration or new product surface is added.

### Added

- **Post-gate candidate shape revalidation.** After dump/boot have stopped and drained, Verify
  re-runs `Assert-CandidateShape` before freezing identity, so a gate-driven exact target
  rewrite or dependency removal cannot inherit the pre-gate target metadata.
- **Durable finalization detection.** `Test-AutoUpgradeDurableFinalization` derives completion
  from the persisted record, final report hash and existing evidence validator instead of a
  caller-local boolean.
- **Shared artifact ids.** Scan/Verify/Revert use UTC millisecond ids with deterministic `-NN`
  collision suffixes; retention recognises both legacy and suffixed names.
- **Fail-closed recovery schema/phase guards.** Recovery accepts only transaction schema v4/v5
  and known phases; future/unparsable schemas and unknown phases return `manual` before any
  fingerprint or rename. `-CloseFailed` refuses the same unsupported schemas.
- **T2-specific kill tests.** Revert promote/rollback kills cover intent, first and second
  rename windows; T1 bytes remain unchanged.

### Changed

- **Boot token semantics.** A startup URL carrying `token=` must return HTTP 200 plus
  `__DSH_BOOT__`; 401 is accepted only for a token-less fallback probe.
- **Postcheck suite version 2.** Existing suite-v1 attestations must be regenerated; this
  invalidates evidence produced by the old token+401 acceptance path. Transaction and
  attestation schemas remain unchanged.
- **Retention chronology.** Reports, baselines and snapshots order by parsed UTC
  `generatedAt`/`createdAt`; malformed artefacts are preserved and counted in
  `malformedSkipped` instead of being treated as oldest.
- **Scan report rendering.** Ordered-dictionary pending items keep `reasonKind`, dynamic table
  cells escape `|` and line breaks, and a single attention descriptor drives JSON/state/entry.
- **Single-decision-point de-duplication.** Scan resolves the host installation once; Revert
  keeps only the constructor's authoritative source proof; Commit keeps only the inner health
  gate and maps its typed error to `status=postcheck-required`. Security-relevant hashes at
  different lifecycle boundaries remain unchanged.
- **Invalid executor source is fail-closed.** Missing, empty or partial source script trees
  leave the existing deployed executor and success stamp untouched; provider registration
  continues best-effort.
- **Import guard.** The Node contract detector now covers bare static imports and export-from,
  in addition to named and dynamic imports.

### Fixed

- Gate-post target drift being frozen as a verified candidate.
- Token-bearing 401 responses being accepted as healthy boot evidence.
- False aborts for `promoting` sites without quarantine but without proof that live is base.
- Journal failure after durable Revert/Verify evidence causing a false abort/failed state.
- Revert construction failure hiding the persisted aborted T2 id and reporting `changed=false`.
- Unknown phase/no-id Restore reporting `nothing to roll back`.
- DST fall-back retention deleting the newer report/baseline and same-local-millisecond
  evidence overwrite.
- Scan Markdown losing reasonKind, a legal `||` range splitting the table, and combined
  corrupt/multiple-active attention disagreeing between CLI/state/entry.

### Tests

- **1,131 PowerShell assertions across 15 files + 17 Node tests.**
- Test-first regressions added for gate target drift, token+401, durable finalization,
  construction failure, schema/phase/promoting recovery, DST/malformed retention, report
  escaping/attention, executor source corruption and bare imports.
- New `Finalization.Tests.ps1` (20 assertions); four additional real T2 kill windows;
  three new guard-mutation checks (token, recovery schema, durable finalization), bringing
  the mutation suite to 14/14 assertions.

### Verified

- `node --test "test/*.test.mjs"`: 17/17 pass; `pwsh -File test/ps/Run-All.ps1`: 15/15 files,
  1,131/1,131 assertions, exit 0.
- Candidate package `dsh-auto-upgrade-0.1.2-rc.4.tgz`: 24 files, SHA-256
  `9D82CB573B10C186014BB4418C8C54D4F113E958FE552FF45ED69785860222D5`. The final
  documentation package differs only in Markdown; its SHA-256 and install comparison are
  recorded in machine delivery evidence outside the tarball.
- **Web:** backup `20261027-060147-web`; 24/24 installed files byte-identical. RPC session
  `session-fc1e3d88-0772-4603-b89a-901251fa68d2`: `dsh-auto-upgrade` modelInvocable=true,
  `dsh-auto-upgrade-apply` false; read-only scan `20261026-220631-688-scan.json`
  `ok=true`, `phase=SCANNED`, `gatesOk=true`, 6 pending, 1,464 ms. Host was self-managed and
  stopped after verification.
- **Desktop:** backup `20261027-060644-desktop`; installed from the final tgz, 24/24 files
  byte-identical, no junction, `auto-upgrade-skill` remains `disabled: true`. No real Desktop
  transaction is claimed.
- `plugin_check` on Web/Desktop reports only the pre-existing unrelated `dsh-excel-chat`
  peer-range issue. No real Verify/Switch/Commit/Revert, push or tag was performed.

## [0.1.2-rc.3] - 2026-10-26

Quality-only R9 release: recovery cannot close an unproven site as a successful abort or
rollback, postcheck evidence is fully bound to its probe plan and live path, redaction covers
scalar JSON credentials and runs a conservative no-op fast path, identity serialization is
deterministic across cultures, and capture/CLI boundaries are explicit. No A/B matrix, body
upgrade, dual-end orchestration or new product surface is added.

### Added

- **Recovery decision matrix.** New `RecoveryMatrix.Tests.ps1` covers contradictory
  live/candidate/quarantine/discarded shapes, partial/legacy fingerprints, transaction-id
  path escapes and terminal-save failure retries.
- **Explicit candidate-content v2.** Candidate content identity uses one global ordinal path
  sort and reports `candidate-content-v2`; transaction records name
  `manifest-v1+ownership-v1+candidate-content-v2`.
- **Postcheck plan binding.** Gate authorization fields are validated as real JSON booleans
  before any evidence file is written. Validation now checks suite version, recomputes the
  canonical plan hash, and binds `artifactIdentity.livePath` to the transaction.
- **Scan collection duration.** `collectionDurationMs` records collection work separately;
  the final `durationMs` is refreshed after retention/state/entry settlement.
- **UTC snapshot identity.** Snapshot IDs use UTC milliseconds and allocate a deterministic
  collision suffix instead of overwriting an existing evidence directory.

### Changed

- A `promoted` transaction without quarantine stays `manual` even if a candidate-shaped
  directory reappears. A discarded rollback closes as `rolled-back` only with complete proof
  that live is the verified base.
- `restore-original` writes a durable `rolling-back` intent before moving quarantine back;
  a failed terminal save retries to `rolled-back` instead of later aborting the restored path.
- Legacy `candidate-content-v1` transactions cannot be finalized or promoted. They fail closed
  with a re-run-Verify instruction instead of a false content-tamper diagnosis.
- Credential redaction now covers numeric, boolean and null JSON scalar values in raw text and
  fully removes Unix spaced user paths with a suffix. A conservative fast path returns text
  unchanged only when no redaction rule could possibly match.
- Canonical JSON covers all integer widths, preserves decimal precision without a double
  round-trip, and rejects NaN/Infinity instead of emitting illegal JSON.
- Snapshot owner/retention/Scan/restore ordering compares UTC instants, not timestamp strings.
- Gate capture checks every complete logical line and the final carry in characters; a newline
  in the next chunk can no longer hide an over-limit line. Managed Process objects are disposed.
- Recovery commands quote the script path and every argument as PowerShell literals.
- Scan derives attention once, removes the dead `actualPhase`, and classifies any valid bare
  npm dist-tag (for example `stable`, `dev`, `team-lts.2026`), not only five built-ins.
- A duplicate candidate package existence check was removed; `Assert-CandidateShape` remains
  the single target-shape entry point.

### Fixed

- False `aborted` / `rolled-back` terminal states in contradictory or legacy recovery shapes.
- Postcheck evidence accepting a changed host executable plan, unknown suite version, or
  same-content live path from another directory after coherent outer re-hashing.
- Structured writer coercion of string/numeric authorization values into `true`.
- Text JSON credentials with non-string scalar values bypassing redaction.
- Culture-dependent candidate content hashes and DST/same-second snapshot collisions.
- Over-limit capture lines passing when their terminating newline arrived in the same chunk.
- Recovery command failure or variable expansion for arguments containing spaces, `$`, `;`
  or single quotes.

### Tests

- **1,003 PowerShell assertions across 14 files + 15 Node tests.**
- New recovery matrix: **35 assertions**. Core gains deterministic serialization/redaction
  coverage; Evidence gains writer, planHash, livePath, suite-version and malformed-shape cases.

### Verified

- `node --test "test/*.test.mjs"`: 15/15 pass.
- `pwsh -File test/ps/Run-All.ps1`: 14/14 files, 1,003/1,003 assertions, exit 0.
- Candidate tarball used for the following installs and Web run: 24 entries, no
  tests/debug files; SHA-256
  `006AFEFC1266932B098F3A7F4346E485DA8A114E8D5D050D70743A1D62AE84BB`. The final
  documentation-bearing artifact is re-packed and its hash recorded in the delivery
  report; a changelog cannot contain its own final hash.
- Web profile backup `$DSH_HOME/auto-upgrade/install-backups/20261026-144404-web/`;
  installed rc.3 with **24/24** packaged files byte-identical. RPC session
  `session-1d96b73f-ab3c-4d06-92af-da07c07ecb30` listed `dsh-auto-upgrade`
  (`modelInvocable=true`) and `dsh-auto-upgrade-apply` (`modelInvocable=false`).
- Web-only read-only RPC scan: `reports/20261026-144750-263-scan.{json,md}`,
  `ok=true`, `status=completed`, `phase=SCANNED`, `gatesOk=true`, 6 pending,
  `durationMs=1844`, `collectionDurationMs=1288`, dump gate exit 0 / 0 warnings /
  404 ms, snapshot `web.20261026064750263-cc8f1c42`, journal seq 214–219 all `ok=true`,
  final state `IDLE` with no active transaction. The Web host was stopped afterwards and
  the pre-test “no Web host” state was restored.
- A preceding two-profile scan intentionally exposed the documented Desktop CLI limitation
  (`profile "desktop" is managed exclusively by the Electron application`, gate exit 1);
  that is not a plugin regression, so the acceptance scan above is Web-only.
- Desktop profile backup `$DSH_HOME/auto-upgrade/install-backups/20261026-144749-desktop/`;
  installed rc.3 with **24/24** files matching, deployed executor scripts **10/10**
  matching, stamp `0.1.2-rc.3 fc7aa4f60b45c656a13866f3e99e913140a87309120e34e3e842537a56066153`,
  and `auto-upgrade-skill` remains `disabled: true`.
- `plugin_check` on both profiles reports only the pre-existing unrelated
  `dsh-excel-chat` dependency-range findings; this bundle has no finding.
- No real Verify/Switch/Commit/Revert was executed in R9. Local commit only; no push/tag.

## [0.1.2-rc.2] - 2026-10-26

Quality-only release: recovery states now tell the truth, authorization evidence is bound and
type-checked, redaction covers composite credential keys, gate capture validates the full stream
within a bounded budget, CLI failure paths agree with disk, and retention/journal batching is
bounded. No new product surface, A/B matrix, body upgrade or dual-end orchestration is added.

### Added

- **Strict JSON authorization booleans.** `gatePassed`, `finalized`, `evidenceComplete`,
  `readyToPromote`, attestation `result.gateOk`, and raw `gate.ok`/`gate.marker` must be real
  JSON booleans; string `false`, `1`, and `0` fail closed.
- **Raw postcheck cross-binding.** Commit now parses raw evidence and checks its schema, kind,
  txn/profile/scene, live identity, host descriptor, gate status, and marker against the main
  attestation.
- **Full-stream dump validation.** The dump gate validates every line without inventing a YAML
  parser; the bounded tail is evidence only. Warnings before the old 16 MiB window are counted.
- **Authenticated boot probe.** The full startup URL (including its one-time token) is used only
  in memory; evidence stores scheme/host/port. A token-present probe requires HTTP 200 +
  `__DSH_BOOT__`; the established 401-alive fallback remains for token-less probes.
- **Bounded streaming capture.** Child stdout/stderr are decoded incrementally with UTF-8
  continuity and bounded tails; no growing temp files and no unbounded final drain.
- **Batch journal append.** `Add-JournalEntries` derives `seq` once, appends a category's
  retention results in one write, and is journalled only after each deletion attempt.
- **Explicit failed-site exit.** `Restore-AutoUpgrade.ps1 -CloseFailed` closes a `failed`
  transaction as `aborted` after human inspection, clears ownership, and never modifies live;
  it refuses if live is missing or a candidate directory still exists.
- **Fourth guard-mutation check** for textual credential redaction.

### Changed

- Missing candidates no longer imply `rolled-back`. A missing candidate closes as `aborted` only
  when live is proven to be the verified base; ambiguous/missing live or quarantine evidence
  stays `failed`.
- Revert verification reports must bind `mode=revert`, `sourceTxnId`, and `revertOf` to the
  transaction's `revertOf` and `revertSource.sourceTxnId`.
- Retention bounds complete scan/verify/revert report pairs only; single-sided files are left
  untouched and no longer consume a slot.
- Failed Switch/Restore DryRun runs do not rewrite the recovery entry, transaction, journal, or
  state; `changed` reflects actual persisted changes. Revert preserves a finalized T2 after a
  late entry/state failure and returns a recovery `next` command.
- Guidance now points promoted candidates to standalone `-Postcheck`, committed transactions to
  the independent Revert entry, and rehearsed results to Restore/re-verification.
- Verify Markdown rendering is shared; unreachable failed-branch copy was removed.
- Version bumped to `0.1.2-rc.2`; transaction schema stays v5, verification report v3,
  attestation v1.

### Fixed

- Candidate-missing false `rolled-back` states, including the case where live is also missing.
- Text-form `accessToken`, `clientSecret`, `refresh_token`, query and assignment credentials
  leaking into journal/report/entry output.
- Boot gate infinite final drain and repeated cleanup waits; cleanup now has a bounded budget.
- Scan late failures always reporting `SCANNING` without the published report; persisted scan
  JSON now always carries `retentionDeleted`/`retentionSkipped`.
- Retention logging `ok=true` before deletion, orphan report slots, omitted revert pairs, and
  non-numeric journal `seq` aborting replay.
- Retention journal write failures silently clearing deleted-path audit entries; the result
  now reports `unjournaled` and fails visibly.
- Revert post-finalization failures reporting `changed=false` with no recovery command.
- Revert construction failures after the draft record was persisted now close that record as
  `aborted` instead of leaving a non-terminal `created` transaction.

### Tests

- **893 PowerShell assertions across 13 files + 15 Node tests.**
- Four guard-mutation checks: lifecycle active guard, Postcheck hard gate, revert source
  identity, and textual credential redaction.

### Verified

- `node --test "test/*.test.mjs"`: 15/15 pass.
- `pwsh -File test/ps/Run-All.ps1`: 13/13 files, 893/893 assertions, exit 0.
- Package dry-run and tarball inspection: `0.1.2-rc.2`, 24 entries, no `test/` or debug
  residue. Candidate tarball SHA-256:
  `0EBE23A522C6A708BB225E8626F6B4EE3E6F3BE0D51F235B548D5644C8F50B93` (the final
  documentation-bearing artifact is re-checked at delivery; this hash names the code
  candidate used for the following Web run).
- DSH Web profile (backup `20261026-072202-web`): candidate installed with 24/24 files
  hash-identical. RPC session `session-9ff38b8c-275c-4b8b-bb6b-c540d4cc502a` listed
  `dsh-auto-upgrade` (`modelInvocable=true`) and `dsh-auto-upgrade-apply`
  (`modelInvocable=false`). A read-only prompt produced
  `reports/20261026-073700-317-scan.{json,md}`: `ok=true`, `status=completed`,
  `phase=SCANNED`, `gatesOk=true`, dump gate exit 0 / 0 warnings / 444 ms, snapshot
  `web.20261026-073700-6380561f` (6 files), 16 new journal entries, state `IDLE` with no
  active transaction.
- This Web evidence is a scan, not a production switch. No real Verify/Switch/Commit/Revert
  was executed; that remains gated on item-by-item producer approval.
- **Later update (2026-10-26):** after explicit item-by-item producer approval, real Web
  transactions were executed with this release: T1 upgraded `clearai-dsh 0.5.6 → 0.5.7` and
  committed; independent T2 reverted it to `0.5.6` and committed. Both Postchecks passed, T1
  history remained unchanged, and the final state was IDLE. The full paths and hashes are in
  [docs/WEB-REAL-TRANSACTION-20261026.md](docs/WEB-REAL-TRANSACTION-20261026.md). The earlier
  sentence describes the artifact scan run before that approval.

## [0.1.2-rc.1] - 2026-10-26

Small feature release: the transaction manifest has one explicit lifecycle owner, Postcheck
writes machine evidence that Commit must validate, and a committed upgrade can be reverted
through a new independent transaction without rewriting history. The single-plugin Web
route remains the only supported production surface; tool-level A/B is still outstanding.

### Added

- **Single-active transaction lifecycle.** Verify refuses to start while any non-terminal or
  corrupt transaction exists; Confirm/Postcheck/Commit/Rollback/Restore validate the current
  owner before any record or directory write. Historical terminal records remain unlimited.
- **Postcheck attestation v1.** A post-promotion probe writes immutable machine evidence under
  `auto-upgrade/attestations/<txn>/` plus raw evidence, bound to txnId/profile/scene/live
  ownership/suite/host executable/version; the transaction stores path and SHA-256.
- **Commit health hard gate.** `passed` evidence is required; missing, failed, interrupted,
  stale, wrong-scene, wrong-txn or hash-tampered evidence exits 2 without changing phase.
  `-Postcheck` can now run standalone on a promoted transaction, so an interrupted probe can
  be retried; successful evidence grants Commit eligibility but does not auto-commit.
- **Committed revert as an independent transaction.** `Invoke-AutoUpgradeRevert.ps1`
  validates the committed source and creates a new `kind=revert` / `revertOf` transaction.
  T1 remains immutable; T2's candidate is T1's original, current live becomes T2's recovery
  and redo source, and T2 reuses the normal DryRun/Confirm/Postcheck/Commit path.
- **Real fault injection and guard mutation tests.** Real child processes are killed after a
  promote intent, after the first/second promote rename, after the first rollback rename and
  during Postcheck; recovery runs in a second process from START-HERE. Three critical guards
  are deleted in temporary copies and their focused suites must turn red.
- **Orphan attestation retention.** Evidence whose transaction record no longer exists is
  removed only under the existing no-active/no-corrupt window; deletions are journalled.

### Changed

- Transaction schema is **v5** with `kind`, `revertOf`, `revertSource` and `attestations[]`.
  The reader accepts v4: missing `kind` means upgrade and no attestations means Postcheck
  `notRun`; v4 promoted records may attach new health evidence rather than being forced to
  manual recovery solely because of their version.
- Gate evidence and Postcheck attestations record the actual host executable plus resolved
  host version; human reports remain redacted views.
- Switch's action grammar accepts `-Postcheck` alone or with `-Confirm`; all other action
  combinations remain rejected before lock/write.
- README and apply runbook now require Postcheck before Commit and describe independent
  committed-revert.

### Fixed

- A newer active owner can no longer be overwritten by a second Verify, and an older
  non-terminal transaction can no longer commit/rollback after ownership moved.
- Scan reports `multiple-active-transactions` in ATTENTION mode instead of silently choosing
  one owner and clearing the entry.
- Terminal entry/active repairs remain idempotent while non-terminal mutations now fail closed
  before touching live or the transaction record.

### Tests

- **755 PowerShell assertions across 13 files + 15 Node tests.**
- New suites: Lifecycle (29), Evidence (41), Revert (38), Kill (47), Mutation (6).
- Existing Workflow/Transaction tests were updated to carry real Postcheck evidence before
  Commit, and failed transactions are cleaned before the next Verify under the one-active rule.

### Verified

- Release artifact `dsh-auto-upgrade-0.1.2-rc.1.tgz`: 24 files. The final SHA-256 is recorded
  in the machine delivery evidence outside the tarball (the changelog cannot hash itself).
- Web profile: bundle installed with 24/24 packaged files byte-identical, 10/10 deployed
  executor files identical, and executor stamp
  `0.1.2-rc.1 b7f546a8c5131b662ec65661225069625f2a055218d709f54f82dfddc97aff3f`.
  RPC sessions `session-a1a796ba-…`, `session-04f60f7f-…` and `session-6b05d705-…`
  confirmed both skills (`apply` still not model-invocable); three read-only scans returned
  `ok=true`, `gatesOk=true`, 6 pending and no real home path.
- Real Web engineering rehearsal on `clearai-dsh 0.5.6 → 0.5.7`:
  T1 `web-20261026031834-c16f4b` verified, promoted, Postcheck passed (HTTP 401 alive,
  39621 ms), normal Web host served HTTP 200 with `__DSH_BOOT__`, scan reported installed
  0.5.7, then Commit. T1 record SHA-256
  `F7A0E98F9DC21DFEB5349BF0C4EC192FFBE527A919523EF971729219C7998213`.
- Committed revert: T2 `web-20261026032243-964a5f` (`kind=revert`, `revertOf=T1`) was
  created without rewriting T1; Postcheck passed (HTTP 401 alive, 38743 ms), normal Web host
  served HTTP 200 with `__DSH_BOOT__`, RPC scan reported installed 0.5.6, then Commit.
  T1 remained byte-identical after T2 commit; T2 attestation SHA-256
  `9c0780923745d09b4aeeea8a97363d64698aa3256eeafa27f707b71a8f5113e4`.
- Desktop profile: rc.1 installed with 24/24 files matching; `include:auto-upgrade-skill`
  remained `disabled: true`. No real Desktop transaction was executed.
- `plugin_check` reported only the pre-existing unrelated `dsh-excel-chat` compatibility
  findings in both profiles.
- No `git push`, tag or producer acceptance is part of this release yet.

## [0.1.1-rc.7] - 2026-10-25

Quality-only release: the candidate that is promoted now carries a proof over its actual
files, the persisted evidence is bound to its transaction, privacy redaction covers
structured values, and every “success” path agrees with its exit code and journal.

### Fixed

- **The verified candidate now includes its code.** Transaction schema v4 adds
  `candidate-content-v1`, a deterministic digest over every physical file under the staged
  profile (including `node_modules`; reparse points are recorded, not followed). DryRun and
  Confirm recompute it before touching live, so editing only plugin JavaScript after Verify
  is refused.
- **Evidence and paths are bound to the current transaction.** One validator checks report
  schema, `txnId`, profile and readiness in both the finalizer and planner. Switch/Restore
  reject a copied home whose transaction record still points at another installation.
- **Structured credentials no longer survive redaction.** Sensitive dictionary/PSObject keys
  such as `token`, `clientSecret` and `password` are replaced wholesale; quoted JSON keys and
  user paths at end-of-text are covered. Tests now use real dummy secrets instead of
  asserting against an input that was already redacted.
- **Dump success requires YAML shape.** Exit 0 with empty, garbage or mapping output fails;
  a non-empty top-level YAML sequence is required. The host serializer remains the authority
  for YAML semantics; the gate only rejects the failure modes that could make an error shim
  look healthy.
- **Boot evidence cannot pass after the process exits.** Liveness is checked after the final
  drain even when `SettleSeconds=0`. A process-start failure no longer masks the original
  error while cleaning temp files.
- **Scan/CLI truthfulness.** Zero scannable profiles exits 3 and journals `scan.end.ok=false`;
  `state.attention` is cleared after corruption is repaired. Verify returns 1 for unexpected
  errors while install/shape failures remain 2. Failed verification Markdown says `failed`,
  not `pending`.
- **Terminal retries repair their state.** Switch and Restore share an owner-aware terminal
  finalizer; a repeated Rollback repairs entry/active ownership, and a Commit repair reports
  `changed=true` when it actually writes.
- **Journal sequence survives damaged tails.** Append reads the maximum valid historical
  `seq` instead of trusting the last line, preventing duplicated or regressed audit IDs.
- **Evidence retention is bounded.** After a successful scan, old snapshots (5 per profile),
  report JSON/MD pairs (30) and scan baselines (30 per profile) are removed under the lock,
  with every deletion journalled. Cleanup is suspended while any transaction is active or
  corrupt, and malformed artifact names are left untouched.

### Changed

- Transaction schema is **v4**. rc.6 transactions must be finished or restored before
  installing rc.7; they cannot be promoted because they lack a candidate-content proof.
- `Add-JournalEntry` now derives the next sequence from all valid records.
- The dump-gate contract is documented as “non-empty top-level YAML sequence”, not a second
  YAML semantic parser.

### Tests

- 586 PowerShell assertions across 8 files, plus 15 Node tests.
- New coverage includes candidate-code tamper refusal, foreign evidence and copied-home
  refusal, structured/JSON/end-of-text redaction, three malformed dump shapes, post-probe
  exit, no-profile exit/journal state, repaired attention state, retention limits and active
  transaction suspension, default pnpm success E2E, Commit repair `changed`, and packed
  artifact contents.

### Verified

- Final artifact `dsh-auto-upgrade-0.1.1-rc.7.tgz`: 22 files; its SHA-256 is recorded in the
  delivery report outside the tarball so the changelog does not hash itself.
- Web profile: rc.7 installed; 21/22 files byte-identical and `package.json` semantically
  identical after pnpm key normalization. Deployed executor stamp
  `0.1.1-rc.7 2acc2af…`; all 8 executor files matched source.
- Web real-machine RPC `session-bb65752d-684d-4d77-b7ac-198d5ff443a6`: both skills present
  (`dsh-auto-upgrade` model-invocable, apply not model-invocable); read-only scan
  `20261025-230111-655-scan.md` returned `ok=true`, `gatesOk=true`, 6 pending, 1202 ms.
  Report contained no real home, username or repository path. Retention left 30 report
  groups and 5 web snapshots.
- Desktop profile: rc.7 installed and then disabled (`include:auto-upgrade-skill=enabled:false`);
  21/22 files matched with the same `package.json` normalization. No real Desktop transaction
  was executed.
- `plugin_check` reported only the pre-existing unrelated `dsh-excel-chat` compatibility
  finding.
- No `git push` or tag is part of this release until the producer explicitly approves it.

## [0.1.1-rc.6] - 2026-10-25

Quality-only release: the existing single-plugin loop is made trustworthy under postcheck,
runtime settings writes, evidence crashes and process-tree cleanup. No A/B, body-upgrade,
dual-end, self-update or UI surface was added.

### Fixed

- **`-Postcheck` now actually executes.** PowerShell variables are case-insensitive, so the
  previous `$postcheck` result variable overwrote the `[switch]$Postcheck` input and made the
  whole postcheck branch dead. The result is now `$postcheckResult`, with CLI regressions for
  success and marker failure.
- **Transaction ownership is phase-aware.** Schema v3 stores both the strict pre-promotion
  manifest fingerprint and a post-activation ownership fingerprint that excludes host-written
  runtime state such as `settings.yaml`. A successful postcheck or normal host boot no longer
  makes Commit/Rollback report a false stale transaction, while pre-promotion config edits and
  post-activation package/patch edits still fail closed.
- **Interrupted rollback cannot restore unverified quarantine.** The `rolling-back` + missing
  live branch now requires complete fingerprints and a matching quarantine ownership hash;
  stale or legacy records become `manual` with zero renames.
- **Verification evidence is published in two stages.** The report starts pending, the
  transaction is finalized, then the final report hash is bound back. The promotion planner
  validates both transaction readiness and report content, so a crash can leave pending or
  hash-mismatch evidence but can never publish `ready=true` for an unready transaction.
- **Optional output failure no longer rewrites transaction state.** `-OutputPath` errors are
  reported as structured `outputError` with exit code 1 while stdout remains available and a
  verified transaction/entry is left intact. A committed record whose entry write failed now
  directs the caller to idempotent `-Commit` retry instead of a Restore path that must refuse.
- **Executor deployment verifies the target, not only the stamp.** Mount compares source and
  target file trees, repairs missing/modified files, removes retired files via a staging
  mirror and writes the stamp only after successful replacement.
- **Gate processes use per-process environment and a Windows job object.** `BootTimeoutMs`
  now bounds URL discovery, HTTP probing and settling together; stdout/stderr are read
  incrementally with bounded tails; closing the job kills children left behind when a launcher
  exits. The parent PowerShell environment is no longer mutated.
- **Redaction covers URL userinfo, spaced user paths and state metadata.** `https://user:secret@…`
  becomes `[REDACTED]@…`, foreign `Users`/`home` segments with spaces are removed, and
  `state.json.lastReport` stores `$DSH_HOME/...` instead of an absolute path.
- **Spec classification and SemVer parsing share one grammar.** `1.x`, `1.2.x` and hyphen
  ranges are valid npm specs; full versions reject leading-zero or empty identifiers;
  arbitrarily long numeric prerelease identifiers compare without int64 overflow.

### Changed

- Transaction schema is **v3**. An in-flight or failed rc.4/rc.5 transaction has no ownership
  fingerprint and is never used for automatic live-touching Commit/Rollback; finish or restore
  it before installing rc.6.
- Candidate report schema is **v3** and uses pending → final publication.
- `BootTimeoutMs` is now the budget for the **whole** boot gate, not only URL discovery.

### Verified

- DSH Web RPC session `session-315eaac9-58c5-4759-9a7b-02a4c465c922` executed the
  verification runbook: 8/8 PowerShell files passed with 529 assertions, Node passed 14/14,
  the deployed stamp was `0.1.1-rc.6 04d4503c…`, deployed and repository Gates modules had
  the same SHA-256, and a deployed read-only scan returned `ok=true`, `gatesOk=true`,
  `phase=SCANNED`, `pending=6`, 1266 ms. Evidence:
  `$DSH_HOME/auto-upgrade/reports/web-rc6-session-evidence.json`.
- The Web session remained read-only: no real-profile Verify/Switch/Restore was executed and
  no host was restarted. The postcheck success/failure and committed-retry paths are covered
  by the hermetic `Workflow.Tests.ps1` CLI cases.
- `plugin_check` reported no problem for this bundle; its one finding belongs to the unrelated
  installed `dsh-excel-chat` package.

### Tests

- 529 PowerShell assertions across 8 files, plus 14 Node tests.

### Packaging

- `dsh-auto-upgrade-0.1.1-rc.6.tgz`: 22 files (final SHA-256 is recorded in the
  development plan and delivery report, outside the tarball).
- Web profile: installed from the tarball; 22/22 packaged files matched, profile
  `cordis.patch.yml` unchanged. Installation reported only the pre-existing unrelated
  `billion-context-dsh` compatibility warning.
- Desktop profile: installed through `plugin_manager` (`application=applied`); 22/22 files
  matched, profile `cordis.patch.yml` unchanged, deployed executor stamp is
  `0.1.1-rc.6 04d4503c…`, and deployed Scan/Gates hashes match the source tree.

## [0.1.1-rc.5] - 2026-10-25

Quality-only release: transaction ownership, evidence truthfulness and report privacy are
now fail-closed. No A/B, dual-end or self-update surface was added.

### Fixed

- **A transaction now proves which live profile it owns.** Schema-v2 records store
  base/candidate `manifest-v1` fingerprints; DryRun/Confirm, first Commit and activated
  Rollback recompute them before touching live. A stale transaction is refused with zero
  renames instead of moving a newer live directory.
- **Scan no longer erases active recovery state.** Scan merges `lastScan*` into state and
  leaves a non-terminal transaction's entry/owner intact; only when no active transaction
  remains does it publish an IDLE entry. Entry writes are compare-and-guarded, so an old
  transaction cannot overwrite or clear a newer one. A committed retry is an idempotent
  no-op and reports `changed=false`.
- **Planner and inputs fail closed.** Promotion requires schema v2 plus explicit
  `evidenceComplete=true`, `readyToPromote=true`, a re-hashed on-disk verification report,
  and an unused quarantine target. Entry into `verified` is only possible through the
  finalizer. Profile names are validated as one path segment before snapshots or baselines
  are derived.
- **Corrupt transaction records are not treated as “nothing active”.** Inventory returns
  corrupt paths; Scan enters `ATTENTION`, preserves the existing recovery entry, and adds a
  pending item instead of publishing IDLE. Entry ownership also refuses unowned writes while
  a corrupt record exists.
- **Candidate identity is frozen after all gates.** A host that writes `settings.yaml` or a
  lock manifest during boot no longer produces a verified candidate that Switch immediately
  rejects as stale; the finalizer rechecks the current candidate fingerprint.
- **Restore repairs a failed terminal entry write.** A repeated Restore with this transaction
  still owning `activeTransaction` rewrites the rolled-back entry, clears the owner and
  reports `changed=true`; an older transaction still cannot overwrite a newer owner.
- **CLI JSON is redacted like reports.** Scan/Verify/Switch/Restore stdout and `-OutputPath`
  now pass through the same safe projection; report paths appear as `$DSH_HOME/...`.
- **Same-version repacks redeploy the executors.** The deployment stamp is now
  `version + SHA-256(scripts tree)`, not the version alone, so a rebuilt rc with changed
  scripts cannot silently leave the previous executor copy running.
- **Candidate identity is checked, not assumed.** Verify requires `Plugin` and `Spec` even
  with `SkipInstall`, checks the installed package name/version, exact/range SemVer and
  source-spec mapping, and rejects moving dist-tags such as `latest`.
- **Rollback no longer widens the missing-live window.** After `live -> discarded`, the
  original is restored before non-essential tx/journal writes. Persistence failures after a
  physical rollback are reported as such, with `changed=true` and the actual disk phase.
- **Reports and journals redact before persistence.** Custom `$DSH_HOME`, user-home paths,
  temp roots, credential-like values and URL query secrets are projected to placeholders or
  `[REDACTED]`; internal transaction records retain the real paths needed for recovery.
- **Verification reports are consistent.** Failed gates no longer claim
  `verificationLevel=verified/rehearsed`; successful reports bind their JSON hash to the
  transaction and carry explicit `finalized/evidenceComplete/readyToPromote` fields.
- **Scan has one structured output path.** Success, lock-busy and failure all write stdout
  and `-OutputPath`; a malformed profile cannot leave a stale output file behind.

### Changed

- **`-SkipInstall` without `-Plugin/-Spec` is no longer promotable input.** It is rejected;
  rehearsal evidence must still name the candidate target.
- `Set-AutoUpgradePhase` no longer accepts `verified`; use
  `Complete-AutoUpgradeVerification` after the report and entry are written.
- Scan reports and baselines now use `$DSH_HOME` placeholders for machine paths.

### Verified

- Web: rc.5 installed with 22/22 packaged files matching; a Web RPC session confirmed both
  skills (`apply` still not model-invocable) and an agent-run read-only scan finished in
  981 ms with `gatesOk=true`, 6 pending items and no real home path in report JSON/Markdown.
- Web real transaction: `clearai-dsh` 0.5.6→0.5.7 Verify passed in 43.7 s (dump+boot), the
  promoted host answered 401 (alive), Scan beside the promoted transaction preserved active
  entry/owner, and Restore returned the profile to 0.5.6 with `phase=rolled-back` and no
  active transaction.
- Desktop: rc.5 bundle installed via `plugin_manager` (`application=applied`), 22/22 files
  matched, patch unchanged, deployed executor stamp rc.5. Desktop restart and producer
  acceptance remain outstanding.

### Tests

- 460 PowerShell assertions across 8 files, plus 13 Node tests.
- New regressions cover stale Confirm/Commit/Rollback, scan-beside-active, entry ownership
  with missing state, profile traversal, explicit planner fields, quarantine preflight,
  report-hash refusal, deleted/tampered reports, corrupt transaction inventory, gate-written
  candidate manifests, restore retry after an entry failure, wrong installed versions,
  moving tags, both rollback persistence failure points, truthful restore failure results,
  and stdout/OutputPath/report/journal redaction.

## [0.1.1-rc.4] - 2026-10-25

Quality-only release: no new product surface. The transaction, switch CLI and verification
lifecycle now fail closed under interruption and malformed input instead of trusting a
recorded phase or a test-only shortcut.

### Fixed

- **Rollback is now recoverable after either rename.** A durable `rolling-back` intent and
  a stable `discarded` evidence path are written before live is touched. Recovery recognises
  an interrupted rollback and converges it instead of reporting a physically restored
  profile as `manual`.
- **`rolled-back` now describes the filesystem, not the catch branch.** Promotion only
  writes that phase when live exists and quarantine is gone; ambiguous compensation becomes
  `failed` with recovery evidence.
- **Commit validates the activated shape for every phase.** Live and quarantine must exist
  and the candidate must be consumed. Retrying a persisted `committed` transaction is
  idempotent and repairs the entry/journal instead of throwing.
- **Exactly one Switch action is accepted.** `-DryRun -Rollback` and `-DryRun -Commit` are
  rejected before any lock or write. DryRun uses the same pure preflight as a real promotion,
  and every mutation holds the transaction lock. Terminal Restore no-ops no longer overwrite
  a newer active transaction in the entry file.
- **Candidate installs have a hard timeout.** A hung pnpm process is killed with its tree,
  the transaction becomes `failed`, and the lock is released. Gate start failures are returned
  as structured evidence instead of escaping.
- **Rehearsal is separated from promotable verification.** `-NoBoot` now produces phase
  `rehearsed` and `readyToPromote=false`; only a candidate with dump+boot evidence and fully
  written report/entry can be promoted. Candidate manifests and declared dependencies are
  checked before gates.
- **Unknown compatibility is classified.** `no-declaration`, `host-unknown`,
  `peer-unresolved` and `invalid-range` are distinct. Only missing declarations stay on
  `hold`; the rest enter pending with their reason. Gate evidence is projected through a
  privacy-safe field list instead of dropping timeout/duration diagnostics.
- **Registrar tests no longer touch the real DSH home.** Every `apply()` test uses a temporary
  home; an unknown skill candidate now raises instead of silently returning the first skill.
- Manifest names, test assertions and entry rendering are shared. Snapshots hash every
  allow-listed file, store bodies only up to 1 MiB, and expose the hash-only count. Report
  timestamps include milliseconds.

### Verified

- Web profile: rc.4 installed from the tarball; all 22 packaged files matched by SHA-256,
  `cordis.patch.yml` and workspace remained unchanged, and the mounted executors reported
  `0.1.1-rc.4`.
- Web RPC session: `skills/list` showed `dsh-auto-upgrade` model-invocable and
  `dsh-auto-upgrade-apply` with `modelInvocable=false`; a read-only scan produced report
  `20261025-172407-675-scan.md`, `gatesOk=true`, 6 pending items, 1026 ms, and journal
  seq 75–76 (`scan.start` / `scan.end`). No candidate, switch or restore was run.
- Desktop profile: installed through `plugin_manager` (`application: applied`); all 22
  packaged files matched by SHA-256, the live skill catalog gained `dsh-auto-upgrade`, and
  the deployed executor reported rc.4. A Desktop restart and producer acceptance remain
  outstanding.

### Tests

- 311 PowerShell assertions across 7 files (`test/ps/Run-All.ps1`), plus 12 Node tests.
- New regressions cover both promotion crash windows, both rollback crash windows, ambiguous
  compensation, commit-shape rejection and idempotent retry, every DryRun/action conflict,
  lock-busy exit contracts, install timeout and lock release, rehearsal non-promotability,
  candidate shape rejection, all four `unknown` kinds, explicit `.ps1` shim resolution,
  hash-only snapshots, test-home isolation and unknown candidates.

## [0.1.1-rc.3] - 2026-10-24

Hardening pass over the M0/M1 execution path. No new product surface: the fixes are
about making the existing transaction, gates and evidence trustworthy under interruption
and malformed input.

### Fixed

- **Every mutation now holds the transaction lock.** Confirm, rollback, commit and
  restore acquire `locks/upgrade.lock` and re-read the transaction inside it; a busy lock
  returns exit code 3 instead of racing directory renames.
- **Crash recovery uses the filesystem, not just `phase`.** `promoting` / `failed`
  transactions are recovered from live/candidate/quarantine presence. Interruption after
  the first or second rename is now idempotently recoverable; `Restore -DryRun` reports the
  same action the real run will take.
- **An activated candidate can no longer be mislabelled `rolled-back`.** If persistence
  fails after the second rename, the record converges on `promoted` and the original stays
  in quarantine for rollback.
- **Compatibility checks fail closed.** Unsupported or malformed ranges become `unknown`
  instead of `ok`; `~`, x-ranges, partial caret/tilde, OR sets and hyphen ranges are
  evaluated with DSH's prerelease semantics.
- **Scan uses the shared dump gate.** The duplicate implementation was removed; scans now
  inject the selected `DSH_HOME`, honour a timeout and fail with structured evidence.
- **Boot gate requires real evidence.** HTTP 200 needs `__DSH_BOOT__`, fatal activation
  logs fail the gate, and the boot is allowed to settle before being judged. HTTP 401
  remains a valid alive signal for cookie-authenticated Web.
- **Host version and peer resolution share one installation resolver.** A portable
  runtime under the scanned home wins over ambient global npm; volume checks use mount
  identity instead of comparing only `GetPathRoot`.
- **Recovery commands and entry-file state are current and valid.** Verify, switch,
  commit and rollback update `AUTO-UPGRADE-START-HERE.md`; generated commands use
  `$env:DSH_HOME`; the invalid `Invoke-AutoUpgradeVerify -Profiles` rollback hint is gone.
- The stale M0-only contract test now asserts the real mutation boundary: only Verify
  installs, and only into the candidate.

### Tests

- 220 PowerShell assertions across 7 files (`test/ps/Run-All.ps1`), plus 10 Node tests.
- Added regressions for lock contention, both promotion crash windows, activation
  persistence failure, failed-candidate restore, malformed ranges, explicit-home scans,
  gate timeouts, marker/fatal boot evidence, portable host resolution and entry-file state.
- SemVer evaluator differential-checked against the installed DSH host semantics over
  256 version/range cases with zero mismatches.
- Web profile installation and an autonomous **read-only** Web session scan were
  completed on 2026-10-25: 21 installed files hashed with zero mismatches; the agent
  session produced a `SCANNED` report and `scan.start` / `scan.end` journal entries in
  21.8 s. A real Verify → Switch transaction on Web and the Desktop install/acceptance
  were **not** performed; the offline suite is not a substitute for those steps.

## [0.1.1-rc.2] - 2026-10-24

First real-upgrade rehearsal on DSH Web: `clearai-dsh` 0.5.5 → 0.5.6, then
`@changfenhuang/dsh-genui` 0.13.0 → 0.14.0, one at a time. Both completed
verify → switch → commit, and the host booted healthy after each.

### Fixed

- **Candidate build no longer goes through `dsh plugin add`.** That command enforces the
  host compatibility gate and refused the *whole* install because an unrelated dependency
  (`billion-context-dsh`) is incompatible with 0.2.1 — so no candidate could ever be
  built for this profile. Verify now rewrites the candidate manifest and runs
  `pnpm install --ignore-scripts --prefer-offline` in the candidate profile, then lets
  the gates judge the result.
- **Gates resolve an executable shim.** `Get-Command dsh` returns `dsh.ps1` on this
  machine; handing a `.ps1` to `Start-Process` fails with "not a valid Win32 application".
  `Resolve-DshCommand` now prefers the sibling `dsh.cmd` / `dsh.exe`.
- `pnpm` is invoked through the runtime `pnpm.mjs` with node (hardening; the earlier npm
  `.ps1` shim turned out to be a red herring for the real failure above).
- **Executor scripts are deployed on mount.** The skills point at
  `$DSH_HOME/auto-upgrade/scripts/`, but nothing created that path — so on a fresh
  install the runbook's first command did not exist. `apply()` now copies the bundled
  `scripts/` there, version-stamped and best-effort, which also keeps the executors
  outside the package so a self-upgrade cannot delete the thing doing the upgrading.

### Verified

- Two sequential upgrades on Web, each committed only after the restarted host answered
  200 with the boot marker; `skills/list` still reports both auto-upgrade skills; the
  `clearai` preset creates a session; the scan reports the new versions.
- Self-upgrade of the bundle to `0.1.1-rc.2` on Web, after which the Web agent loaded the
  skill and ran the **deployed** executor (journal seq 65–66, new scan report).

## [0.1.1-rc.1] - 2026-10-18

Milestone M1: **candidate verification and a reversible switch**. No Web host was
touched for this release; the end-to-end path is exercised by an offline rehearsal.

### Added

- `AutoUpgrade.Transaction.psm1`: `created → staged → verified → promoting → promoted
  → committed` with a durable recovery-intent record written *before* the first rename,
  a same-volume guard, and compensation that puts the original back when the second
  rename fails. Nothing is deleted: displaced directories move under
  `quarantine/<txnId>/`, so an interrupted promotion leaves evidence, not a hole.
- `AutoUpgrade.Gates.psm1`: the bundle-layer dump gate (`--dump-default-config`, exit
  code + `patch: entry … not found` warnings) and the isolated boot gate (port 0, parse
  the printed URL, probe HTTP, treat 401 as alive, kill the whole process tree, timeouts).
- `Invoke-AutoUpgradeVerify.ps1`: snapshot, isolated candidate home, install the
  requested spec there, run both gates, write a verify report. Production untouched.
- `Invoke-AutoUpgradeSwitch.ps1`: `-DryRun` preview, `-Confirm` promotion, optional
  `-Postcheck` with automatic rollback, `-Rollback`, `-Commit`.
- `Restore-AutoUpgrade.ps1`: roll back a promoted transaction or abort a staged one;
  idempotent, finds the latest transaction when no id is given.
- Tests: 136 PowerShell assertions (core, artifacts, gates, transaction, rehearsal)
  and 9 node tests; the rehearsal drives verify → switch → restore against a throwaway
  home with a stub `dsh`.

### Changed

- `Get-ShortHash` accepts lengths 6–64 (transaction ids use 6 hex characters).

### Known limits

- **Web real-machine verification deferred** at the producer's request until a real
  plugin upgrade arises; M1 is verified by the offline rehearsal and the gate tests.
- The A/B layer is currently composition-level (gates + evidence). Tool-level probe
  diffs need a session and move to M2.

## [0.1.0-rc.1] - 2026-10-18

First milestone (M0): **read-only scan**. Nothing is installed, switched or edited.

### Added

- Bundle layer with a single `insert` row (`auto-upgrade-skill`) and a ~60-line skill
  registrar that imports nothing from `@deepseek-ai/*` and registers rank 600.
- Two skills: `dsh-auto-upgrade` (model + user invocable, judging runbook) and
  `dsh-auto-upgrade-apply` (user only, `modelInvocable: false`).
- `Invoke-AutoUpgradeScan.ps1`: per-profile dependency classification
  (npm / file / link / git / unknown), engine and `@deepseek-ai/dsh-*` peer resolution
  against the shipped host versions, bundle-layer gate (`--dump-default-config`),
  snapshot, baseline, Markdown + JSON report, root entry file, journal, single-instance lock.
- `AutoUpgrade.Core.psm1`: canonical JSON, short hashes, semver parse/compare/ranges,
  spec classification, append-only journal with torn-line tolerance, lock, atomic write.
- `AutoUpgrade.Artifacts.psm1`: allowlisted profile snapshots (live config only, never
  `*.bak-*`), integrity verification, report renderer, entry-file writer.
- Tests: 9 node tests (registrar + package invariants) and 73 PowerShell assertions
  (core + artifacts), both dependency-free.
- Documentation: requirements v0.2 (HTML), development plan, collaboration norms,
  bilingual README.

### Known limits

- Apply, promote, rollback and candidate verification are not implemented yet (M1).
- `-Online` lookups are opt-in and only cover npm dist-tags.
- Skill visibility requires one host restart after install.

