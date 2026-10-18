# dsh-auto-upgrade

[English](README.md) | 中文

**版本：** `0.1.0-rc.1` · [变更日志](CHANGELOG.md) · [需求文档](docs/REQUIREMENTS.html) · [开发计划](docs/DEVELOPMENT-PLAN.md)

扫描、判定，并在后续版本中**事务化地**升级 DeepSeek Harness 本体与插件。
**bundle 装载，skill 承载，脚本执行。**

> **当前里程碑 M0（本版本）：只读。** 扫描已装 profile、给每个依赖分类、把声明的
> engine/peer 区间与本机实际版本对照，产出快照、报告和根目录入口文件。
> **不安装、不切换、不改任何 profile。** apply / rollback 在 M1。

## 为什么需要它

升级 DSH 不是点按钮，是判断。一次 0.2.0 → 0.2.1 就拒载了 23 个 bundle 中的 10 个，
而最难的四个案例互不相干：导出消失、服务被移除、isolate realm 里的假警报、运行时才
暴露的危险默认值。这些没有一条能写成 if-else，决策表的半衰期只有一个版本。

所以分工是刻意的：

| 层 | 干什么 | 为什么在这一层 |
|---|---|---|
| **bundle** | 一条 `insert` 行 | 像普通插件一样装、启、停、删干净 |
| **skill** | 判定：兼容、安全、重叠、本地 fork、A/B | 每版都要重算的知识 |
| **脚本** | 扫描、快照、闸门、提升、回滚 | 确定性、离线、零 token |

## 不可动摇的约束

- **零 `@deepseek-ai/*` import。** 注册器只用 `ctx.skills.registerProvider`，rank 写字面量
  600。**没有 peer 区间可被版本闸门拒绝**——这正是我们自己被闸门伤过的地方。
- **永不提供 UI。** 所有配置都由你在会话里对模型说。
- **不依赖 git。** git 是可选的：没装 git 时，`git` 来源的插件降级为 `git-unavailable`，
  扫描整体仍然成功；本地修改声明是纯 Markdown 文件，读写不需要 git。
- **扫描不改生产。** 只写 `$DSH_HOME/auto-upgrade/` 和一个入口文件。

## 安装

```powershell
dsh plugin --profile web add <path-to>\dsh-auto-upgrade-0.1.0-rc.1.tgz
```

装完重启一次宿主，bundle 才会挂载。技能目录里会出现两个：
`dsh-auto-upgrade`（模型可见 + 可手动调用）与 `dsh-auto-upgrade-apply`
（仅人工，`modelInvocable: false`——模型绝不能自己摸到生产切换）。

## 跑一次扫描

```powershell
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeScan.ps1 -Profiles web
```

输出一行 JSON，并落这些文件：

- `$DSH_HOME/auto-upgrade/reports/<ts>-scan.{md,json}`
- `$DSH_HOME/auto-upgrade/baseline/<profile>-<ts>.json`
- `$DSH_HOME/auto-upgrade/snapshots/<profile>.<ts>-<hash>/`
- `$DSH_HOME/AUTO-UPGRADE-START-HERE.md`——中断时需要的四个答案：到哪一步了、
  生产动没动、一条恢复命令、证据在哪。

参数：`-Online`（可选地查 npm dist-tag，默认关闭，扫描保持离线）、`-NoSnapshot`、
`-DshHome <path>`、`-OutputPath <file>`。

## 闸门到底看什么

- `dsh --profile <p> --dump-default-config`：只跑 bundle 层，用户层坏了也挡不住它。
  看退出码，以及 `patch: entry … not found` 警告数。
- 每一条 `engines.dsh` 与 `@deepseek-ai/dsh-*` peer，都拿宿主实际发货的版本来比对。
  **磁盘上找不到的 peer 记为「不可解析」而不是失败**——客户端包被编进 Web 客户端，
  不存在不等于被移除。
- **没有声明 = `unknown`，不是缺陷**：记录在案，但不进待决队列。

## 测试

```powershell
node --test "test/*.test.mjs"     # 注册器契约、bundle/包不变量
pwsh -File test/ps/Run-All.ps1    # canonical JSON、semver/区间、journal、锁、快照
```

两套 harness 都零框架依赖。

## 目录

```
lib/index.js            约 60 行技能注册器（除 node: 内置外无 import）
skills/                 判定 runbook + 人工执行闸门 + references
scripts/                扫描（M0）；verify/switch/restore 在 M1
forks/                  本地修改声明（入 git，但不依赖任何工具）
docs/                   需求、开发计划、协作规范
```

## 许可

MIT。
