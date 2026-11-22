# 竞品调研技术裁决（2026-11）

## 裁决范围

审核对象：历史会话 `session-817afa26-0b82-428b-a2de-50a0b1f03a46` 中对 recency-guard 0.20.0、plugin-vet 0.5.35、better-plugin-updater 0.1.2、plugin-upgrader 1.9.3 的静态解包调研。

需求基准：`docs/REQUIREMENTS.html` v0.3。四个竞品都没有运行时升级前后 A/B，不改变本项目的隔离候选、原子 rename、离线回滚和持久证据路线。本文件只裁决技术吸收项，不修改已批准的产品形态和权限边界。

## 逐项裁决

| 项目 | 裁决 | 技术落点 |
|---|---|---|
| R1 capability diff | **采纳，后续独立阶段** | 比较声明/观察到的网络、敏感路径、进程命令、原生二进制、敏感 import 和依赖变化。必须显示 observed / declared / absent / unavailable；未覆盖不等于无风险。先定义 schema 与红灯测试，不在 N10 临时拼静态扫描器。 |
| R2 baseline 语义 | **部分纳入 N10** | N10 先修 Scan 的 `updateAvailable=true/false/null`、真实 selectionPolicy/pickedTag 和 undeclared pending。完整 npm integrity、git commit、file hash、vendor ledger 与 baseline-unknown fail-closed 留后续。 |
| R3 prerelease/channel | **不采纳全局拒绝；采纳显式选择** | 项目自身使用 `agent.X`，本次又明确选择 `0.2.2-rc.5`，不能全局屏蔽 prerelease。Core 实战显式 `-Spec 0.2.2-rc.5`，保留精确 SemVer 范围；`0.1.5-agent.x` 只是命名模式，不宣称已支持 prerelease wildcard。 |
| R4 bounded approval | **采纳，后续独立阶段** | approval 绑定 candidate hash、live inventory、policy revision、TTL 和单次消费，并在执行前复核。现有审批门不因此放松；不得只加一个可复制 token 就宣称完成。 |
| R5 证据措辞 | **部分纳入 N10** | N10 修复 liveRpc=false 仍写 passed 的错误；报告严格区分 observed / declared / absent / not-run / unavailable。插件证据统一新写 tool-ab-v2 / candidate-content-v2，v1/v5 仅历史只读。 |
| R6 Restore dry-run | **现有已满足，不重复开发** | `scripts/Restore-AutoUpgrade.ps1` 与 `test/ps/RestoreDryRun.Tests.ps1` 已覆盖同一 planner、多终态和零 mutation。后续只补 AC-4 性能测量，不重写主链。 |
| R7 crash-loop / recency | **仅采纳崩溃证据；拒绝按 recency 自动禁用** | 没有运行时探针证据不得禁用插件，更不能按包龄或更新频率猜测安全性。 |
| R8 供应链证据 | **采纳，后续独立阶段** | 记录 resolved integrity、provenance/signature、scripts=ignored/executed/unknown、audit=not-run/passed/failed/unavailable。core 的 `--ignore-scripts --no-audit` 不能被描述为“无脚本风险/无漏洞”，plugin 不得静默继承 core 证据。 |
| R9 tested range | **仅作提示** | 插件自述 tested range/version 是附加证据，不替代 engines.dsh、peerDependencies 和实际门。 |

## 明确拒绝的路线

- 运行时 monkey patch Host/插件管理器；
- 修改用户 YAML 注入 `!!js` 或其他可执行标签；
- 在 live 目录联网 remove/install；
- 把 registry 历史包当成离线回滚；
- 新增 client/UI、AST/TypeScript 重依赖或第二配置源；
- 用竞品没有某功能来削弱本项目已有的双 rename 前重读、fresh validator、foreign identity 和 candidate 隔离。

## 审计后的优先级修正

竞品建议不是当前最高优先级。并行源码审计发现的真实阻断项优先进入 N10：plugin Commit 的 v1/v2 协议断裂、Supervisor 同 ID 双 owner、过期 lease 忽略活 PID、RollbackCore 返回值丢失、Resume 遗留 owned host、Desktop 豁免自身、Scan 三态失真和退役 StagedActivation 残留。先保证现有主链真实可用，再扩能力清单和供应链台账。
