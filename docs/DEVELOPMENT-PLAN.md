# DEVELOPMENT-PLAN

> 本文件只保留当前基线、下一阶段施工契约和固定约束。历史交付进入 CHANGELOG，长期候选进入 ROADMAP，现行技术契约进入 TECHNICAL-DESIGN；不要把逐次试错日志写回这里。

## 1. 当前基线

- **T0–T4 已完成，T5 基本完成，T6 部分完成**：T0 统一候选物化并让静音 overlay 只进入 boot；T1 修 core live-base 健康探针写入真实 profile 的路径错误，并强制 core Postcheck 的 `packageRoot` 与事务 `livePath` 同路径；T2 把启动日志证据改为 cursor + 增量；T3 在 Postcheck 中加入宿主 RPC inventory 证据、suite v4，并在 Promote 前拒绝同一 profile 的运行中宿主；T4 完成真实插件矩阵与测试影子 `web` 的 `dsh-markitdown 0.2.0 → 0.2.2` 升级、Postcheck、Commit，并在 0.2.2 上完成 `clearai-dsh 0.5.6 → 0.6.0`。
- 当前支持面仍是 **Windows + 单 Web profile**。Postcheck 的 v4 证据证明临时宿主能启动并回答 `pluginInventory/list`，不证明正常生产宿主重启后工具可调用，也不是工具级 A/B。`live-base` 继续保持 suite v3；validator 兼容 v3/v4。
- **测试影子 `web` 的 DSH 本体已升到 0.2.2-rc.2**：先在该 profile 停用三个不兼容 bundle，再用真实候选 `core-20261113073549-4df916` 完成停宿主→Promote→Postcheck→Commit；正常 web 重启后 inventory 226/197，`include:auto-upgrade-skill` 与 `include:markitdown` active。T5-C 已完成；T5-B 已代码化并完成真实运行（4 个影响 profile：2 个 web-boot、2 个 config-only）；T6 已用 rc.3 候选完成真实隔离矩阵（16 个可隔离 bundle、baseline/3 批/final 全通过、0 failed），并已把同一序列以 opt-in `-StagedActivation` 接入 core Switch 的 Postcheck；默认路径仍未启用。
- 测试影子 `web` profile 已在 0.2.2 上再次完成真实插件升级 `clearai-dsh 0.5.6→0.6.0`（txn `web-20261113081412-c38877`），验证了 core 升级后的插件链路；`dsh-markitdown` 已是 0.2.2。
- 官方插件更新的技术能力首发于 0.2.2-alpha.2、0.2.2-rc.1 正式宣布；其 in-place remove→install 不替代隔离候选、目录事务、离线回滚和可验证证据。本轮吸收会影响本项目正确性的宿主变化，但不复制官方安装路径。
- 长期路线见 [`ROADMAP.md`](../ROADMAP.md)，现行契约见 [`TECHNICAL-DESIGN.md`](./TECHNICAL-DESIGN.md)，机器证据见 `MACHINE-EVIDENCE.md`（不提交 git）。

## 2. T0–T7 施工契约

> 状态：T0–T4 完成；T5 的动态 Node 判定、阻塞处置与多 profile 影响域代码化并完成真实运行；T6 的候选隔离验证与失败 bundle 停用完成真实运行，staged activation 已作为 opt-in 接入 core Switch 的 Postcheck，默认路径尚未启用；T7 的 Web 安装/RPC 与 core/插件实机已验收，Desktop 安装待出品人决定。测试先行仍适用；不得为了通过而放宽宿主身份、target-aware 路径、bundle skip 或 live 安全边界。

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

- `dsh-markitdown 0.2.0 → 0.2.2`：Verify → Promote → Postcheck（host RPC 217/190）→ Commit 全绿，txn `web-20261113003623-7c03cc`；测试影子 web 重启后 `include:markitdown` 为 active。
- `clearai-dsh 0.5.6 → 0.6.0`：0.2.1-rc.2 上曾因 `TARGET_BUNDLE_SKIPPED` 正确中止；core 切到 0.2.2-rc.2 后重新 Verify 通过，并完成 Promote → Postcheck → Commit。
- `dsh-tool-ocr 0.1.3`：仍为 known `did-not-activate` 负例。
- `@changfenhuang/dsh-genui 0.16.0`：缺客户端证据，继续 hold。
- file/git 包不做首期生产支持面。

验收：真实报告与事务证据；失败事务均回滚或 aborted，无 live 漂移。

### 2.2 T5 收尾任务

#### T5-A：动态 engines.node（已完成）

删除 Verify 中的 `Node >=24.9` 与“core 0.2.2”硬编码。候选安装后读取自身 `engines.node`，用 `Test-SemVerRange` 判定；缺失或不可解析 fail closed。`CoreEngine.Tests.ps1` 覆盖拒绝与接受。

#### T5-B：全 profile 影响域（已代码化）

global-npm core 被多个 profile 共享。`scripts/Invoke-AutoUpgradeVerify.ps1 -TargetType Core` 现在会读取 `$DSH_HOME/auto-upgrade/config.json` 的 `coreImpact.skipProfiles`，排除 target 与 Desktop，枚举其余共享 profile；每个 profile 复制状态（跳过全部 `node_modules`）、挂载 live 依赖 junction，再逐一执行 bundle-layer dump、merged `--dump-config` 配置门，并对声明 `@deepseek-ai/dsh-web-app` 的 profile 追加 boot。没有 web-app 的 headless profile 标为 `runtime=config-only`，只证明配置层可加载，不伪装成 HTTP 运行时健康；注释-only 的旧测试 profile 应显式加入 skip 列表。任一影响 profile 的 dump/config/boot 失败则 core 候选不可提升；skip 列表是显式证据，不是默认绕过。报告新增 `coreImpact.selection`/`gates`（含 `runtime` 与 `config`）。`test/ps/CoreImpact.Tests.ps1` 覆盖配置、skip、Desktop 排除、target 去重与 runtime 分类。

#### T5-C：三个阻塞 bundle 的处置（已完成）

已在影子 `web` 中显式停用 `dsh-lit-search`、`dsh-secret-scrub`、`dsh-agent-teams-concourse`：从 `dsh.profile.bundles` 移除，依赖保留；同步注释 `cordis.patch.yml` 的 `secret-scrub`/`concourse` patch。候选 core dump 0 skip。`dsh-secret-scrub` 是安全控制，停用仅限当前影子 Web 环境，不能被视为通用建议。未通过放宽 `CORE_BUNDLE_SKIPPED` 把 skip 变绿。

### 2.3 T6：core 全停与分批启用（候选隔离 + Switch 可选接线已完成；默认路径未启用）

`scripts/lib/AutoUpgrade.Isolation.psm1` 现在解析 `--dump-config` 的 entry 映射，先禁用 `@deepseek-ai/dsh-base`/`dsh-web-app` 之外的全部插件 bundle 作为基线，再按每批 ≤5 启用；失败批次拆到单个 bundle，若仍出现组合失败则保守停用整批。`scripts/Invoke-AutoUpgradeVerify.ps1 -TargetType Core -IsolateBundles` 用原生 `--patch` overlay 执行该矩阵，把最终失败 bundle 的 entry 写入候选 `cordis.patch.yml` 的 `disabled: true`，其余 bundle 保持启用，并重新 dump+boot。`test/ps/BundleIsolation.Tests.ps1` 覆盖映射、批次、失败归因、空启用集合与基线失败。真实 rc.3 候选 `core-20261113215829-30c8f2` 已完成：16 个可隔离 bundle，baseline + 3 批 + final 全部通过，`failed=[]`、`patchApplied=false`；该候选已 abort，未提升。另在测试影子 `web` 的当前 0.2.2-rc.2 core 上做了 live 编排演练：停宿主后用 native `--patch` 全禁用 16 个可隔离 bundle，再按 4 批（每批 ≤5）加 final 确认；6 次探测均为 HTTP 200、`failed=[]`，`auto-upgrade` 在最后一批启用。该演练证明“全停 → 分批启用 → 最终确认”的序列本身可行。已将该序列抽为 `Invoke-AutoUpgradeStagedActivation` 编排原语（调用方注入 overlay writer 与 boot probe），并由 `BundleIsolation.Tests.ps1` 覆盖。`Invoke-AutoUpgradeSwitch.ps1 -StagedActivation` 已把它接到 Postcheck：两次 rename 后用候选 core 启动全禁用基线、再按 ≤5 分批启用，probe 记录写入事务 `shadow/<txn>/staged/`，失败走既有 rollback。该开关目前是显式 opt-in，默认 `-Confirm`/`-Postcheck` 仍只做单次 BootGate，因此不能宣称 AC-6/M2 默认路径完成。

### 2.4 T7：打包、实机阶梯与文档（Web/核心已验收；Desktop 待决）

1. 已完成：Node 24/24、PowerShell 43/43 文件（3,031 assertions）、AST 14 个文件、双语文档契约与 `git diff --check` 均通过。
2. 已完成：rc.11 候选打包 27 files 并安装到独立 `webaccept` profile；BootGate 通过（hostProbe 194/166），真实 RPC `session/create` + `skills/list` + 只读扫描 prompt 生成 `20261112-183134-311-scan.json`（completed，未升级、未切换）。rc.12 重新打包后已安装到 `web`/`webaccept`，并修复了升级后 pnpm `virtualStoreDir` 指向 shadow 路径导致的 `ERR_PNPM_UNEXPECTED_VIRTUAL_STORE`。
3. 已完成真实 core 0.2.2：候选 `core-20261113073549-4df916` verified、0 skip；测试影子 `web` 切换 committed，`dsh --version=0.2.2-rc.2`。rc.12 安装在正常宿主上复验 inventory 227/198，`include:auto-upgrade-skill` active。
4. 已完成真实插件升级（0.2.2 上）：`dsh-markitdown 0.2.2`（txn `web-20261113003623-7c03cc`）与 `clearai-dsh 0.5.6→0.6.0`（txn `web-20261113081412-c38877`）均 Promote→Postcheck→Commit；后者验证了 0.2.2 上插件升级链路。
5. 已完成 rc.14 打包与安装：tarball `dsh-auto-upgrade-0.1.2-rc.14.tgz`（28 files；SHA-256 以每次 `npm pack` 输出为准）安装到 `webaccept` 与测试影子 `web`；真实 `web --dump-config` 映射 16 个可隔离 bundle 到 entry（224 总 entry，206 个 core entry 不参与禁用），验证了 base/web-app keep-list 与 T6 entry 映射。真实 rc.3 候选 `core-20261113215829-30c8f2` 的 `-IsolateBundles` 完成 16/16、baseline+3 批+final 全通过，候选已 abort 未提升；T5-B 影响域真实包含 corecanary/webaccept（web-boot）与 headless/headlessaccept（config-only）。另在测试影子 `web` 当前 0.2.2-rc.2 上完成 live 6/6 分批启用演练（baseline + 4 批 + final，全部 HTTP 200，`failed=[]`，`auto-upgrade` 最后一批启用）。该序列已抽成 helper 并接入 core Switch 的 opt-in `-StagedActivation`；默认路径未启用，且尚未在提升后的 rc.2 候选上实跑。
6. Desktop：CLI 以 `profile "desktop" is managed exclusively by the Electron application` 拒绝安装；现有 `cordis.patch.yml` 已禁用 `auto-upgrade-skill`。不绕过 Electron 独占保护，等待出品人决定手工安装或保持 disabled；Desktop 依赖仍为 rc.11 之前的包。
7. 文档已回写 README/README.zh、DEVELOPMENT-PLAN、TECHNICAL-DESIGN、ROADMAP、CHANGELOG；写明插件闭环、core 0.2.2、扫描 `not-deployed` 与宿主 guard 修复、T5-B/T6 的候选验证边界、工具级 A/B 仍未完成。
8. 只在本地提交；push/tag 等待当次批准。共享 global-npm core 已在 0.2.2-rc.2；测试影子 `web` 之后的 core 演练可直接进行，但不得触碰 Desktop 的 Electron 托管运行时。T6 的 staged activation 已作为 opt-in `-StagedActivation` 接入 core Switch 的 Postcheck，默认路径仍未启用。

**T7 退出条件**：固定测试全绿、Web 安装/RPC 验收完成、Desktop 结论明确、文档与证据一致、工作树可审查。完成后停交出品人验收。

## 3. 里程碑与产品顺序

| 里程碑 | 当前状态 | 退出条件 / 下一决策 |
|---|---|---|
| M0 只读骨架 | 已完成 | 历史交付见 CHANGELOG |
| M1 单插件闭环 | **真实插件闭环已落地（测试影子 web）** | markitdown 真实升级/回退/证据通过；工具级 A/B 仍未完成，报告不得虚标 |
| M1.1 事务、健康、Revert 与 readiness | 已实现并持续硬化 | T0–T3 增加候选完整性、core 路径、增量日志与宿主 inventory |
| M2 本体单端 | **测试影子 web 已切换 0.2.2；T6 为 opt-in** | web 已停用三个不兼容 bundle 并完成真实切换；rc.3 候选隔离矩阵已真实通过（16/16），staged activation 已作为 `-Postcheck -StagedActivation` 接入，但默认路径尚未自动启用，不能宣称 M2 全形态完成 |
| M3 双端编排 | 未开工 | Web 先行、Desktop 预置、重启续测；动第 2 位版本需批准 |
| M4 自更新 | 未开工 | N/N+1 握手与任务自举，不能借当前 executor readiness 宣称完成 |
| M5 新装与配置 | 未开工 | 明文点名安装与自然语言配置 |

局部性能、部署固定路径窗口、packaging/trust/隔离探针等不与本轮堵点混为一谈；统一登记在 [ROADMAP.md](../ROADMAP.md)，按测量与风险单独排期。

## 4. 每轮工作的固定约束

1. 新功能与 bug 均先写能复现缺失/缺陷的红灯测试，再改生产代码；不得删断言或降低身份、owner、证据与隐私要求来求绿。
2. 安全边界上的新鲜身份/内容重读不是天然冗余。优化前必须证明安全等价，并用调用计数、分配或墙钟测量收益。
3. 验收顺序固定：标准化测试与打包 → Web 安装 → Web RPC 实机 → Desktop disabled 安装 → 出品人验收。`web` 是测试影子，针对它的安装、切换和停机演练无需逐次批准；Desktop（Electron 托管）、push、tag 仍需当次明确批准。
4. 发现范围变化或新技术路线时先回到本计划和需求决策，不在施工中顺手扩面。
5. 共享 global-npm core 不得在三个不兼容 bundle 仍启用时强行切换；任何“先切再修”的方案都需要单独的风险批准。Desktop 使用 Electron 自带 core，不受该 global-npm 切换影响。

## 5. 历史如何追溯

- R8–R15 的对外修复、兼容说明、测试数量和发布证据已集中在 [CHANGELOG.md](../CHANGELOG.md)，主计划不再保留重复施工日志。
- 更早期的 M0 任务、逐轮红灯计数和批准过程可从 git 历史读取，例如 `git show c75e66e:docs/DEVELOPMENT-PLAN.md`。机器专属证据仍只保存在 `$DSH_HOME/auto-upgrade/`，不迁入公开文档。
- 仍未解决或有意接受的残留不得因文档精简而静默删除；其唯一工作清单是 [ROADMAP.md](../ROADMAP.md)。
