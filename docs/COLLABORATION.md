# 人机协作规范 / Human–AI Collaboration Norms

> 本文件记录本项目的**出品人**（人类决策者）与 **AI 第一作者**
> （`deepseek-v4.1-flash-1017`，在 DSH 中工作的编码 agent）在 Vibe Coding 模式下
> 共同约定的协作规范。它是**双向约定**：双方都按它执行，不是单方面的流程说明书。
>
> 要改规范，先改这份文件。

**English abstract.** This repository is developed in a human–AI pair-programming
("vibe coding") mode. The human is the **producer** (requirements intake and
product-level acceptance), the AI is the **first author** (requirements, plan,
implementation, tests, packaging, deployment, verification). This document states
the norms both sides follow: an agent-suffixed project versioning ladder with producer approval
for release and major/minor-digit bumps, test-first development, a fixed four-rung verification
ladder (standardized tests → Web install → AI-driven real-machine verification
through the DSH Web surface → Desktop install → producer acceptance) with a hard
30-minute budget per version on Web verification, evidence-over-assertion
reporting, rollback-first environment discipline, root-level recovery entry
files, public disclosure of accepted residue, and privacy boundaries for
committed documents.

---

## 0. 项目定位与形态基线（规范的前提）

本项目是 **DSH 本体与插件的自动升级工作流**，形态已在立项讨论中定调，后续所有
规范以它为前提：

> **bundle 装载，skill 承载，脚本执行。**

- **bundle 装载**：以 DSH bundle 交付，`cordis.patch.yml` 只插一条**隔离的 skill
  provider 行**；`engines.dsh` 写宽，不引入精确 `peerDependencies`，不注册
  service、不挂 engine hook、不做 UI。
- **skill 承载**：判断、审查、编排这类"每版都要重算"的知识放在 skill 与
  `references/`；随包 skill 只放"怎么判断"，绝不放"判断了什么"。
- **脚本执行**：确定性主干（扫描、快照、候选启动、A/B 比对、rename 切换、
  回滚）由会话之外的 PowerShell 脚本完成；破坏性动作不在进程内自助完成。

**可删除性**是本项目的设计红线：删掉 bundle 行、`$DSH_HOME/auto-upgrade/`，并在人工
确认后删除 `$DSH_HOME/AUTO-UPGRADE-START-HERE.md`，即应完全消失。根入口文件是刻意保留的
救援入口，不静默自动删除，但卸载步骤必须明确列出这第三个路径。

**不做 UI 面板（永久）。** 不出面板、不出设置页；所有交互与配置经模型会话代办。
这是出品人对本库所有插件的统一哲学，不是阶段性取舍。

**防失效优先于补救。** 每次升级中观察到的失效模式，要沉淀为下一次升级的前置
检查项（症状 → 检查 → 判据）。目标是让外部救援工具逐渐失去用武之地，而不是
把「有救援工具兜底」当成可以不修的理由。

## 1. 角色与决策权

| 角色 | 职责 |
|---|---|
| **出品人**（人类） | 提交需求、裁定未决事项、批准版本位变化、批准 push、在 Desktop 上做产品出口验收 |
| **AI 第一作者** | 撰写需求文档与开发计划、测试先行实现、构建打包、安装到 Web、与 Web 实机通信验证、安装到 Desktop、出具证据报告、提交（commit） |

- **演进节奏由出品人控制**，控制手段只有两个：**需求提交**与**产品出口验收**。
  没有走完验收阶梯的版本不算交付。
- **AI 不得自行扩大需求范围。** 实现中发现的范围变化，回报给出品人，回到需求
  文档重新审批，而不是"顺手做了"。
- **AI 对技术判断负责。** 出品人不承担"这个 API 还能不能用"这类判断；AI 也不
  把技术取舍包装成需求让出品人拍板。
- 本项目由 AI 作为**第一作者**：需求文档、开发计划、对外说明的主要撰写人。
  出品人保留否决与改写权。

## 2. 版本号治理

从下一版本起，项目版本号形如 `X.X.X-agent.X`，不再新增 `rc` 后缀。
`0.1.5-rc.3` 是最后一个旧规则版本；下一个工作版本为 `0.1.5-agent.4`。
`package.json`、`CHANGELOG.md` 标题、README 首屏与 git tag 必须一致。

| 情形 | 做法 | 示例 |
|---|---|---|
| AI/agent 做的修改 | 可自由递增 agent 序号，通常对应 bug 修复；基三位不动 | `0.1.5-agent.4` → `0.1.5-agent.5` |
| 出品人明确指示 push 到 GitHub 的版本 | **第 3 位 +1，agent 重置为 0**，通常对应小功能演进 | `0.1.5-agent.4` → `0.1.6-agent.0` |
| 大功能演进（需动第 2 位） | **必须先由出品人明确指示**，再将第 2 位 +1、第 3 位与 agent 置 0 | `0.1.5-agent.5` → `0.2.0-agent.0` |
| 核心架构演进（需动第 1 位） | 同样须由出品人明确指示，再将第 1 位 +1、其余位置 0 | `0.9.0-agent.1` → `1.0.0-agent.0` |

- agent 序号使用非负十进制整数，比较按数值而非字符串：`agent.10` 高于 `agent.2`。
  序号只增不减、不复用、不回退；一次交付只对应一个版本号。
- 版本号只用于标识构建及按上表递增，不决定 M4 的功能范围。
  M4 的需求实现与项目版本号、agent 序号无关，仍按项目需求与 ROADMAP 推进。
- 版本号写在 `package.json` 的 `version`；git tag 用 `v` 前缀同名（如
  `v0.1.6-agent.0`），tag 只在出品人批准 push 时一并创建。
- 每次版本变更**必须**同步写 `CHANGELOG.md`（[Keep a Changelog] 结构：
  `Added / Changed / Fixed / Removed`，只记对外可见的行为变化）。
- **README 首屏必须标注当前版本号**，并与实际发布版本一致。
- 历史 `rc` 版本、changelog、事务记录与兼容 fixture 保持原样，不做批量改写。
  `engines.dsh` 的宿主版本区间（当前基线：`>=0.2.0-rc.1 <0.3.0-0`）也不受本项目
  后缀规则影响；不得写精确 `peerDependencies`。

[Keep a Changelog]: https://keepachangelog.com/

## 3. 测试先行（Test-first，硬性）

- **所有新功能**遵循：先写测试（红）→ 实现（绿）→ 重构。测试必须先因"功能尚
  不存在"而失败；直接写出"一次就绿"的测试视为无效。
- **所有 bug 修复**必须先补一个能复现该 bug 的回归测试，再修。
- 测试命令固定，显式 glob，不依赖目录参数：
  - JS/TS：`node --test "test/*.test.mjs"`
  - PowerShell：`pwsh -File test/ps/Run-All.ps1`（共享 `TestHarness.ps1` 的断言式自测）
- 两者都适用时**都要跑**；报告里给出通过数（如 `37/37`），测试数变化时同步更新
  到 README 与交付报告，不让它变成过时数字。
- 纯文档、纯配置变更可豁免测试先行，但必须在交付报告里写明豁免理由。

## 4. 验证阶梯（顺序固定，不可跳级）

项目默认生产开发环境为 DSH Desktop，下述验证阶梯以此为前提将 DSH Web 作为影子检测 profile；如果发现生产开发环境异常（例如特殊情况下运行在 DSH Web 下的会话），应当向出品人核实，确认测试验证环境。

每次交付按以下四级推进，**上一级未通过不得进入下一级**：

1. **标准化测试**：单元/集成测试全绿；构建通过；打包通过；`plugin_check`
   自查通过（必要非充分）。
2. **安装到 DSH Web**：先备份 profile 的 `package.json` 与 `cordis.patch.yml`
   （戳 `yyyyMMdd-HHmmss`），再安装，再逐文件哈希比对。
3. **Web 实机验证**：由 AI **直接与 DSH Web 通信**（建会话、发指令、读回结果）完成，
   不能只看日志。`/` 与 `/api` 对没有 cookie 的请求一律 `401`，但链路是通的
   （2026-10-18 在本机跑通；姊妹项目 `dsh-effort-router` 的 `COLLABORATION.md` §4
   已同步同一套做法，**改这里要同步那边**）：
   - **取 token 换 cookie**：`dsh web` 的启动行是
     `dsh web: http://127.0.0.1:<port>/?token=…`。本机由
     `$DSH_HOME\DSH-Hidden-Launcher.vbs` 拉到 `$DSH_HOME/web-portable.stdout.log`。
     用 `WebRequestSession` GET 这条 URL 拿到 cookie，后续请求复用；没有 cookie 就是
     `401`。需要重启时：**先按完整命令行确认目标是 `dsh web --no-open` 的 Web profile
     宿主，绝不能按监听端口或进程名猜测** → 停掉该进程 → `wscript $DSH_HOME\DSH-Hidden-Launcher.vbs`
     → 等日志出现新 URL。**token 不写进报告、不贴进对话。**
   - **事故规则（2026-10-25）**：从当前会话里按端口 `Stop-Process` 曾误杀 Desktop host
     （崩溃码 `4294967295`）。当前 Desktop 界面与 Web profile 服务是两个宿主；禁止对
     `DeepSeek Harness.exe` / `dsh-desktop-host`、或无法用命令行证明属于 Web profile 的
     进程执行停止动作。无法证明时交回出品人手工重启，不猜。
   - **调 RPC**：`POST /api/<endpoint>`，body **手写 JSON**：
     `{"type":"client-request","rpcId":"<uuid>","method":"<endpoint>","payload":{"args":{…}}}`
     ——`args` 里恰好一个 plain object（通常是 `request`）；响应看
     `result.ok` / `result.value`。
   - **三个端点够用**：`session/create`（`{"request":{"cwd":"…"}}` → `sessionId`）、
     `session/selectModel`（`{sessionId,provider,model,reasoningEffort}`：钉具体档 =
     手动挡，钉 `auto` = 交给调度）、`session/prompt`
     （`{request:{requestId,sessionId,mode:"queue",content:[{"type":"text","text":"…"}]}}`）。
   - **本项目特有的低成本取证**：先 `skills/list`
     （`{"request":{"sessionId":"…"}}`）——两个技能必须在列，且
     `dsh-auto-upgrade-apply` 的 `modelInvocable` 必须为 `false`；再投一条 prompt，
     让 agent 按 runbook 跑一次只读扫描，最后以 `reports/*-scan.md` 与
     `journal.jsonl` 的**新增条目**为证据，不以 RPC 返回 `ok` 为准。
   - **两个坑**：PowerShell 的 `ConvertTo-Json` 会把空嵌套对象序列化成网关不认的形状
     （报 `Remote payload must contain exactly one plain-object args field`），所以
     body 手写；**换 `node_modules` 不会让运行中的宿主换代码** —— Web 要重启
     `dsh web`，Desktop 用 `plugin_manager` disable→enable 重挂载。
   - **通道确实不通时**：如实报告阻塞（原始错误 + 已试路径），把可复制的验收步骤交回
     出品人；不把"没测"说成"测过"。
4. **安装到 DSH Desktop（仅限出品人批准）**：未经出品人批准，禁止更新安装到 DSH Desktop；
   如果出品人明确指示更新安装到 DSH Desktop，则应经由 plugin-manager 安装启用。
   **真实 Electron 验收必须显式 opt-in**；默认自动化测试只能使用临时目录与 fake adapter，
   不得以运行测试为名连接、停用或重启生产 Desktop。

**Web 实机测试闸门（防止测试成本爆炸）**：

- 每条测试必须设**合理的 timeout**；超时即判定失败或中断，不允许无限等待。
- 必要时**主动中断测试会话**（kill / 关闭会话），并把中断原因与已得结论写入报告。
- **单个版本的 Web 实机测试总时长不超过 30 分钟**（含创建会话、调用、等待、
  重试）。超预算即收束为"已验范围 + 未验范围"的结论，不得擅自延长。
- 这 30 分钟是**本项目的开发验收预算**（测 auto-upgrade 自己）。它与产品运行期的
  `budget.webRealMachineMinutes`（默认 60 分钟、可配）**不是同一个数**：后者是
  auto-upgrade 工作时留给「验证别人的插件/本体」的预算，为低配机器与低模型预算的
  用户留余量。**产品参数放宽不等于开发验收放宽。**
- 确有必要增加预算时，**向出品人申请**，说明已用时长、剩余待验项、预计追加量；
  获准后按批准额度执行并记录。

- 不允许跳过第 2、3 级直接做 Desktop 验收；不允许把"自动化测试通过"表述为
  "已实机验证"。
- 实机验证的证据形态：会话 id、`skills/list` 的返回摘要、工具调用与返回摘要、耗时、
  落盘产物（报告 / journal 新增条目）、UI 类附截图或结构描述。

## 5. 环境纪律与回滚优先

- **改动已安装环境前先留退路**：备份 profile 的 `package.json` 与
  `cordis.patch.yml`，记录时间戳；保留 `.prev-<ts>` 目录直到下一次升级成功。
- **DSH 本体升级**：先 `disable` 全部插件（**包括本项目自身**），确认本体能启动，
  再按批次启用并逐批验证；全程随时可回滚。
- **只升插件或升自身**：**先升影子，再升自己**。自更新由会话之外的脚本执行，
  不在进程内替换正在运行的宿主或自身。
- **每次升级必须留下本地证据文件**（journal、报告、基线、快照），并在
  `$DSH_HOME` 根目录维护一个**用户一眼可见的入口文件**；工作流中断时，该文件是
  人工介入或第三方 Agent 救援的第一入口。
- **破坏性操作先确认**（删除、覆盖、移动、批量替换），除非它落在本项目已批准的
  产品行为内（例如候选目录内的临时文件清理）。

## 6. 实证优先（Evidence over assertion）

- 关于状态的任何结论都要有**可复核的证据**，而不是记忆或推断：
  - 仓库状态 → 实际跑 `git log` / `git status`；
  - 功能可用 → 实际调用一次并把返回读出来；
  - 安装成功 → **构建产物与已安装文件的哈希逐一比对**，而不是"拷过去了"；
  - 兼容性 → 实际跑目标版本的 `--dump-config` 闸门，而不是查文档推断。
- **不确定就说不确定**；失败要如实、完整地报告，包括失败的原始错误文本，
  不绕过、不改断言去迎合结果。
- 报告结论时**带上数值与路径**（版本号、提交号、通过数、文件、哈希、耗时），
  让出品人能独立复核。

## 7. 追根因，不打补丁

- 症状出现时，**逐层定位到机制层的根因再修**，不用"看着像好了"的绕过。
- 定位到哪一层，就在那一层修：根因在数据构造层，就不要在渲染层打补丁。
- 每次排查都问：这是**什么时候开始错的**？如果答案是"从第一天就错"，那要修的
  是最初的设计，而不是最近一次改动。
- 排查过程要产出**结论**（试过什么、为什么不行），避免重复走同一条死路。

## 8. 交付清单（每次改动都走完）

1. **改动过依赖声明时**（`package.json` 的 dependencies / devDependencies /
   peerDependencies / optionalDependencies）：先同步锁文件，再
   `pnpm install --frozen-lockfile --ignore-scripts` 复现 CI 安装检查，**必须通过**。
   依赖声明没动时跳过本步。
2. 构建（本项目暂无客户端 bundle，无构建产物时可跳过并在报告中说明；一旦产生构建
   产物，必须与源码同批提交，不得留下"源码已改、产物是旧的"的状态）。
3. 跑全部测试（§3），全绿。
4. 按 §2 调整版本号；同步 `CHANGELOG.md` 与 README 首屏版本。
5. `plugin_check` 自查打包元数据（§4 第 1 级）。
6. `pnpm pack` 出 tarball。
7. 安装到 **DSH Web 影子 profile**：备份 → 安装 → 哈希比对。
8. **Web 实机验证**（§4 第 3 级，受 30 分钟闸门约束）。
9. **DSH Desktop 安装（仅限出品人明确批准）**：未获批准时跳过本步，不得直接改写
   Desktop profile；获批准时由 `plugin_manager` 安装启用，并逐文件哈希比对。
10. `git add -A && git commit`（提交信息说明改了什么、为什么）。**提交不以出品人验收
    为前提**：此时文件已装到 Web 影子 profile（如获批准还包括 Desktop）、证据已在报告里，
    先落本地历史，报告里才能带上 commit 号，也避免本地变更积压。
11. 向出品人报告：结论、证据（数值/哈希/会话 id/**commit 号**）、Desktop 验收状态、
    已知残留、下一版本候选内容。
12. **验收与 push / 打 tag**：出品人验收通过并明确批准后，才推送（§10）。验收不通过
    时，改动继续留在本地，按反馈修完再来一遍。

> 顺序的用意：**本地先固定，对外最后走**。commit 是本地动作，随时可改可退；
> push 是对外动作，必须等验收与批准。

## 9. 已知残留必须公示

- 无法立即解决、或经权衡后**有意接受**的问题，写入 `ROADMAP.md`，标明现象、
  影响范围与缓解手段，**不得静默丢弃**。
- 上游问题与本项目问题要分开定性；确认属上游的，记录结论与证据后结案，不要挂在
  本项目的待办里冒充未完成工作。

## 10. 权限边界与对外动作

- **`git push` 必须先问。** 本机已与出品人的 GitHub 仓库
  `neo805/dsh-auto-upgrade` 建立链接并授予 AI 通过 `git` CLI 直接操作推送的权限；
  权限存在**不等于**可以自行推送。提交（commit）可自行完成并保持本地领先；
  推送、打 tag、改远程属于对外动作，须经出品人明确批准。
- 仓库已推送至 GitHub：`neo805/dsh-auto-upgrade`（public，默认分支 `master`）。
  **首次推送已获批准；此后每次 push、打 tag 仍须逐次批准。**
- **不得**：未经批准 push、自行升大版本号、静默丢弃已知问题、把未验证的事说成
  已完成、在会话内直接替换正在运行的自身或宿主。
- 本项目产品会执行"停用插件、切换目录、重启宿主"这类动作，这是**产品行为**，
  由需求文档与 `policy.yml` 约束；**开发过程中的**同类动作仍受本节约束。

## 11. 文档与隐私

- **面向出品人的报告用中文**；仓库文档以中文为主，但 **`README` 必须中英双语**。
- **入库文档不得包含个人隐私或机器专属信息**：
  - 绝对路径中的用户名、真实姓名、邮箱、账号、token / 密钥；
  - 机器专属的运维日志、provider 凭据、回滚记录、会话全文。
- 写路径时用环境变量或占位符表达，例如 `$DSH_HOME/profiles/<profile>/…`。
- **仓库内 `docs/` 是可追踪交付文档**（需求、计划、设计、调研）；**机器专属运行
  证据**（快照、日志、journal、报告）只存在于 `$DSH_HOME/auto-upgrade/`，
  **不提交**。
- 提交前自检：这份文档如果被陌生人看到，会不会暴露出品人的个人信息或本机结构？

## 12. 沟通约定

- **结论先行**：先说结论与影响，再说依据与细节。
- **数值说话**：版本、提交号、通过数、哈希、耗时，能量化就量化。
- **不夸大**：不用"完美/彻底解决"这类词描述未经验证的结果；验证过了才说验证过了。
- **UI 类交付**：附组件结构与预期视觉效果，并把截图反馈纳入下一轮输入。
- 出品人指出规范层面的问题时，AI 应当**把结论固化进本文件**，而不是只记住这一次。

---

_本规范随项目演进；每次修订请在本文件中直接改动，并在提交信息中说明原因。_
