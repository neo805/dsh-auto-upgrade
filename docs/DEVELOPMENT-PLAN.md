# DEVELOPMENT-PLAN

> 本文件只保留当前基线、下一阶段施工契约和固定约束。历史交付进入 CHANGELOG，长期候选进入 ROADMAP，现行技术契约进入 TECHNICAL-DESIGN；不要把逐次试错日志写回这里。

## 1. 当前基线

- **T0–T4 已完成，T5 部分完成**：T0 统一候选物化并让静音 overlay 只进入 boot；T1 修 core live-base 健康探针写入真实 profile 的路径错误，并强制 core Postcheck 的 `packageRoot` 与事务 `livePath` 同路径；T2 把启动日志证据改为 cursor + 增量；T3 在 Postcheck 中加入宿主 RPC inventory 证据、suite v4，并在 Promote 前拒绝同一 profile 的运行中宿主；T4 完成真实插件矩阵与生产 `web` 的 `dsh-markitdown 0.2.0 → 0.2.2` 升级、Postcheck、Commit。
- 当前支持面仍是 **Windows + 单 Web profile**。Postcheck 的 v4 证据证明临时宿主能启动并回答 `pluginInventory/list`，不证明正常生产宿主重启后工具可调用，也不是工具级 A/B。`live-base` 继续保持 suite v3；validator 兼容 v3/v4。
- **生产 `web` 的 DSH 本体仍不能升到 0.2.2-rc.2**：`dsh-lit-search`、`dsh-secret-scrub`、`dsh-agent-teams-concourse` 三个已部署 bundle 与 0.2.2 不兼容，core 验证按设计拒绝任何 bundle skip。T5 的全 profile 影响域与 T6 的全停/分批启用尚未完成；生产 core 切换需要出品人先决定这三个 bundle 的处置。
- 生产 `web` profile 已真实升级并验证 `dsh-markitdown 0.2.2`，宿主在 3080 重启后 inventory 显示 `include:markitdown` 为 active。该操作属于 T4 的真实插件闭环，不是 core 升级。
- 官方插件更新的技术能力首发于 0.2.2-alpha.2、0.2.2-rc.1 正式宣布；其 in-place remove→install 不替代隔离候选、目录事务、离线回滚和可验证证据。本轮吸收会影响本项目正确性的宿主变化，但不复制官方安装路径。
- 长期路线见 [`ROADMAP.md`](../ROADMAP.md)，现行契约见 [`TECHNICAL-DESIGN.md`](./TECHNICAL-DESIGN.md)，机器证据见 `MACHINE-EVIDENCE.md`（不提交 git）。

## 2. T0–T7 施工契约

> 状态：T0–T4 完成；T5 的动态 Node 判定完成，影响域与阻塞处置未完成；T6 未完成；T7 的 Web 安装/RPC 已验收，Desktop 安装待出品人决定。测试先行仍适用；不得为了通过而放宽宿主身份、target-aware 路径、bundle skip 或 live 安全边界。

### 2.1 已完成任务与验收证据

#### T0：候选完整物化与静音 overlay

plugin 候选不再只复制 7 个 manifest，而是复制 live profile 除顶层 `node_modules` 外的全部状态，保留隐藏目录、空目录、ledger、备份与嵌套依赖；其它 reparse point 一律拒绝。短暂目录先写同父 staging，再一次发布。静音 overlay 写到事务目录，只在 BootGate 以重复 `--patch` 传入；`--dump-default-config` 不接受 patch，DumpGate 不再持有该参数。

验收：`Artifacts.Tests.ps1`、`Gates.Tests.ps1`、`InstallGate.Tests.ps1` 覆盖状态保留、junction 拒绝、overlay 内容与 boot 参数顺序。

#### T1：core Health 路径与证据绑定

core 的 `livePath` 是 packageRoot，但 DSH 宿主永远写 `$DSH_HOME/profiles/<profile>`。`Invoke-AutoUpgradeLiveBaseHealth` 现按 `targetKind` 选择真实 profile 路径保存/恢复 `settings.yaml` 与 `compatibility.json`。core Postcheck 的写入与校验两侧都要求新 `HostDescriptor.packageRoot` 与事务 `livePath` 规范化后相等；profile 不受影响，legacy profile 与 core revert 合同保留。

验收：`RollbackHealth.Tests.ps1` 证明 core 探针不再改写 packageRoot、profile 字节恢复；`Evidence.Tests.ps1` 覆盖空 descriptor 与错误 packageRoot 的 fail-closed。

#### T2：启动日志增量证据

BootGate 在启动前记录每个 `logs/*.log` 的长度与 64 字节前缀哈希；settle 后只读取 cursor 之后的增量。新文件全读；rotation/truncation 明确退化为从头读，不静默漏掉本次 failure。

验收：`HostCompatibility.Tests.ps1` 覆盖旧 failure 不污染健康 boot、同文件新增 failure、truncate、rotation 四种路径。

#### T3：宿主 inventory 证据与运行中宿主拒绝

`AutoUpgrade.HostProbe.psm1` 用 token URL 建立会话，POST `/api/pluginInventory/list`，请求体为 `payload.args = {}`（网关要求 plain object，不是数组）。响应校验 HTTP 200、rpcId 一致、`result.ok`，只保留 `entryId/moduleName/enabled/fiberPhase` 的排序投影，不写 token、cookie、rpcId 或原始响应。`live-candidate` Postcheck 要求该探针通过；suite version=4。`live-base` 保持 v3。

Promote preflight 解析 DSH 进程命令行中的 `--profile`、`bin.js` 后 shorthand 与 `profiles\<name>`；`dsh plugin` 不算宿主。同一 profile 有运行中宿主时，profile Promote fail closed。core 仍走 packageRoot 进程闸。

验收：`Gates.Tests.ps1`、`Evidence.Tests.ps1`、`HostIdentity.Tests.ps1`、`LiveHostGuard.Tests.ps1`；真实临时 web 宿主探针返回 217 entries / 190 active。

#### T4：真实插件矩阵

- `dsh-markitdown 0.2.0 → 0.2.2`：Verify → Promote → Postcheck（host RPC 217/190）→ Commit 全绿，txn `web-20261113003623-7c03cc`；生产 web 重启后 `include:markitdown` 为 active。
- `clearai-dsh 0.6.0`：dump 报 `TARGET_BUNDLE_SKIPPED`，正确停为 aborted，live 未动。
- `dsh-tool-ocr 0.1.3`：仍为 known `did-not-activate` 负例。
- `@changfenhuang/dsh-genui 0.16.0`：缺客户端证据，继续 hold。
- file/git 包不做首期生产支持面。

验收：真实报告与事务证据；失败事务均回滚或 aborted，无 live 漂移。

### 2.2 T5 收尾任务

#### T5-A：动态 engines.node（已完成）

删除 Verify 中的 `Node >=24.9` 与“core 0.2.2”硬编码。候选安装后读取自身 `engines.node`，用 `Test-SemVerRange` 判定；缺失或不可解析 fail closed。`CoreEngine.Tests.ps1` 覆盖拒绝与接受。

#### T5-B：全 profile 影响域（未完成）

global-npm core 被多个 profile 共享。生产 core 切换前必须枚举同一 `packageRoot` 的全部 profile，逐一验证候选能否加载；不能只验证 `web` 后让 Desktop/TUI 隐式跨版本。若某 profile 不能验证，core Promote 必须 fail closed。该任务需要真实 0.2.2 候选与可用的 profile 集合，当前被三个 bundle 阻塞。

#### T5-C：三个阻塞 bundle 的处置（待出品人决定）

可选路线只有：升级到声明兼容 0.2.2 的版本、在维护窗内显式停用、或继续阻塞 core 升级。不得通过放宽 `CORE_BUNDLE_SKIPPED` 把 skip 变绿。本计划不预设选择。

### 2.3 T6：core 全停与分批启用（未完成，依赖 T5-C）

目标是 DSH 本体单端：停止所有共享该 packageRoot 的宿主（含执行器自身）→ 两次 rename 切换 → 用事务目录中的原生有序 `--patch` overlay 分批启用 bundle → 正常宿主 attach/RPC 复验。overlay 只写 `{id, disabled}` 行，不改生产 `cordis.patch.yml`，也不新建 YAML 启停机制。

验收前不得宣称 M2 生产闭环。当前三个 bundle 使 core dump 无法通过，T6 没有可执行的真实生产目标。

### 2.4 T7：打包、实机阶梯与文档（Web 已验收；Desktop 待决）

1. 已完成：Node 24/24、PowerShell 41/41 文件（2,737 assertions）、AST 13 个文件、双语文档契约与 `git diff --check` 均通过。
2. 已完成：`0.1.2-rc.11` 打包 27 files，安装到独立 `webaccept` profile；BootGate 通过（hostProbe 194/166），真实 RPC `session/create` + `skills/list` + 只读扫描 prompt 生成 `20261112-183134-311-scan.json`（completed，未升级、未切换）。
3. Desktop：CLI 以 `profile "desktop" is managed exclusively by the Electron application` 拒绝安装；现有 `cordis.patch.yml` 已禁用 `auto-upgrade-skill`。不绕过 Electron 独占保护，等待出品人决定手工安装或保持 disabled；Desktop 依赖仍为 rc.10。
4. 文档已回写 README/README.zh、DEVELOPMENT-PLAN、TECHNICAL-DESIGN、ROADMAP、CHANGELOG；写明插件闭环已落地、core 生产仍被三个 bundle 阻塞、工具级 A/B 未完成。
5. 只在本地提交；push/tag 与生产 core 切换分别等待当次批准。

**T7 退出条件**：固定测试全绿、Web 安装/RPC 验收完成、Desktop 结论明确、文档与证据一致、工作树可审查。完成后停交出品人验收。

## 3. 里程碑与产品顺序

| 里程碑 | 当前状态 | 退出条件 / 下一决策 |
|---|---|---|
| M0 只读骨架 | 已完成 | 历史交付见 CHANGELOG |
| M1 单插件闭环 | **生产插件闭环已落地** | markitdown 真实升级/回退/证据通过；工具级 A/B 仍未完成，报告不得虚标 |
| M1.1 事务、健康、Revert 与 readiness | 已实现并持续硬化 | T0–T3 增加候选完整性、core 路径、增量日志与宿主 inventory |
| M2 本体单端 | **机制完成，生产阻塞** | 三个 bundle 未处置；T5-B/T6 未完成，生产切换需单独批准 |
| M3 双端编排 | 未开工 | Web 先行、Desktop 预置、重启续测；动第 2 位版本需批准 |
| M4 自更新 | 未开工 | N/N+1 握手与任务自举，不能借当前 executor readiness 宣称完成 |
| M5 新装与配置 | 未开工 | 明文点名安装与自然语言配置 |

局部性能、部署固定路径窗口、packaging/trust/隔离探针等不与本轮堵点混为一谈；统一登记在 [ROADMAP.md](../ROADMAP.md)，按测量与风险单独排期。

## 4. 每轮工作的固定约束

1. 新功能与 bug 均先写能复现缺失/缺陷的红灯测试，再改生产代码；不得删断言或降低身份、owner、证据与隐私要求来求绿。
2. 安全边界上的新鲜身份/内容重读不是天然冗余。优化前必须证明安全等价，并用调用计数、分配或墙钟测量收益。
3. 验收顺序固定：标准化测试与打包 → Web 安装 → Web RPC 实机 → Desktop disabled 安装 → 出品人验收。真实生产切换、push、tag 均需当次明确批准。
4. 发现范围变化或新技术路线时先回到本计划和需求决策，不在施工中顺手扩面。
5. 生产 core 不得在三个不兼容 bundle 仍启用时强行切换；任何“先切再修”的方案都需要单独的风险批准。

## 5. 历史如何追溯

- R8–R15 的对外修复、兼容说明、测试数量和发布证据已集中在 [CHANGELOG.md](../CHANGELOG.md)，主计划不再保留重复施工日志。
- 更早期的 M0 任务、逐轮红灯计数和批准过程可从 git 历史读取，例如 `git show c75e66e:docs/DEVELOPMENT-PLAN.md`。机器专属证据仍只保存在 `$DSH_HOME/auto-upgrade/`，不迁入公开文档。
- 仍未解决或有意接受的残留不得因文档精简而静默删除；其唯一工作清单是 [ROADMAP.md](../ROADMAP.md)。