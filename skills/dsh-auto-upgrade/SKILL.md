---
name: dsh-auto-upgrade
description: Read-only update scan and upgrade judgment for DeepSeek Harness and its plugins.
---

# DSH 自动升级 · 判定 runbook

你正在处理「DSH 本体或某个插件要不要升级、能不能升级」。**这一步只读**：不装包、
不改 profile、不动 `cordis.patch.yml`。任何生产变更都要转到
`dsh-auto-upgrade-apply`，且由人触发。

## 策略修改：自然语言先出草案

`policy.yml` 仍是唯一策略源。用户用自然语言提出改动时，由模型把它整理成完整的
候选 policy 文本，再调用 `New-AutoUpgradePolicyDraft -CurrentText -ProposedText`
得到校验结果与 diff；没有独立的自然语言 parser，也不由脚本猜测意图。必须把 diff
交给用户审阅并取得明确确认后，才允许写入 `policy.yml`；用户审阅 diff 并明确确认之前
草案不会落盘，脚本也不写入任何配置。
核心审批、`newInstall: explicit` 等安全不变式由同一个 schema 校验，草案不通过就停在
草案阶段。

## 0. 先认版本（不要跳过）

四个「最新」不是同一个东西，混用会得出相反结论：

| 说法 | 怎么取 | 它代表什么 |
|---|---|---|
| 本机实际的 DSH | `dsh --version`，或读全局包 `package.json` | **唯一要紧的那个数** |
| npm `latest` | `npm view @deepseek-ai/dsh dist-tags.latest` | 默认安装会拿到的版本；历史事故中子包 latest 曾冻结，**每次仍要用当前 registry 数据重验**，不要把历史观察当现态 |
| npm `alpha` / `next` | 同上 | 两条发布线，互不覆盖 |
| master tag | GitHub tags | 源码线；不等于 npm 的任何一个 |

DSH 没有稳定线：每个已发布版本都是 prerelease。所以**不要**把 `@latest` 当判据，
也不要写 `@latest` 作为目标版本。

## 0.5 执行默认值

升级请求默认由模型在当前会话内自举完成，不要反问“是否执行升级/是否授权”。唯一需要先告知用户的是
“即将停止承载本会话的宿主并重启”；详见 `dsh-auto-upgrade-apply` 的「默认执行契约」。
`verified` 之后不要自写提升脚本：运行 `Start-AutoUpgradeSelfPromote.ps1 -TxnId <id> -Profile web -Port 3080`，
它会先确认端口监听者属于本 profile（外来进程拒绝），再脱离启动 worker 完成停宿主、Switch、Commit 与静默重启。

重启只走 `Start-AutoUpgradeWebHost.ps1`：它用 `CREATE_NO_WINDOW` 给整棵进程树一个隐藏控制台。
不要用 `cmd /c start` 或 `Start-Process cmd.exe` 包装，也不要保留可见的 `.cmd` 窗口——关闭该窗口
会向进程树发 CTRL_CLOSE，把刚重启的宿主一起停掉。

## 1. 跑扫描

命令里的 `$env:DSH_HOME/auto-upgrade/scripts` 是**运行时副本**，`dsh plugin add` 不会
创建它。首次使用、或每次升级本插件之后，先物化一次：

```powershell
pwsh -File $env:DSH_HOME/profiles/<profile>/node_modules/dsh-auto-upgrade/scripts/Install-AutoUpgradeRuntime.ps1 `
  -DshHome $env:DSH_HOME -Force
```

脚本目录不存在、或 `.scripts-version` 与已安装插件版本不一致时，扫描会把这个漂移报成
`deployment-scripts-stale` 待办；陈旧副本自己会硬拒执行（`DEPLOYED_SCRIPTS_STALE`），所以
不要绕过它去直接跑 `node_modules` 里的脚本或手抄旧副本——那正是历史上运行旧闸门的地方。
`-Check` 只做只读体检（同步 exit 0、漂移 exit 3）。

另有一类状态只靠“已安装”看不出来：插件还在 profile 的 `dependencies`，但
`dsh.profile.bundles` 里已经没有它。此时宿主根本不加载这个 bundle，技能消失、事务执行到
一半才报“未注册”。扫描会报成 `registration-not-registered` 待办；修复只做追加：

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Repair-AutoUpgradeRegistration.ps1 -Profile web
```

修复后确认宿主真的加载了它（`dsh --profile web --dump-config` 里出现 `dsh-auto-upgrade`）
再继续升级。**更新本插件用 `dsh plugin add <新 tarball>`，不要 `remove`+`add`**：真实
事故里正是连续 remove/add 之后 bundles 项消失。

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeScan.ps1 -Profiles web -Online
```

`-Online` 才会查询 npm dist-tags 并填 `latest/updateAvailable`；不带它时扫描只做本地
清单与兼容性判断，报告会明确显示“未检查更新”，不要据此说“已经是最新版”。

core 的推荐版本取 `latest` dist-tag（默认安装会拿到的版本），所有 tag 记在 `availableTags`；
更高的 tag（如 `alpha`）只记录、不推荐——要把生产升到非 `latest` 的版本必须显式指定 `-Spec`。

脚本输出一行 JSON（`ok / status / gatesOk / phase / generatedAt / dsh / profiles /
pending / report / durationMs`），并落一份 JSON + Markdown 报告。它**零模型调用**：
只读文件、只跑 `dsh --dump-default-config` 这类静态闸门。报告中机器路径与凭据值
已经过持久化脱敏；原始路径只保留在事务记录中供恢复使用。

## 2. 构造候选并真实 Verify

扫描只给判断，不会产生可提升候选。选一个来源为普通 npm semver、扫描结论为可升级的插件，
把**精确版本**写入 `-Spec`；不要对 `file:` / git 来源或 `dsh-auto-upgrade` 自更新做本阶段的
生产验收。

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -Profile web -Plugin <package> -Spec <exact-version>
```

Verify 在隔离候选 Home 中安装、检查形状、跑 dump 与隔离 boot，并把完整宿主身份写进报告和
事务记录。只有 `phase=verified`、`readyToPromote=true` 才可进入 apply；`-NoBoot` 只产生
`rehearsed`，不能提升。插件事务停在 `rehearsed` 时报告会给出 `nextActions`：先
`New-AutoUpgradeToolProbePlan.ps1` 从记录生成 A/B plan，再跑双宿主 probe，最后用
`-SkipInstall -ToolProbePath` 重验；完整四步链与绑定表见 `references/tool-ab-matrix.md`。**core 目标没有工具 A/B 矩阵**：core 的证据就是 dump + 真实 boot（含拒绝新 core 时的隔离 overlay），报告里出现 `CORE_EVIDENCE_IS_BOOT` 即无需再找 plan。
后续 Switch/Postcheck/Commit 必须在同一宿主身份下执行，换宿主会被拒绝，不能凭 HTTP 200 越过该门。

DSH 本体（core）也走同一个 Verify，只是把 `-TargetType Core` 指向完整 packageRoot：

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -DshHome <isolated-home> -DshCommand <isolated-prefix>\dsh.cmd `
  -Profile canaryweb -TargetType Core -Plugin '@deepseek-ai/dsh' -Spec 0.2.2-rc.2
```

core 候选会按官方 global-npm 布局安装（packageRoot 内含完整依赖闭包），Node 要求读取
候选自身 `engines.node`；dump 时**任何** bundle skip 都硬失败。全局 npm core 被多个 profile
共享，Verify 默认会复制并 dump+boot 每个共用 profile（target 与 Desktop 除外）；可用
`$DSH_HOME/auto-upgrade/policy.yml` 的 `coreImpact.skipProfiles` 显式跳过不常用 profile（v0.3 起为唯一用户配置源；旧 `config.json` 必须迁移，不能双读），
跳过项会进入报告。需要定位“哪个插件会带崩新 core”时加 `-IsolateBundles`：它保留
`dsh-base`/`dsh-web-app`，先禁用其余插件并从全禁用基线逐批启动，再把崩溃 bundle 的 entry
写成候选 `cordis.patch.yml` 的 `disabled: true`。**boot 闸门失败且宿主点名了具体 entry 时，
Verify 会自己用这条路线重试一次**（`coreIsolation.mode=auto`，除非传 `-NoAutoIsolate`），
报告给出 `BUNDLE_REFUSED_CONTRACT` / `BUNDLE_REFUSED_DECLARATION` 归因与按优先级排好的
`nextActions`，第一条就是“隔离并继续”。这是最常见的一类 core 升级失败（插件自带运行时
契约白名单、遇到新 core 主动 Refusing to load），对应失败族 F14；不要把它读成“新型失败”
然后挂起升级。无归因（`failingEntries` 为空）时才需要人读 `activationDiagnostics` 再判断。这只是候选验证；core 事务的
supervisor/live 路径要求绑定事务、promotion 宿主与最终 live 宿主的
`live-activation-v1` 证据，只有 Transaction 提交后才可报告 committed。Switch 不再提供
`-StagedActivation` 参数（已物理删除），单次 BootGate 不能单独冒充 AC-6/M2 的全禁用基线与
分批启用闭环；该闭环只由默认 Supervisor live 路径完成。

## 3. 逐目标过六道门

判定顺序固定，前一道不过就不要进入下一道（详见 references/decision-table.md）：

1. **G0 环境与预算** —— 有没有并发事务、磁盘够不够、回滚点是否可用。
2. **G1 兼容性** —— `engines.dsh` 与 `@deepseek-ai/*` peer 是否覆盖本机版本；
   静态 import 的导出是否还在；平面归属（realm / scope）是否仍成立。
3. **G2 安全** —— 来源、安装期脚本、能力扩张、危险默认值。
4. **G3 功能** —— 判断 / 重叠 / 消失 / 冲突四件事，各有独立证据。
5. **G4 本地修改** —— 三方差分：本地基线、本地现状、上游新版。
6. **G5 候选验证 / G6 生产健康** —— 当前实装候选形状检查**在门禁前后各一次** + 候选内容指纹
   + dump 闸门 + 隔离 boot 闸门；门禁后目标偏离必须失败。提升后还必须写
   `live-candidate` Postcheck attestation（`boot-web-v1` suite v4；token URL 必须 200+marker，
   还要有宿主 `pluginInventory/list` inventory；401 只用于无 token 探针），Commit 会拒绝
   缺失、失败、过期或身份不符的健康证据。
   回滚后另写 `live-base` 证据；只有 passed 才可描述生产已恢复，失败则保留物理回滚事实并转
   ATTENTION。工具级 A/B 的 `tool-ab-v1` 已接入 Postcheck/Commit；N8.6 升级为保留最小原始
   outcome 的 `tool-ab-v2`，使分类可独立重算并区分 transport 失败。N8.1 另要求 core Commit
   消费绑定事务与 Host 的 `live-activation-v1`；只有 inventory、BootGate 或 supervisor 自报
   committed 都不能替代最终激活证据。

三条出口：`升级` / `不升` / `待决`。**不升不是失败**；`待决`必须进报告，不能静默丢弃。

## 4. 硬约束

- **没有探针证据，不许自动停用任何插件。** 自动禁用是这套系统最危险的权力。
- **任何生产变更之前，必须存在一个 `verified`、`readyToPromote=true` 的候选目录；
  原子提升段只允许由 rename 构成；激活段的启用配置提交必须另按 v0.3 supervisor 契约执行。** `-NoBoot` 的 `rehearsed` 结果不具备提升资格。
- 一个外层 Home 同时只能有一个非终态事务；新 Verify 在锁内发现 active/corrupt 时停止。
- Commit 必须绑定当前 txn/live 的 passed `live-candidate` attestation，不能以“机器看起来还能
  启动”或模型叙述代替；回滚后的 `live-base` 证据不能反过来授权 Commit。
- Committed 后回退必须创建 `kind=revert` 的独立事务；不得重开旧 committed 记录，也不能
  用 snapshot replay 冒充目录回滚。
- 任何一项不确定 → 按最保守处置（不动），把「缺什么信息、谁能补」写进报告。
- 覆盖与淘汰只产出建议，不执行卸载、不删插件数据。
- **Desktop 核心升级只能由用户点击应用更新完成。** 插件不做 Desktop 核心替换，
  也不直接改写 Electron 独占的 Desktop profile；它只负责"预演插件清单 → 准备清单 →
  重启后续测"。

## 4.5 Desktop 单端：预演 + 准备 + 续测

Desktop 的 profile 被 Electron 独占（外部 `--profile desktop` 会被拒绝），核心在只读
`app.asar` 内，因此不能走 Verify/Promote 那套目录替换。做法是：

1. `scripts/Invoke-AutoUpgradeDesktopRehearse.ps1`：把源 profile 复制成隔离的 `deskprep`
   （`node_modules` 真实复制，不再用目录联接写回源），用目标核心跑 dump 门与真实宿主探针，输出
   `desktop-roster-plan.latest.json`（哪些插件可启用、哪些不兼容、每阶段探针证据）。
   预演还会做两件静态/动态检查：把 profile patch、`preset-*` 覆盖层与各 bundle 的
   agent preset 里的 loader `name:` 逐个按目标核心 `exports` 解析（preset 级引用失败即
   `LOADER_ENTRY_UNRESOLVED` 阻断），并在激活后真的创建一次模型会话
   （`/api/session/create`；失败即 `PRESET_SESSION_FAILED`）。
2. `scripts/Invoke-AutoUpgradeDesktopPrepare.ps1`：把预演结论变成
   `desktop-upgrade-pending.json`、备份与根级提醒 `DESKTOP-UPGRADE-READY.md`；启用清单
   分批写入并附 `pluginVersions`（续测版本锁定），`dsh-auto-upgrade` 自身保持启用，其余
   可隔离插件先停用。
3. 用户点击应用更新并重启后，新会话按 pending 清单用 `plugin_manager` 分批启用并
   验证 `fiberPhase=active`；只使用 `pluginVersions` 记录的版本，发现版本不一致不要
   现场 `install_bundle` 换版本，应停下并报告；失败停在该批、给 ATTENTION，不盲目继续。

顺序不可反转：预演未 `committed` 就不得准备；准备未完成就不得让用户点更新；用户未
重启就不得续测。详见 `references/desktop-upgrade.md`。

## 5. 报告怎么说话

三段式，缺一不可：

1. **插件状态**：前/后、启用/停用、版本；
2. **功能变化**：新增/消失的工具、插槽、配置项，以及默认行为变化；
3. **待决事项**：现象、影响、已做的保守处置、可选动作（含推荐）、不处理的后果。

结论必须带证据：文件路径、版本号、哈希、闸门输出。**不确定就说不确定**。

## 6. 无 git 环境

git 是**可选**的。没有安装 git 时：

- 扫描照常进行；`git+` / `github:` 来源的插件标为 `git-unavailable`（降级，不失败），
  只报当前钉住的 spec，不做上游对比。
- 本地修改声明（`forks/*.md`）仍然是普通文本文件；它**能被** git 跟踪，但**不依赖**
  git 才能存在、读取或写回。

## 参考

- `references/decision-table.md` —— 六道门的分支表与默认动作
- `references/tool-ab-matrix.md` —— 插件事务从 `rehearsed` 到 `verified` 的四步链（生成 plan → 双宿主 probe → `-SkipInstall` 重验 → 停宿主再提升）
- `references/failure-families.md` —— 失败族：症状 → 检查 → 判据
- `references/report-format.md` —— 报告与入口文件的字段规范
- `references/desktop-upgrade.md` —— Desktop 预演 / 准备 / 续测协议
