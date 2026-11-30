---
name: dsh-auto-upgrade-apply
description: User-invoked only. Promote, post-check, commit, roll back or independently revert a staged DSH upgrade transaction.
---

# DSH 自动升级 · 执行闸门（仅人工触发）

这个技能**不由模型主动调用**（`modelInvocable: false`）。它只在你手打
`/dsh-auto-upgrade-apply` 时进入上下文。理由很简单：它会替换当前插件的 profile
目录，是本系统当前插件升级的生产变更入口。

## 前置条件（缺一不可）

1. 存在一个 `phase=verified`、`evidenceComplete=true`、`readyToPromote=true` 的候选；
   Switch 的 `-DryRun` 必须返回 `canExecute=true`。候选路径以事务记录为权威：插件目标在
   `shadow/<txnId>/home/profiles/<profile>/`，本体目标在
   `shadow/<txnId>/core/packageRoot/`；不要按旧文案自己拼路径。
   插件提升会拒绝“同一 profile 仍有 DSH 宿主进程”的场景；本体切换会拒绝“目标
   packageRoot 仍有宿主进程”的场景。切换前先停目标宿主，切换后再按平时方式启动。
   共享 Desktop Home 的兼容证据尚未建立；Desktop 保持 Electron 托管和本技能 disabled。`web` 只是开发测试影子，不能把 Web 证据外推为 Desktop 证据。
2. `-NoBoot` 产生的 `rehearsed` 不是候选：它只能用于排练，Switch 会拒绝提升。插件事务
   要走到 `verified`，按 Verify 报告里的 `nextActions` 走完整四步链（生成 A/B plan → 双宿主
   probe → `-SkipInstall -ToolProbePath` 重验；**core 目标跳过这两步**，它的证据是 dump + 真实 boot），细节见
   `skills/dsh-auto-upgrade/references/tool-ab-matrix.md`。
3. 快照只是审计证据，不是切换硬门：确认 `snapshots/<profile>.<ts>-<hash>/manifest.json`
   可校验；真正的回滚权威是提升后的 `quarantine/<txnId>/original`，本版不做快照自动 replay。
4. 没有并发事务：`locks/upgrade.lock` 可获取，且当前 Home 没有第二个非终态事务。
   锁忙或 owner 不符时脚本返回 exit 3，不重试、不绕过。
5. Commit 前必须有与当前 txn、live 身份、suite 和文件哈希匹配的 passed Postcheck
   attestation。`live-candidate` 是 `boot-web-v1` suite v4，除 200+marker 外还要求宿主
   `pluginInventory/list` 返回 inventory；`live-base` 仍是 v3。只有 CLI 的一段成功文本
   不算证据。401 只允许作为无 token 的降级存活证据。

6. 插件本身是“已注册”的：`dependencies` 里有不算，`dsh.profile.bundles` 里也必须有。Scan 报
   `registration-not-registered` 时先跑 `Repair-AutoUpgradeRegistration.ps1 -Profile <p>`，并用
   `dsh --profile <p> --dump-config` 确认出现 `dsh-auto-upgrade`；否则技能不会注册、事务无法执行。
   更新本插件用 `dsh plugin add <新 tarball>`，不要 `remove`+`add`。

任何一条不满足就**停**，把缺的那条写进报告，不猜、不绕过。

## 默认执行契约（先读这条）

用户要求升级时，默认就是**在当前会话内自举跑完整条链**（扫描 → Verify → tool A/B → 停宿主 → Switch → Commit → 无窗口重启），
不要把“是否执行升级”“是否授权自举”当成待决问题抛回给用户。

唯一需要先告知用户的是：**即将停止承载本会话的 DSH 宿主并重启**（会中断该宿主上的其他会话）。
先说明这一点、得到确认后继续；这个确认只针对重启窗口，不是对整个升级的授权。

## 执行
先判定事务目标。Core 与 Plugin 的完成链不同；不要把 Core 的 `Switch -Postcheck`
当成已经完成，也不要在 Core 已提升后直接 `Switch -Commit`。

### Core 目标

Core 必须由 Supervisor 完成 baseline → 每批最多 5 个启用 → final → live evidence →
Commit。候选 overlay 不是可选路线：Switch 只做隔离候选与原子提升，跨版本切换一律交给
Supervisor 的 `-Kind live`。

```powershell
# 1) 预演：只打印 rename，不动文件
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun

# 2) 真实提升并产出 Postcheck attestation；这一步还不是完成
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck

# 3) 由持久 Supervisor 执行全禁用基线、分批启用、final 探针、live evidence 与 Commit
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSupervisor.ps1 -QueueRoot $env:DSH_HOME/auto-upgrade -TxnId <id> -Kind live -Profile <profile> -Start -Confirm
```

只有 Supervisor 终态为 `committed` 或显式隔离后的 `committed-degraded` 才算完成；
`attention`、`rolled-back`、`failed` 都按失败报告。宿主停机无法证明时停在 ATTENTION，
不得另起替代宿主，也不得补写证据后重试。

**停止宿主是前置条件，不是可选步骤**：运行中的 DSH 握着 profile 文件句柄，promote 的
rename 无法在承载当前会话的宿主内完成。先在独立会话里停掉目标宿主，再跑 Supervisor；
它在 `-Start -Confirm` 下自己负责停/起宿主与 live evidence。

**boot 失败先看归因，再决定**。Verify 报告里 `gate.boot.failingEntries` +
`refusalClass` 指名了拒载的 bundle 时，默认路线是隔离后继续，而不是停下等人：

1. `BUNDLE_REFUSED_CONTRACT` / `BUNDLE_REFUSED_DECLARATION` → 重跑 Verify（默认已自动
   回退 `-IsolateBundles`，除非用了 `-NoAutoIsolate`）；被点名的 entry 会写进候选
   `cordis.patch.yml` 的 `disabled: true`，升级继续到 boot 通过。
2. 报告 `nextActions` 里第一条有 `command` 的动作就是该跑的命令；`hold-core` 只是备选。
3. 隔离完成后，用 `plugin_manager` 逐个处理被禁用的插件：先查上游是否已放宽契约，仍不
   兼容就保持禁用并记录。不要改插件白名单、不要伪造导出、不要把 core 降回旧版本。

只有 `failingEntries` 为空（无归因）时才按“新型失败”处理：读 `activationDiagnostics`
与候选 home 的启动日志，补齐归因后再决定。

### Plugin 目标

Plugin 的候选安装、boot 与 Postcheck 完成后，仍由人工显式 Commit；不得调用
`-StagedActivation`。默认由模型自主跑完整条链（Verify → plan → probe → 再 Verify → 停宿主 →
Switch → Commit → 无窗口重启），只在“停宿主/重启会打断其他会话”这一处先问用户。

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Commit
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1 -TxnId <id> -DshCommand <dsh-shim>
```

Commit 之后必须无窗口重启宿主：`Start-AutoUpgradeWebHost.ps1 -DshHome $env:DSH_HOME -Profile web`。
走到 `verified` 后，提升只运行 `Start-AutoUpgradeSelfPromote.ps1`（`-TxnId … -Profile web -Port 3080`）：
它先判定端口监听者是否为本 profile 的 DSH 宿主（外来进程直接拒绝，exit 3），再以隐藏控制台脱离
启动 worker，完成 停宿主 → `Switch -Confirm -Postcheck` → `-Commit` → 静默重启，并写
`promote-<txn>.json`。**不要自己写停宿主脚本**，也不要按端口 PID 直接 `taskkill`。

启动器用 `CREATE_NO_WINDOW` 给 `cmd -> pwsh -> dsh` 一个共享的**隐藏**控制台；不要自己用
`cmd /c start`、`Start-Process cmd.exe` 或可见 `.cmd` 包一层（那会弹回可见窗口）。
它用 `DETACHED_PROCESS | CREATE_NO_WINDOW` 且不继承调用方控制台，因此关掉终端窗口不会连带杀掉宿主
（旧的 `cmd.exe /c` 重启会收到 CTRL_CLOSE_EVENT 并杀进程树）。停宿主会中断本会话，这是预期行为；停之前只需告知用户“即将重启、可能打断其他会话”，不要把这个告知升级成对整个升级的授权请求。

### Revert

Committed 后回退时创建独立 T2，再复用 Switch 的 DryRun/Confirm/Postcheck/Commit。

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeRevert.ps1 -TxnId <T1> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeRevert.ps1 -TxnId <T1> -Confirm
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <T2> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <T2> -Confirm -Postcheck
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <T2> -Commit
```

`Invoke-AutoUpgradeRevert.ps1 -Confirm` **只创建并验证 T2，不提升生产**。T1 保持
committed 历史不改写；旧版目录作为 T2 candidate 源，当前新版会在 T2 提升后进入其
quarantine。T2 也必须过 Postcheck 才能 Commit。

**DryRun 零业务写入**：成功或异常的 Switch/Restore DryRun 都不改写入口文件、事务记录、
journal 或 state；Restore DryRun 只获取既有的事务锁。Switch/Restore DryRun 与真实动作
使用同一 lifecycle ownership 判定；旧 owner、多 active 或 corrupt 现场不得预览成
`canExecute=true`。失败时必须直接报告结构化错误，不要把 DryRun 失败当成已经发生生产变更。
Restore DryRun 返回 `canExecute`：`manual` / `committed` 为 false 并 exit 2；只有可执行的
恢复动作才 exit 0。`-DryRun -CloseFailed` 是未定义组合，脚本以 exit 3 拒绝。
已 committed 的事务不能由 Restore 回退；按输出指引使用
`Invoke-AutoUpgradeRevert.ps1 -TxnId <T1> -DryRun` 创建独立 T2。

**回滚后的健康是独立声明**：Restore、`Switch -Rollback` 和候选 Postcheck 失败后的自动回滚
都会在物理恢复后运行 `live-base` 探针，并把结果写入 attestation。CLI 的
`rollback.healthStatus` 为 `passed / failed / unknown / not-run`；只有 `passed` 才可把入口
描述为“生产已恢复”。健康失败时事务仍是 `rolled-back`，active 已清空，入口为 `ATTENTION`；
不得再自动提升候选。`-DshCommand` 可指定用于恢复后探针的宿主 shim；Restore 还接受
`-HealthTimeoutMs / -HealthProbeTimeoutSeconds / -HealthSettleSeconds / -HealthCleanupBudgetMs`。
CLI 同时返回 `physicalMs / healthMs / totalMs`，它们不是 AC-4 10 秒目标的自动豁免。

**failed 现场的人工出口**：候选缺失且 live 无法证明为原 base 时，事务会停在 `failed`，
普通 Restore 会拒绝以免覆盖未知生产。人工核验 live 后，若确认只需关闭失败事务并保留
现役目录，可显式运行：

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1 -TxnId <id> -CloseFailed
```

该动作只把事务收敛为 `aborted`、清 active 并重写 entry，**绝不验证或修改 live**；live 缺失
或候选仍存在时它仍会拒绝。成功后 JSON 返回 `status=closed-unverified`、
`liveHealth=unknown`，state 与入口均为 ATTENTION；不得把此时的生产描述成“可用”或“未动”。
`changed` 表示任何已持久化变化（record/attestation/entry/state 等），不专指生产目录是否
发生 rename。普通 candidate abort 仍是 IDLE/生产未动的独立路径。

## 切换的铁律

- 提升前先写恢复意图（`<txn>.json`），再 rename 现役到
  `quarantine/<txnId>/original`，最后 rename 候选就位。
- 回滚前先写 `rolling-back` 意图和稳定 `discarded` 路径；回滚成功后原版在 live，
  候选证据在 `quarantine/<txnId>/discarded`。
- 任一 rename 之间断电/被杀，恢复脚本必须从磁盘现场判断停在哪一步并收敛；不得仅凭
  记录的 phase 宣称生产已恢复。
- Commit 前必须确认 live 与 quarantine 都是目录、候选已被消费，且 live=candidate、
  quarantine=base 的 ownership 同时成立；readiness 与 executor 共用这一前置门，错误现场
  拒绝提交。ownership 同时匹配 base/candidate 的 runtime-only 候选按 phase/scene 归类，
  不扩大接受 foreign ownership。
- Commit 前还必须通过 `Test-AutoUpgradePostcheckEvidence` 的同一组校验；缺证据、失败、
  scene/suite 版本/txn/live 不符或哈希被篡改都退出 2，且不改事务阶段。`live-candidate`
  必须是 suite v4 且带 passed hostProbe；v3 candidate 证据必须重跑 `-Postcheck`。
- 回滚只做反向 rename，**不依赖网络**、不依赖旧版本还能下载；回滚后的生产健康是另一条
  证据，必须由 `live-base` 探针单独证明。
- DryRun 的错误分类与真实动作一致；无效 Home 输出单行 JSON/exit 1，预期门禁/前置失败
  exit 2，锁或参数冲突 exit 3，未知状态/I/O exit 1。缺 Postcheck 时 `next` 指向独立
  `-Postcheck`，不得引导用户直接 Restore。
- Committed 后不得重开旧事务。Revert 必须新建 T2（`revertOf=T1`），重新证明 live 与 T1
  quarantine 身份；T1 记录不改写，现场被后续事务接管时零 rename 拒绝。
- `.prev` / `quarantine` 保留到下一次升级成功。

## 报告

同 `dsh-auto-upgrade` 的三段式，但第 2 段要写**真实可复核的闸门证据**（不是声明 diff）：
dump/boot 的结论、耗时与错误，候选形状检查；Postcheck 要给出 attestation 路径、场景
（`live-candidate` / `live-base`）、状态、suite 与 SHA-256；v4 还要写 inventory 的
entryCount/activeCount。回滚还要分别写物理耗时、健康耗时和总耗时；健康失败必须写
“生产健康未知”，不能写成“已恢复可用”。`Invoke-AutoUpgradeToolProbe.ps1` 已提供
相对 fixture 的确定性 A/B；实验性 host probe 仍不能执行真实工具。不得把 dump+boot、
inventory、fixture 结果或 Postcheck 表述成“已通过真实工具级 A/B”。失败时写失败门、
原始错误、实际反向 rename 后的 live 状态、原版所在 quarantine 与校验哈希；不要把快照说成
已自动还原，也不要把 committed revert 说成 snapshot replay。

## v0.3 当前实现边界

包外 `Invoke-AutoUpgradeSupervisor.ps1` 已以 `queue/<txnId>/job.json` 持久化任务，
`AutoUpgrade.Supervisor.psm1` 提供 revision、lease/fencing、profile 互斥、heartbeat、
终态幂等和 ATTENTION 对账。生产 `-Kind live` 直接从事务 journal 取候选与回退字节，
只接受 `phase=promoted` 的 core 事务；未知 handler 结果落 durable ATTENTION，不会被
下一个 worker 当成成功。`AutoUpgrade.ProfileActivation.psm1` 原子提交/恢复 live
`cordis.patch.yml` 的受管禁用块，由 live 激活路径调用。

原子提升段仍只 rename；首次新 core 启动时第三方插件（含自身）全禁用，平台 keep-list 除外。
`AutoUpgrade.LiveActivation.psm1` 已实现注入式 stop→commit→start→probe 与
baseline/batch/final 失败分层；Web 宿主 adapter 负责停止证明、启停、RPC 探针、回滚和
并发宿主检测。检测到用户手工宿主时只记录 `CONCURRENT_HOST_DETECTED`，不杀进程、不盲
回滚；停机无法证明时冻结在 ATTENTION，不启动替代宿主。工具级 A/B 已接入 Postcheck：
`host-probe` 在真实宿主上执行同一矩阵，`tool-ab-v2` suite v5 冻结原始证据并把矩阵纳入
`planHash`；没有矩阵的候选不能 Promote/Commit。工具协议在首次执行前一次性选定，执行
失败不换协议重试。
## Web 实机会话验收（人工过目后才进入 Desktop）

1. 先由 `Invoke-AutoUpgradeScan.ps1` 只读扫描，记录可升级插件与 DSH 版本。
2. 用 `test/ps/WebSession.Acceptance.ps1 -Confirm -Scenario scan -StartupLogPath <web 日志> -DshHome <home>`
   附加到现有 loopback Web 宿主：它通过 `session/create`、`skills/list`、可选
   `session/selectModel` 与一次 `session/prompt` 投递只读扫描，并要求产生新的扫描报告、
   Markdown 与 journal 条目。
3. 升级方向必须有 v5 证据：`tool-ab-v2`、`probeSuite.version=5`、矩阵 hash 与
   `planHash` 全部匹配；只有 `committed` 或显式隔离后的 `committed-degraded` 允许
   继续。`attention`、`rolled-back`、`failed`、超时一律失败，不允许改判。
4. `WebLive.Acceptance.ps1 -RealWeb -AllowedRoot <$env:TEMP 下> -TransactionRecordPath <事务>`
   启动隔离 Web 宿主完成真实激活，终态后保留最终宿主 PID/RPC/启用集合证据供人工复查。
5. 人工逐条过目上述 Web 会话记录与 WebLive 证据；确认符合预期后，才允许在 Desktop
   生产环境手动发起升级。Desktop 升级只能由用户手动发起，升级后的 Web 作为兜底。