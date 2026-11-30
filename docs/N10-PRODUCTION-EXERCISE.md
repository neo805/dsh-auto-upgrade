# N10 生产实战演练手册：先 Web，再决定 Desktop

> 状态：施工与实战前的执行约束。当前运行宿主已只读核实为 DSH 0.2.2-rc.3；rc.5 的相邻升级指南、实际可得第三方插件版本和候选事务均须在执行时重新核实。本手册不是升级完成证据。

## 0. 不可跳过的前提

1. N10 的 Node/PowerShell 测试、plugin_check、pack、隔离 Web 安装/哈希与 WebSession 验收全绿；未执行项写 `not-run`。
2. 由用户触发 `/dsh-auto-upgrade-apply`。模型不得自行提升生产，不得用测试影子 A/B 冒充 live A/B。
3. 只操作 Web profile。Desktop 仍是另一个宿主、另一组证据和另一次用户批准。
4. 每个目标独立 txn、独立 candidate hash、独立终态；不能用一个 Core 的通过结果替代第三方插件结果。
5. 取得 rc.5 包后，逐版阅读 rc.3→rc.4→rc.5 的升级指南与兼容性变化。当前 rc.3 文档不能预测 rc.5。
6. rc.5 使用显式精确 spec；不把单次演练扩成全局 prerelease 自动升级策略。
7. 先物化运行时副本：`pwsh -File <profile>/node_modules/dsh-auto-upgrade/scripts/Install-AutoUpgradeRuntime.ps1 -DshHome <home> -Force`，再用 `-Check`（exit 0）或 Scan 的 `deployment-scripts-stale` 待办确认真的是当前版本。`dsh plugin add` 不会创建 `$DSH_HOME/auto-upgrade/scripts`；陈旧副本不物化就会用旧闸门升新 core（实战已经踩过）。
8. 每轮实战前先归档历史台账：`pwsh -File <profile>/node_modules/dsh-auto-upgrade/scripts/Move-AutoUpgradeLedger.ps1 -DshHome <home>`（有可续事务时 exit 3，先收敛）。这是为了测试环境干净——上一轮的 `PROMOTE-*.md`/`chain-*.ps1`/`reports` 会被下一轮模型当作经验读走。
9. 提升前宿主必须停。承载当前会话的宿主握着 profile 文件句柄，不能在自己的会话里完成 promote。停宿主会中断本会话，这是预期行为：**先告知用户即将重启（只为避免打断其他会话），不要把它当成“是否授权升级”的问题**；随后用脱离会话的进程执行停宿主 → Switch → Commit → `Start-AutoUpgradeWebHost.ps1` 重启，用户重连后继续。

## 1. 只读 Online Scan

- 扫描只读取当前安装、manifest、policy、registry 和引擎范围；`-Online` 才允许联网查询。
- 先确认 report 区分 `updateAvailable=true / false / null`。registry 失败是 `null+pending`，不能写成“无更新”。
- 记录每个目标的 source、installedVersion、resolvedVersion、selectionPolicy、pickedTag、decision、compatibility、baselineIdentity。
- 无声明、来源不明、vendor fork、baseline-unknown、引擎不兼容均进入人工队列；不为让演练继续而补假声明。
- 把 rc.5 和实际有更新的第三方插件列成目标清单；没有更新的项写 `not-needed`，不制造升级。

## 2. 第三方插件：逐项完成链

每一项依次执行 Scan→Plan→Verify（含真实 boot/tool probe）→Switch DryRun→Switch Confirm Postcheck→显式 Commit。

提升前同时满足：

- `phase=verified`、`evidenceComplete=true`、`readyToPromote=true`；
- DryRun `canExecute=true`，锁、owner、live identity、candidate hash 与 report hash 全部匹配；
- 新写证据为 tool-ab-v2 / live-candidate v6；v1/v5 只能作为历史证据读取，不能转换冒充新证据；
- 目标宿主已停，候选目录使用事务记录中的真实路径，不手工拼旧路径。

完成后核对：事务 `committed`、live 安装版本、当前 manifest/inventory、passed Postcheck、journal 和 quarantine/rollback 位置。任一项失败只回滚该项，然后继续评估其他独立项；不得批量掩盖失败。

普通 Web 插件当前没有 Core 的 baseline→≤5→final Supervisor 链。不得宣称它有该链的恢复保证；若实战暴露此缺口，进入 N12 而不是临时复制 Core 代码。

## 3. Web Core：显式 rc.5

- 以精确 `-Spec 0.2.2-rc.5` 建立独立 Core candidate；确认实际 resolvedVersion 与 candidate package 一致。
- 必须 real boot。`-NoBoot` 的 rehearsed 不可提升。
- Switch DryRun→Confirm Postcheck 后，必须继续 Supervisor `-Kind live -Start -Confirm`，完成 baseline→每批最多 5 个→final→live evidence→Commit。
- 仅 `committed` 或符合隔离条件的 `committed-degraded` 可算完成；`attention / rolled-back / failed` 均按失败处理。
- 记录 Core 版本、profile/host identity、Supervisor owner/fencing、每批结果、final probe、Commit 证据和当前进程现场。RPC `ok=true` 不是唯一证据。
- boot 失败先读归因：`gate.boot.failingEntries` + `refusalClass` 点名了条目时，按失败族 F14
  处理（运行时契约白名单 `BUNDLE_REFUSED_CONTRACT` / 声明面 `BUNDLE_REFUSED_DECLARATION`）。
  Core Verify 默认已自动用一次 bundle 隔离重试（`coreIsolation.mode=auto`），报告
  `nextActions` 的第一条就是“隔离并继续”；**不要**把点名拒载读成“新型失败”然后挂起升级，
  也不要改插件白名单或把 core 降回旧版本。只有 `failingEntries` 为空时才转人工归因。

## 4. 失败与恢复

- 未 Commit 的可恢复事务用 Restore DryRun 先验证 `canExecute`，再执行 Restore；已 committed 的历史用独立 Revert T2，不改写 T1。
- 分开记录 physicalMs、healthMs、totalMs 与 `healthStatus=passed/failed/unknown/not-run`。只有 health=passed 才能描述生产已恢复健康。
- 物理 rename 成功但健康未知/失败时写 ATTENTION，不再次自动提升。AC-4 的 10 秒性能结论必须等 N14 的冷/热各 20 次采样。
- 不读取或记录 token、cookie、私钥；日志只保留脱敏路径、版本、事务和证据哈希。

## 5. Desktop 另行批准

Web 全链通过后，才向用户提交 Desktop 演练申请。Desktop Core 由用户在 Electron 中点击应用更新；插件侧使用包外 Prepare/Resume，且 `dsh-auto-upgrade` 自身也进入全禁用与分批恢复集合。不得复用 Web 的版本、进程、attestation 或健康结论。

## 6. 实战结果表

| 目标 | 来源/旧版→新版 | txn | candidate/report hash | 终态 | live 版本 | 回滚证据 | 备注 |
|---|---|---|---|---|---|---|---|
| 第三方插件（逐项） | 执行时填写 | 待填 | 待填 | not-run | not-run | not-run | 不用 Core 证据替代 |
| Web Core | 0.2.2-rc.3→0.2.2-rc.5 | 待填 | 待填 | not-run | not-run | not-run | 必须 Supervisor committed |
| Desktop Core/插件 | 另行批准 | 待填 | 待填 | not-run | not-run | not-run | 用户点击应用更新 |
| dsh-auto-upgrade 自更新 | N11 后 | not-run | not-run | blocked-by-N11 | not-run | not-run | N10 不冒充 M4 已接线 |

> 备注（N10.16）：core 目标没有工具 A/B 矩阵。core 的证据是 dump 闸门 + 候选 core 的真实 boot（bundle 拒载新 core 时叠加隔离 overlay）；plugin 才需要 plan/probe/-ToolProbePath。
> 备注（N10.17）：动手前先确认本插件是“已注册”的——`dependencies` 里有不算，`dsh.profile.bundles` 里也必须有。
> Scan 报 `registration-not-registered` 时先跑 `Repair-AutoUpgradeRegistration.ps1 -Profile <p>`，并用
> `dsh --profile <p> --dump-config` 看到 `dsh-auto-upgrade` 再继续；更新本插件用 `add` 新 tarball，不要 `remove`+`add`。
