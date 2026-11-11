# DEVELOPMENT-PLAN

> 本文件只保留当前基线、下一阶段施工契约和固定约束。历史交付进入 CHANGELOG，长期候选进入 ROADMAP，现行技术契约进入 TECHNICAL-DESIGN；不要把逐次试错日志写回这里。

## 1. 当前基线

- 已实现：bundle 装载两个 skill、包外执行器部署、只读扫描、候选 Verify、目录事务、Postcheck、Commit、独立 Revert、live-base 健康证据和九动作 readiness 投影。
- 当前支持面仍是 **Windows + 单 Web + 单第三方插件**。Postcheck 是 `boot-web-v1` suite v3 的有限健康证据，不是工具级 A/B、正常宿主完整功能证明或 Desktop 健康证明。
- 工具级 A/B 属于未完成的 M1，仍按出品人决定暂停；M2 本体、M3 双端、M4 自更新、M5 新装与自然语言配置均未进入当前施工。
- 当前阶段：**R15 已施工完成，停在出品人验收门**。行为验收见 `CHANGELOG.md` 的 rc.10；T3 的全动作 `ActionSpec` 数据表未落地，已作为架构残留登记在 `ROADMAP.md`。
- 官方插件更新的技术能力首发于 0.2.2-alpha.2、0.2.2-rc.1 正式宣布；其 in-place remove→install 不替代隔离候选、目录事务、离线回滚和可验证证据。本轮只吸收会影响本项目正确性的宿主变化。
- 长期路线见 [`ROADMAP.md`](../ROADMAP.md)，现行契约见 [`TECHNICAL-DESIGN.md`](./TECHNICAL-DESIGN.md)，机器证据见 `MACHINE-EVIDENCE.md`（不提交 git）。

## 2. R15 施工计划

> 状态：T1–T8 的测试与行为验收已完成。T3 的判定语义由共享 helper 覆盖，但“九动作
> `ActionSpec` 数据表 / 单一 Decision 类型”仍是后续架构任务，见 `ROADMAP.md`。

### 2.1 已确定的设计方向

采用“**扩展语义表达和矩阵覆盖，缩小判定分支**”，但不建设包办所有脚本的巨型框架：

- manifest 只增加可选 `terminalOutcome` 等最小持久事实；旧 CloseFailed 记录由 `close-failed` step 回退识别，不能伪造健康证明。
- 当次现场观察 `SiteObservation`、动作契约 `ActionSpec`、结构化 `Decision` 是内部求值层，不把所有派生事实长期写回 JSON。
- readiness、DryRun、执行前置门和报告共享同一求值语义；rename、probe、终态发布等副作用前仍重新读取关键事实。
- 九个已声明动作保持封闭。每格只能 ready、deny 或 model-required；表外输入封闭兜底，模型接管不等于绕过授权。
- 本轮不引入普通 scan 清洗 ATTENTION 或新的 acknowledgement 命令；R14 的合法恢复清洗行为保持不变。

### 2.2 Todo 与验收目标

#### R15-T1：持久化终态语义，切断 CloseFailed 重试分叉

在事务终态写入 `terminalOutcome`，由共享观察层同时识别新字段和旧 `close-failed` step。终态发布根据 outcome 幂等修复 entry/state，不再依赖本次命令是否携带 `-CloseFailed`，也不重新解释 foreign live 的健康。

验收：写 entry/state 失败后重试仍保留 `closed-unverified / ATTENTION`；普通 Restore 不会把它改成健康 IDLE；纯只读重试保持幂等。用文件锁注入持久化 I/O 故障，领域失败维持既有退出码，意外 I/O 必须 exit 1，不能靠错误文案分类。

#### R15-T2：统一 terminal preflight、实际副作用与修复权

为 terminal-noop、committed retry、health-repair 建立共享只读 preflight，先求 planner / effects，再统一判定最新 nonterminal owner、live-base 健康和 apply。DryRun 与 execute 使用同一 Decision；真正写入前仍做新鲜磁盘复查。

验收：stale self-owner + 新 nonterminal 时，Restore、Switch committed retry 与 DryRun 同拒 `OWNER_CONFLICT`，且不写 entry/state/probe/evidence。合法 foreign-owner 的零副作用 no-op 仍可成功；现有 health-repair 边界不变。

#### R15-T3：封闭 readiness 动作矩阵

将九动作的授权、现场形状、owner、证据和可用操作表数据化，由同一 Decision 投影 readiness 与执行前置门。区分“事务历史可解释的 candidate”与“无法解释的 candidate”，不要再用单一目录存在性判断。

验收：两个 Postcheck 分支无 Preview/ApplyAuthorized 均拒绝 `APPLY_AUTHORIZATION_MISSING`；restore-original 合法保留 candidate 可进入其允许的恢复动作；异常 candidate 进入 model-required；空白 DshHome 不产生真实 SCAN/VERIFY ready；未知组合不静默放行。

#### R15-T4：适配 DSH 0.2.2 的 dump skip 语义

在 dump 的 stdout/stderr 流式捕获中单独解析精确锚定的 `skipping profile bundle`，向 DumpGate 传入目标 bundle，并把宿主观察与 Scan 静态预测并列保留。证据冲突不能用宿主结果覆盖 gate，也不能自动放行升级。

验收：目标 bundle 被 skip 必须失败，Verify 不运行 boot 且不可提升；非目标 skip 可 degraded 通过并显式报告，但 Verify 只能是 `verificationLevel=degraded`、evidenceComplete=true、readyToPromote=false，Switch 仍只接受 verified；预测与宿主观察不一致必须 pending / evidence-conflict；无 skip 的正常门禁保持原结果。公开证据仅含有界名称、stream、计数和状态，不带敏感原始日志。

#### R15-T5：分级启动诊断并锁定 prerelease 边界

BootGate 区分普通 warning、`did not activate` 与真正的 `startup failed`。若读取新增 startup 日志，只投影有界、脱敏的结构化摘要；semver range 继续与宿主 `includePrerelease:true` 对齐。

验收：非致命启动诊断不单独判死，真正 startup failure 必失败，fatal 优先于 warning；token、URL path/query、HOME/TEMP 不进入证据。保持当前 `>=0.2.0-rc.1 <0.3.0-0` 兼容区间：0.2.0-rc.1 满足最低边界，0.2.2-alpha.2/rc.1 在 prerelease 语义下可用，0.2.0-rc.0 与 0.3.0 线不满足；既有 stable 版本行为不回归。

#### R15-T6：统一 registry 回退与扫描原因码

Scan 的 dist-tags 读取按 npmjs → npmmirror 顺序回退，每次尝试有结构化、脱敏的结果；只缓存成功响应。core、updatable、unknown 使用同一套稳定 reasonKind/reasonCode，不用“是否 latest”猜状态。保留当前 plugin=npm-latest、core=highest-tag（含 prerelease）的选择行为，但显式报告 selectionPolicy/pickedTag；渠道统一是独立产品决策，不在本轮偷改。

验收：registry 不可达时不抛未处理异常；镜像成功能继续只读扫描并留下 attempts；全部失败是 `registry-unavailable`，不能伪装成“无更新”；core pending 也有 reasonKind，两种选择策略及其 pickedTag 可审计，既有 prerelease 选择行为有测试锁定。测试全部 mock 网络，零真实外呼、零 live 写入。

#### R15-T7：收下三个小型质量边界

安装树遍历把 source/target reparse point 纳入封闭决策；retention 在删除前复用 snapshot 形状校验；诊断脱敏修正 TEMP 规则优先级。不顺手做 journal streaming 或跨副作用缓存等性能改造。

验收：source 链接 fail closed，target 额外链接不能写向外部 sentinel；profile 空白、files 缺失/非数组的 malformed snapshot 保留并计数；TEMP 位于 USERPROFILE 下时仍优先显示 `$TEMP`，正反斜杠均覆盖。

#### R15-T8：文档与整体验收

施工中只更新目标契约与必要的变更说明，不把每次试错写回主计划。完成后按四级门禁验收，机器路径、日志和实机证据仍留在忽略区。

验收：定向新测试、全套 Node/PowerShell、PS parser、双语言 install-test、git diff --check 全绿；随后由出品人决定是否进行安装、Web/Desktop 实机与 git 提交。任何 push/tag 仍需单独批准。

### 2.3 测试先行包索引

| 测试/夹具 | 覆盖任务 |
|---|---|
| `test/ps/TerminalDecision.Tests.ps1` | T1–T3：终态重试、owner、apply、candidate、持久化异常 |
| `test/ps/HostCompatibility.Tests.ps1` | T4–T6：dump/Scan/Verify/Boot、registry、prerelease |
| `test/fixtures/fake-dsh.ps1` | T4–T5 的环境变量驱动宿主输出；默认行为不变 |
| `test/ps/Core.Tests.ps1` | T5 prerelease 边界、T7 TEMP 脱敏 |
| `test/ps/CliContract.Tests.ps1` | T3 五个 CLI 的显式空白 Home |
| `test/ps/Readiness.Tests.ps1` | T3 直接 readiness 的空白 Home 与封闭 Decision |
| `test/ps/Artifacts.Tests.ps1` | T7 畸形快照保留与计数 |
| `test/registrar.test.mjs` | T7 source/target reparse point 与外部 sentinel |

这些测试描述目标行为，当前红灯是施工入口，不得通过删断言、放宽安全条件或翻转既有产品策略求绿。

### 2.4 两份平行调研的处置

已采纳：0.2.2 dump skip / degraded / 证据冲突、启动诊断分级、registry 回退、稳定原因码、prerelease 边界。社区插件的“状态词表”只作语义参考，不引入 UI、批量升级或官方 remove→install 路线。

后续独立立项：packaging gate、trust-check 可选证据、隔离第三方探针、pnpm 供应链取证、宿主 engines-only 语义差异、M1 工具探针与 M2 本体升级。详见 [`ROADMAP.md`](../ROADMAP.md)；本轮不创建空测试占位。

### 2.5 施工交接顺序

1. 先读 `COLLABORATION.md`、本计划和 `TECHNICAL-DESIGN.md` §10，复跑目标红灯；不要从旧会话日志重建需求。
2. 按 T1→T2→T3 连续完成恢复决策链，再处理 T4→T6 宿主证据链，最后收 T7 小边界；每组完成后跑对应旧套件，防止只让新测试变绿。
3. 不改变九动作词表、宿主兼容区间、core/plugin 版本选择渠道和既有退出码契约；发现测试本体错误时先报告具体夹具/断言，不得自行放宽产品要求。
4. 全部绿后再更新现行技术契约与 CHANGELOG，执行 T8 验收；实机、提交、push/tag 分别人工确认。

## 3. 里程碑与产品顺序

| 里程碑 | 当前状态 | 退出条件 / 下一决策 |
|---|---|---|
| M0 只读骨架 | 已完成 | 历史交付见 CHANGELOG |
| M1 单插件闭环 | **部分完成** | 工具级 A/A₀/A₀/B₀ 探针矩阵未完成；恢复开工需出品人决定 |
| M1.1 事务、健康、Revert 与 readiness | 已实现并持续硬化 | R15 收敛终态决策和宿主证据，不把 boot-level 证据写成 M1 A/B 完成 |
| M2 本体单端 | 未开工 | 全停插件、本体切换、渐进启用、中断恢复；需在 M1 边界明确后排期 |
| M3 双端编排 | 未开工 | Web 先行、Desktop 预置、重启续测；动第 2 位版本需批准 |
| M4 自更新 | 未开工 | N/N+1 握手与任务自举，不能借当前 executor readiness 宣称完成 |
| M5 新装与配置 | 未开工 | 明文点名安装与自然语言配置 |

局部性能、部署固定路径窗口、packaging/trust/隔离探针等不与本轮堵点混为一谈；统一登记在 [ROADMAP.md](../ROADMAP.md)，按测量与风险单独排期。

## 4. 每轮工作的固定约束

1. 新功能与 bug 均先写能复现缺失/缺陷的红灯测试，再改生产代码；不得删断言或降低身份、owner、证据与隐私要求来求绿。
2. 安全边界上的新鲜身份/内容重读不是天然冗余。优化前必须证明安全等价，并用调用计数、分配或墙钟测量收益。
3. 验收顺序固定：标准化测试与打包 → Web 安装 → Web RPC 实机 → Desktop disabled 安装 → 出品人验收。真实生产切换、push、tag 均需当次明确批准。
4. 发现范围变化或新技术路线时先回到本计划和需求决策，不在施工中顺手扩面。
5. 当前测试先行包不改变 rc.9 的运行行为，也不因此预设下一版本号；生产实现完成后才更新现行契约和 CHANGELOG。

## 5. 历史如何追溯

- R8–R14 的对外修复、兼容说明、测试数量和发布证据已集中在 [CHANGELOG.md](../CHANGELOG.md)，主计划不再保留重复施工日志。
- 更早期的 M0 任务、逐轮红灯计数和批准过程可从 git 历史读取，例如 `git show c75e66e:docs/DEVELOPMENT-PLAN.md`。机器专属证据仍只保存在 `$DSH_HOME/auto-upgrade/`，不迁入公开文档。
- 仍未解决或有意接受的残留不得因文档精简而静默删除；其唯一工作清单是 [ROADMAP.md](../ROADMAP.md)。
