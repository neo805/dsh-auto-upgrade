# Desktop 升级准备与续测（单端 / 双端共用）

DSH Desktop 的 profile 由 Electron 应用独占：外部 `dsh --profile desktop` 会被拒绝，
核心又封在只读 `app.asar` 内。因此插件不执行 Desktop 核心升级，也不直接改写 Desktop
profile，而是**先把 Desktop 插件清单在隔离环境里预演一遍，再把结论变成"已准备好"的
清单**，由用户点击应用更新，重启后由新会话续测。

顺序不可反转：Web 单端 → 预演 → 准备 Desktop → 用户点更新 → 重启 → 续测。

## 1. 预演（隔离，只读源 profile）

```powershell
pwsh -File scripts/Invoke-AutoUpgradeDesktopRehearse.ps1 `
  -DshHome $env:USERPROFILE\.dsh `
  -SourceProfile desktop `
  -TargetCoreVersion 0.2.2-rc.3
```

- 把源 profile 的 `package.json` / `cordis.patch.yml` 复制到隔离 `$DSH_HOME` 下的
  `deskprep`（临时名，禁用 `web` / `desktop`），`node_modules` 用目录联接指回源 profile。
- 用目标核心跑 `--dump-config` 得到组合结果，核心自带的 `skipping profile bundle "..."`
  行直接成为"不兼容"证据；随后起隔离宿主，走一遍
  全部停用 → 分批启用 → 每批 RPC 探针 → 汇总。
- 产物：`desktop-rehearsal/<stamp>-roster-plan.json` / `.md`，以及
  `desktop-roster-plan.latest.json`。源 profile 一个字节都不改。
- 预演失败（`terminal` 不是 `committed` / `committed-degraded`）时不得进入准备阶段。

## 2. 准备（把结论变成 Desktop 侧清单）

```powershell
pwsh -File scripts/Invoke-AutoUpgradeDesktopPrepare.ps1 -DshHome $env:USERPROFILE\.dsh
```

产物（机器证据，位于 `$DSH_HOME/auto-upgrade/desktop-prepare/`）：

- `desktop-upgrade-pending.json`：目标核心版本、预演计划及其 sha256、备份位置、
  `disable[]`（升级前应停用的插件及原因）、`incompatible[]`（应长期停用）、
  `enableBatches[]`（重启后续测的分批启用清单，orchestrator 最后）、`entryIds`。
- `backup-<stamp>/package.json`、`cordis.patch.yml`、`backup.json`（sha256）。
- 根级提醒文件 `$DSH_HOME/DESKTOP-UPGRADE-READY.md`（同样内容会作为会话消息发给用户）。

`dsh-auto-upgrade` 自身保持启用，否则重启后没有东西可以续测；平台 bundle
（`@deepseek-ai/dsh-base`、`@deepseek-ai/dsh-web-app`）不动。

## 3. 用户操作

1. 通过应用自身的更新入口升级 DSH Desktop，并重启。
2. 在新会话里说「继续完成 Desktop 升级」。

## 4. 续测（重启后的新会话）

模型读取 `desktop-upgrade-pending.json`，对每一批执行 `plugin_manager.set_plugin`
（`include:<entryId>`）启用，然后用 `plugin_manager.list_plugins` 验证该批全部
`fiberPhase = active`；某批失败就停在该批、给出 ATTENTION 报告，不盲目继续。
全部批次通过后输出完成报告：已启用清单、保持停用清单、失败清单、与预演结论的差异。

如需回退：按备份目录恢复 `package.json` / `cordis.patch.yml`，或把清单里的启用集合
全部停用。Desktop 核心升级只由应用更新完成，插件不改核心文件。
