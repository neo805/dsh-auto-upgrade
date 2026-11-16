# 开发计划（现行）

> 当前执行基线：N8「完成链校正 → Desktop 续测 → 证据与局部效率」。本文只描述当前计划；
> N1–N7 与旧版本的已完成事项属于历史记录，不再作为当前缺陷。
>
> 当前施工版本为 `0.1.5-agent.4`，后续可由 agent
> 按协作规范自由递增 agent 序号。出品人明确指示 push 时，第 3 位 +1、agent 重置为 0。
>
> 施工进展：N8.0–N8.8 已实现并通过各自测试。N8.1 core 激活 89/89，既有 Transaction、
> WebHostAdapter、Core、Supervisor recovery/live/process 回归全绿；N8.2 HostProbe 隔离失败
> 零 root 调用；N8.3 DesktopSafety 66/66，N8.4 DesktopResume 111/111；N8.5 EvidenceDurability
> 17/17，Scan 保持 closed-unverified 提醒且同毫秒 attestation 不再覆盖；N8.6 ToolOutcomeEvidence
> 36/36，core Commit 只接受保留 A/B outcome 的 tool-ab-v2，v1 仅可历史读取；N8.7
> Efficiency.Next 46/46，SemVer 每操作数单次解析、journal 流式读取、capture 线性扫描与拼接；
> N8.8 Runner.Next 18/18，测试按文件独立捕获 stdout/stderr，超时杀进程树并继续后续文件。
> N8.1 仍需在最终 Web 实机验收中证明 Supervisor 与 Transaction 的端到端终态一致；N8.4 的
> Electron 适配器只在显式 opt-in 的真实续测中使用，仓库测试仅用 fake adapter。

## 1. 本轮审查结论

### 1.1 必须先校正的技术路线

1. **core 的“完成”目前有两个互相脱节的定义。** Supervisor 的 live job 可以先到
   `committed`，而 Transaction 仍停在 `promoted`；反过来，Transaction 的 Commit 又没有消费
   最终激活证据。补丁分别增强了局部状态，却没有形成一个闭合事务，这是本轮最重要的技术变形。
2. **Host 隔离存在 fail-open 支路。** HostProbe 创建 scoped agent 失败后会回退 root inventory；
   Supervisor 的 portable Host 描述不完整时也可能回退 ambient `dsh`。这些支路会把“探测不到”
   变成“探测了另一个上下文”。
3. **Desktop 预演没有严格隔离源 profile。** rehearsal 的 `node_modules` 是指回源目录的 junction，
   source patch 又按旧 loader 文本替换；loader 或临时依赖写入可能越过 rehearsal 边界。
4. **安全提醒与证据耐久性不足。** 后续干净 Scan 会清掉 CloseFailed 的未验证现场 ATTENTION；
   同毫秒的两次 Postcheck attestation 会覆盖 raw/main 文件；ToolProbe 只保留分类结论，第三方
   无法从原始 A/B 结果独立重算。
5. **默认 core 激活没有完整执行需求中的全禁用 baseline 与分批提交。** 渐进启用已有独立状态机，
   但没有成为真实 core Commit 的必要前置条件。

### 1.2 不属于冗余、不得为“简化”而删除的代码

- 不得删除第二次 rename 前重读：Verify 后对同一冻结 candidate 再次做全树哈希，是冻结语义，
  不是无效重复。
- live / candidate / quarantine 三位置的 ownership 重读，是防身份漂移和 fail-closed 的安全门。
- 原子 rename、revision/fencing/CAS、独立 evidence bundle、tool A/B 硬门，是已形成的主干。
- detached Supervisor 必须跨 launcher 存活，不能直接套普通 Gate 的 JobObject kill-on-close 生命周期。

### 1.3 可以做、但必须有测量或行为计数支撑的优化

- journal 的 `ReadAllLines` 改为流式读取，保持 max seq、撕裂行、稀疏行与无 seq 的既有语义。
- SemVer 在同一次 range 比较内复用已解析对象，不做全局缓存，不放宽严格解析。
- capture 改为增量扫描 carry，避免每个 chunk 重拼并重拆近 1 MiB 的合法长行。
- readiness 哈希、CLI JSON、retention parser 等进一步合并，等本轮之后按调用计数另开任务；
  不做全量 ActionSpec 或测试框架重写。

## 2. N8 范围与非目标

**范围：** core 激活闭环、Host 隔离、Desktop 安全预演与 durable resume、证据耐久性、局部效率、
测试进程治理与版本规则迁移。

**非目标：** 不做 UI；不直接 rename Desktop 的 app.asar；不让默认测试连接或重启生产 Electron；
不做任意第三方应用的自更新；不做大爆炸重构；不在本轮自动 push 或启用自动升级通道。

## 3. 开发任务与验收目标

### N8.0 版本规则与现行事实源

**技术路线：** 以 `COLLABORATION.md` 为唯一版本规则源，施工时同步 package、CHANGELOG、README 与
本文；历史 rc 条目、历史事务 fixture 和 DSH 宿主版本区间不批量改写。ROADMAP、TECHNICAL-DESIGN、
SKILL 只保留当前真实能力，已完成事项移入历史说明。

**验收：** 项目版本符合 `X.X.X-agent.X`；agent 序号可自由递增；只有出品人明确指示 push 才产生
第三位 +1、agent=0 的发布版本；版本一致性测试通过，旧 rc 兼容 fixture 仍通过。

### N8.1 core 激活闭环与 Host 身份绑定

**技术路线：** 新增不可变 `live-activation-v1` 证据，绑定 txnId、profile identity、candidate、
promotion、Host 实例身份、最终 enabled/failed 集合和 live RPC 结果。Supervisor 在批次状态机完成后
写入证据并推进 Transaction，Transaction Commit 只接受匹配证据；全部 committed/degraded 后才允许
job=committed。删除无 txn 的 fixture 成功旁路，Host descriptor 不完整直接拒绝，不把 ambient 当恢复路径。

**验收：** 缺失、错 txn、错 candidate、错 Host 或篡改 enabled/failed 的证据全部在任何 Host 副作用前
拒绝；合法 `live-activation-v1` 正控必须经真实 `Complete-Transaction` 提交成功，禁止用“全部拒绝”冒充闭环；
Web 插件必须同时满足 enabled 与 fiberPhase=active 才算活跃；单批、多批、degraded、kill/resume、
stale job revision 的终态一致，job 不再先于 Transaction 报成功。

### N8.2 HostProbe 隔离失败 fail-closed

**技术路线：** scoped agent 创建或 inventory 不可用时立即返回结构化 invalid 结果并结束，不再进入
root definitionCtx 的降级支路。错误只带可脱敏原因，transport 明确标记 invalid，不伪装成 legacy
成功探测。

**验收：** registry/definition 创建失败时 root inventory、tools/list 与 tools/call 的调用计数均为 0；
正常 legacy、tool-ab-v1/v2 既有测试不回归。

### N8.3 Desktop rehearsal 源隔离与激活语义

**技术路线：** rehearsal 使用独立依赖副本或可证明不可写回源目录的隔离闭包，移除指向源
`node_modules` 的 junction；源 profile 的身份清单在前后保持一致。插件活跃判定改为 enabled 且
fiberPhase=active，prepare 在绑定 live 漂移或 RPC 基础设施失败时停止，不把基础设施异常归因给插件。

**验收：** source loader/node_modules 的任何写入都会在临时 fixture 中被测试发现；enabled=false、
failed、inactive、空 phase 均不被误判；live 漂移与 RPC 失败零停用；准备指令不再同时要求全停又说
不要全停；prepare 在写出 pending 前拒绝任何大于 5 的持久化批次。

### N8.4 Desktop durable resume

**技术路线：** 新增公开入口 `scripts/Invoke-AutoUpgradeDesktopResume.ps1` 并同步 `lib/index.js`
的 `REQUIRED_SCRIPT_FILES`。在 rehearsal 已提交且 prepare 通过的前提下生成 `desktop-resume-v1`
记录，绑定 pending plan、源 profile、版本、文件身份和批次；复用渐进启用的全禁用 baseline、
pre-enabled 提交、分批启用、final failed 集合与 ATTENTION 语义，不另造一套轻量布尔状态。
默认测试与验收只使用 fake Desktop adapter，真实 Electron 续测必须显式 opt-in。

**验收：** 空 profile、pre-enabled、每批不超过 5、分批成功、单批失败、final 失败、kill/resume、
版本/内容漂移、foreign host 都有确定终态；中断后从持久记录恢复而非重放副作用，任何失败不会误报整体成功。

### N8.5 恢复提醒与 attestation 耐久性

**技术路线：** Scan 复用 `Test-AutoUpgradeClosedUnverified`，从最新 aborted 事务派生持久 ATTENTION；
没有人工核验与显式清除路径时，干净 Scan 不得自行宣告现场安全。attestation 的 raw/main 共用同一
唯一 artifact id，复用现有确定性冲突后缀策略，保留两份绑定哈希。

**验收：** CloseFailed 后连续 Scan 仍保持 closed-unverified ATTENTION，正常无事故 Scan 不受影响；
相同冻结 Now 的两次写入产生两套 raw/main，第一份不被覆盖，第二份哈希与记录一致。

### N8.6 Tool A/B 原始结果与可重算分类

**技术路线：** 新增 `tool-ab-v2` evidence，保留经过脱敏和大小限制的最小原始 outcome，以及各自的
ok、结构化失败、内容身份和 transport；报告生成与验证共用同一分类函数。传输错误与业务结果使用不同
身份域，旧 `tool-ab-v1` 只作历史兼容，不再授权新的 core Commit。

**验收：** 篡改 outcome 或 classification 会失效；相同 error 字符串不会把 transport 失败误判为
pre-existing；候选成功、候选失败、两侧相同业务失败、A/B transport 异常均得到独立可重算的结论。

### N8.7 有行为计数支撑的局部效率优化

**技术路线：** journal 改用 `ReadLines` 流式扫描；SemVer 在一次比较调用内传已解析对象；capture 只扫描
新增文本并保留最后一个不完整行。保持公开输出、1 MiB 上限、EOF、warning 与错误语义，不用耗时阈值
制造脆弱测试。

**验收：** 大 journal 不再为取 seq 或恢复列表而整文件物化；多 comparator range 不重复解析左右版本；
不同 chunking 得到相同 capture，长行的拼接/扫描次数从随 chunk 数二次增长降为线性。既有 Core/Gates
全套语义测试通过。

### N8.8 测试进程治理与交付收口

**技术路线：** `Run-All.ps1` 为每个测试进程设硬 timeout，记录 stdout/stderr，超时终止其进程树后继续
其余文件，并汇总通过、失败、超时数。版本、文档与安装清单同步后，再按协作规范执行标准测试、Web
安装与真实会话、Desktop disabled 安装；真实 Electron 验收单独授权。

**验收：** 故意睡眠和派生子进程的测试 fixture 能在预算内被终止并留下 timeout 证据；正常文件继续执行。
最终 Node 与 PowerShell 全套无未解释红项，报告明确区分 fake、真实 Web、真实 Desktop 的已验与未验范围。

## 4. 先行测试索引

| 测试 | 对应任务 | 红灯所证明的当前缺陷 |
|---|---|---|
| `test/ps/ReleaseDiscipline.Tests.ps1` | N8.0 / N8.8 | 旧版本规则、旧计划与漂移文档 |
| `test/ps/CoreActivation.Next.Tests.ps1` | N8.1 | 双终态、fixture 旁路、Host 与激活语义 |
| `test/host-probe.next-stage.test.mjs` | N8.2 | scoped agent 创建失败后回退 root |
| `test/ps/DesktopSafety.Next.Tests.ps1` | N8.3 | junction、phase、RPC 与准备指令 |
| `test/ps/DesktopResume.Next.Tests.ps1` | N8.4 | 缺少可执行 durable resume |
| `test/ps/EvidenceDurability.Next.Tests.ps1` | N8.5 | ATTENTION 被清除、attestation 覆盖 |
| `test/ps/ToolOutcomeEvidence.Next.Tests.ps1` | N8.6 | outcome 丢失与 transport 误归因 |
| `test/ps/Efficiency.Next.Tests.ps1` | N8.7 | ReadAllLines、重复解析、capture 重扫与 carry 重拼 |
| `test/ps/Runner.Next.Tests.ps1` | N8.8 | 测试子进程无硬 timeout |

本轮只提交测试与计划，不修改生产代码，不用生产实现把红灯消掉。施工时逐项先证明红灯有效，再实现到绿；
若某个测试因 fixture 错误失败，先修 fixture，不把它记为功能缺陷证据。

## 5. 实施顺序与依赖

1. N8.0 先统一规则；N8.1 是本轮主依赖，优先于任何 M4 自动化。
2. N8.2、N8.3、N8.5、N8.6、N8.7 可在各自文件边界内并行，但不得共享未协调的模块改写。
3. N8.4 依赖 N8.3 的隔离边界，并复用 N8.1 的激活证据语义。
4. N8.8 最后收口；每一项合入前审查最终 diff，运行相关测试与完整套件。
5. 任何真实 Host / Desktop 操作都不得由单元测试隐式触发。

## 6. 后续 ROADMAP 候选

### N9-A：剩余安全正确性（建议优先于调度）

- 配置快照截断必须结构化标记并拒绝把尾部截断的配置当完整基线。
- 普通 Gate 进程创建改为创建时即受 JobObject 约束，保留 detached Supervisor 的独立生命周期。
- daemon 健康改为所有必需实例存活且 PID 绑定可验证身份；HOME/ambient 回退继续收敛。
- 将 ToolProbe 归因扩展到依赖闭包与交互项，未分离的 interaction 明确标为 unknown，不猜单插件。
- restore 与 switch 共用结构化执行结果，移除用 `expectedFailureCode=2` 猜 I/O 失败的补丁逻辑。

### N9-B：M4 自更新与值守

- 补齐 N→N+1 自更新 handshake：旧版本退出前完成可恢复事务，新版本首会话读取记录并续测。
- 值守会话的任务形态、频率与通知方式待 M4 核心实现后再裁定；若启用，必须复用既有 job
  锁，不复制一条无 lease 的调度旁路，本轮不预设 06:00 或创建定时任务。
- automation bootstrap 仍默认关闭，只有已批准来源、证据与回滚条件齐备才允许进入值守。

### N9-C：M5 新装与自然语言配置

- install-new 先完成离线闭包、来源证据与新 profile 首次启动验收。
- 自然语言只生成 policy 草案并展示 diff，写入前校验 schema 与人工确认，不直接改生产策略。

### N9-D：低风险性能与测试卫生

- 按测量决定 readiness 哈希复用、在线扫描有界并发、CLI JSON 单序列化与 retention parser 合并。
- 补 reparse point 的直接 fixture；测试夹具只在重复被证明造成误判时抽取，不做全框架重写。

## 7. 出品人裁定记录（不阻塞 N8）

1. **M4 与版本号：** 二者没有需求耦合；撤回此前把自动升级候选与特定 agent 序号绑定的前置建议。
   M4 按项目需求与 ROADMAP 实现，版本号只负责标识构建及按协作规范递增，不决定 M4 是否实施
   或其功能范围。
2. **Desktop 自动化边界：** 当前先按“用户点击 Desktop 应用更新/重启、项目只管理插件恢复”施工，
   不自动操作 Electron 安装器；最终是否自动操作安装器仍保留裁定未决，作为低优先级、低重要性、
   低紧急程度的后续需求另行讨论。
3. **值守会话策略：** 等 M4 实现后再议，当前保留裁定未决；不预设频率、通知方式或默认 06:00，
   本轮不创建定时任务。

## 8. 施工前红灯基线（2026-11-16）

下表是功能尚未施工时的预期结果，不是验收通过记录。PowerShell 数字为“失败断言/总断言”，Node 为“失败测试/总测试”；
施工不得通过删除断言、放宽身份绑定或 mock 被测路径来转绿。已有正控必须继续保持通过。

| 测试 | 施工前结果 | 目标缺陷 |
| --- | ---: | --- |
| `test/ps/CoreActivation.Next.Tests.ps1` | 56/90 | core 终态、Host 身份、Supervisor 旁路及 8 类 live 证据语义篡改；含合法证据与哈希正控 |
| `test/ps/DesktopSafety.Next.Tests.ps1` | 41/59 | rehearsal 源隔离、严格 active、RPC 归因、Prepare 漂移与批次上限 |
| `test/ps/DesktopResume.Next.Tests.ps1` | 13/14 | durable resume 入口与部署闭包尚未实现 |
| `test/ps/EvidenceDurability.Next.Tests.ps1` | 9/17 | CloseFailed ATTENTION 被 scan 清除、attestation 同毫秒覆盖 |
| `test/ps/ToolOutcomeEvidence.Next.Tests.ps1` | 17/25 | `tool-ab-v2` outcome 证据与 v1 授权边界 |
| `test/ps/Efficiency.Next.Tests.ps1` | 12/46 | SemVer 重解析、journal 物化、capture 重扫与 carry 重拼 |
| `test/ps/Runner.Next.Tests.ps1` | 13/18 | PowerShell 子测试超时、隔离输出与失败后继续执行 |
| `test/ps/ReleaseDiscipline.Tests.ps1` | 3/55 | package 仍为最后的 rc 版本；文档与文件门禁已绿 |
| 完整 Node 套件 | 1/37 | scoped agent 创建失败回退 root；其余 36 项通过 |

本轮已单独复跑上述测试；既有 Core、Gates、Artifacts、CloseFailedOutcome、ToolProbe、DesktopPrepare 回归通过。
完整 PowerShell 总套件曾在既有 `Mutation.Tests.ps1` 长时间无进展，已终止遗留测试进程；N8.8 完成超时治理后，
施工必须重新运行完整套件，不能把目标文件的绿灯当作全套件验收。

## 9. 本轮完成定义

- 上述测试均已写入仓库工作树，施工前能复现与目标缺陷一致的红灯。
- 审查结论、任务边界、验收标准与后续 ROADMAP 已写入现行文档，历史结论不再冒充当前状态。
- 未修改生产实现、未触生产 Host、未 push、未创建 tag。
- 移交施工后，以全部标准测试转绿、证据可复算、真实环境验收范围如实记录为最终验收依据。
