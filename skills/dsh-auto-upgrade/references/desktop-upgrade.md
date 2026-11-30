# Desktop 升级准备与续测（单端 / 双端共用）

DSH Desktop 的 profile 由 Electron 应用独占：外部 `dsh --profile desktop` 会被拒绝，
核心又封在只读 `app.asar` 内。因此插件不执行 Desktop 核心升级，也不直接改写 Desktop
profile，而是**先把 Desktop 插件清单在隔离环境里预演一遍，再把结论变成"已准备好"的
清单**，由用户点击应用更新，重启后由新会话续测。

顺序不可反转：Web 单端 → 预演 → 准备 Desktop → 用户点更新 → 重启 → 续测。

## 0. 两个版本号别搞混

- **当前 Desktop 核心**：来自运行中的宿主，用 `plugin_manager.list_bundles` 读
  `@deepseek-ai/dsh-base` 的 `version`（或应用「关于」页）。扫描报告的
  `DSH 版本` 行指的是 **PATH 上的 CLI**，在 Desktop 机器上常常是另一个安装（例如
  npm 全局的 rc.5），不能当成 Desktop 应用的核心。
- **目标核心**：必须显式传给预演，例如 `-TargetCoreVersion 0.2.2-rc.5`。
  预演才会用这个版本跑 `--dump-config`，不要依赖默认值。

刚往 Desktop profile 里装过新版本插件时，**先重启一次应用**再开测试会话：运行中的宿主
用的是启动时载入的旧插件代码，文件更新不会替换进程里已加载的模块。

## 1. 预演（隔离，只读源 profile）

```powershell
pwsh -File scripts/Invoke-AutoUpgradeDesktopRehearse.ps1 `
  -DshHome $env:USERPROFILE\.dsh `
  -SourceProfile desktop `
  -TargetCoreVersion 0.2.2-rc.5
```

- 把源 profile 的 `package.json` / `cordis.patch.yml` 复制到隔离 `$DSH_HOME` 下的
  `deskprep`（临时名，禁用 `web` / `desktop`），`node_modules` 用目录联接指回源 profile。
- 用目标核心跑 `--dump-config` 得到组合结果，核心自带的 `skipping profile bundle "..."`
  行直接成为"不兼容"证据；随后起隔离宿主，走一遍
  全部停用 → 分批启用 → 每批 RPC 探针 → 汇总。
- 在起宿主之前，先把 profile patch、`preset-*` 覆盖层与各 bundle 的 agent preset 里的
  loader `name:` 逐个按目标核心 `exports` 解析：preset 级引用解析失败会让预演以
  `LOADER_ENTRY_UNRESOLVED` 直接阻断（宿主都不启动）。普通宿主层 patch 行只记为提示，
  因为那边由 boot 门禁兜底。
- 激活到 `committed` / `committed-degraded` 且宿主仍存活后，再真的创建一次模型会话
  （`/api/session/create`）；失败会把终态覆盖为 `PRESET_SESSION_FAILED`，避免出现
  "插件全部 active、但新会话起不来"。
- 产物：`desktop-rehearsal/<stamp>-roster-plan.json` / `.md`（含 `loaderRisks` /
  `sessionSmoke`），以及 `desktop-roster-plan.latest.json`。源 profile 一个字节都不改。
- 预演失败（`terminal` 不是 `committed` / `committed-degraded`）时不得进入准备阶段。

## 2. 准备（把结论变成 Desktop 侧清单）

```powershell
pwsh -File scripts/Invoke-AutoUpgradeDesktopPrepare.ps1 -DshHome $env:USERPROFILE\.dsh
```

产物（机器证据，位于 `$DSH_HOME/auto-upgrade/desktop-prepare/`）：

- `desktop-upgrade-pending.json`：目标核心版本、预演计划及其 sha256、备份位置、
  `disable[]`（升级前应停用的插件及原因）、`keptEnabled[]`（**故意保留启用**的服务提供方
  及原因）、`uncoveredEntries[]`（bundle 边界之外、停用清单覆盖不到的第三方条目）、
  `incompatible[]`（应长期停用）、`enableBatches[]`（重启后续测的分批启用清单，
  orchestrator 最后）、`entryIds`。
- `backup-<stamp>/package.json`、`cordis.patch.yml`、`backup.json`（sha256）。
- 根级提醒文件 `$DSH_HOME/DESKTOP-UPGRADE-READY.md`（同样内容会作为会话消息发给用户）。

`dsh-auto-upgrade` 自身**也进 `disable[]`**（FR-5.1 / AC-6：新核心首次启动不允许任何
第三方 bundle 一起上），`orchestratorStaysEnabled` 恒为 `false`。续测不依赖它保持启用：
重启后重新启用它，或直接用平台自带的 `plugin_manager` 逐批启用。

**`keptEnabled[]` 不是豁免，是平台依赖**：有些第三方 bundle 提供内置预设注入的服务
（`billion-context` 提供 `biliBasicCompactionPolicy`，被 `preset-standard` / `preset-ptc` /
`preset-minimal` / `preset-cordis` 注入）。停用它，四个预设全部停在
`pending (waiting for service: ...)`，重启后**一个新会话都建不出来**，续测直接死在这一步。
所以准备脚本会把这类提供方移出停用集合，并在清单和提醒文件里写明原因。若该提供方本身
没被预演证明可用，脚本会拒绝出清单并抛 `PRESET_SERVICE_DEPENDENCY_CONFLICT`——停用会
锁死预设、保留会炸首启，这种情况要人来决定，不要绕过。

`uncoveredEntries[]` 是诚实的边界：profile patch 里 `insert` 的条目（`ocr`、`mcp-*` 等）
不属于任何 bundle，停用清单够不着。想要“首启零第三方”，要么手工在 patch 里注释掉，要么
接受这些条目一起启用，并在完成报告里写明。

平台 bundle（`@deepseek-ai/dsh-base`、`@deepseek-ai/dsh-web-app`）不动。

## 3. 用户操作

1. 通过应用自身的更新入口升级 DSH Desktop，并重启。
2. 在新会话里说「继续完成 Desktop 升级」。

## 4. 续测（重启后的新会话）

模型读取 `desktop-upgrade-pending.json`，对每一批执行 `plugin_manager.set_plugin`
（`include:<entryId>`）启用，然后用 `plugin_manager.list_plugins` 验证该批全部
`fiberPhase = active`；某批失败就停在该批、给出 ATTENTION 报告，不盲目继续。

**仓库不提供 Electron adapter，这不是缺件**：Desktop 由 Electron 独占，插件无法在应用内
替换核心或驱动其重启。`Invoke-AutoUpgradeDesktopResume.ps1` 需要外部注入 adapter；没有
adapter 时，续测走平台自带的 `plugin_manager` 工具，这才是受支持路径。想知道 adapter 契约
长什么样（8 个 scriptblock：`GetLiveIdentity`、`GetEnabledSet`、`CommitEnabledSet`、
`StopHost`、`StartHost`、`ProbeHost`、`RollbackCore`、`DetectConcurrentHost`），跑：

```powershell
pwsh -File scripts/Invoke-AutoUpgradeDesktopResume.ps1 -ListAdapterContract
```

输出里 `shippedAdapter` 恒为 `null`，`manualPath` 描述逐批 `set_plugin` + `list_plugins` 的验证方式。
全部批次通过后输出完成报告：已启用清单、保持停用清单、失败清单、与预演结论的差异。

版本锁定：只使用清单 `pluginVersions` 记录的版本。发现已装版本与清单不一致时不要现场
`install_bundle` 换版本——现场换版本等于跳过预演；应停止并报告。真实 Desktop 验收里
`clearai-dsh` 从 0.5.5 被现场升到 0.6.0，随后因根级 `zod` 仍是 3.x 而报
`z.looseObject is not a function`，就是这一步的反例。

如需回退：按备份目录恢复 `package.json` / `cordis.patch.yml`，或把清单里的启用集合
全部停用。Desktop 核心升级只由应用更新完成，插件不改核心文件。

## 5. 已知高危模式：冻结的 preset 覆盖层

profile 里手抄一份 `preset-*`（例如 `preset-cordis`）意味着它不会随核心升级而更新：
它引用的 loader 名称可能在新核心里已被删除或改名。真实事故：一份 2026-10-03 从
`0.2.1-rc.2` 抄下的 `preset-cordis` 仍写着
`@deepseek-ai/dsh-tool-subagent-control/list-agents`，而 `0.2.2-rc.3` 的该包只导出
`.` / `./src/*` / `./package.json` / `./locale/*.json`；升级后所有插件 fiber 显示
active，但每个新会话都因 `agent-preset/invalid` 起不来，只能切 Web 兜底。预演现在
能静态拦住这种引用（`LOADER_ENTRY_UNRESOLVED`），但仍建议直接删掉冻结覆盖层、改用
核心内置 preset，而不是逐行修补。

## 6. 守护进程插件的隔离（0.1.5-rc.3 起；当前构建 0.1.5-agent.20）

真实事故：`billion-context` 0.1.215 候选宿主与生产 0.1.214 共享
`~/.local/state/billion-context`，候选注册实例后，生产实例收到 `rotation-requested` 并
`POST /__bili/shutdown`，约 36 秒生产代理中断，两端同时写同一 session 索引（split-brain）。
现在每个提交前候选宿主都在
`$DSH_HOME/auto-upgrade/sandbox/<txnId>/…` 下的私有 `XDG_STATE_HOME`/`XDG_DATA_HOME`/
`XDG_CACHE_HOME`/`XDG_CONFIG_HOME`/`TEMP`/`TMP` 中启动；闸门在启动前后对生产
`instances/`、`port-zone.json`、`proxy-origin` 做指纹：

- 识别到已知守护插件（`billion-context`、`billion-context-dsh`）却没有沙箱 → 直接拒绝，
  `reasonCode=DAEMON_ISOLATION_UNPROVEN`；
- 候选启动期间生产守护状态变化 → 闸门失败，`reasonCode=EXTERNAL_STATE_TOUCHED`；
- 沙箱内守护没有起来（实例表无存活 PID）→ 闸门失败，`reasonCode=DAEMON_NOT_HEALTHY`。

`bili.log`、sessions 等正常生产也会变的文件**不**参与指纹，否则每次闸门都会误报。
提交后的正常宿主切换仍使用生产环境——那是交接，不是验证。
`billion-context` 的 413 是厂商出口计量问题，修复前不要升级它。

