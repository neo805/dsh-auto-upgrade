# 人机协作规范 / Human–AI Collaboration Norms

> 本文件约定本项目的**出品人**（人类决策者）与 **AI 作者（编码 Agents）**
> 在 Vibe Coding 模式下的分工、验证与权限边界。它是双向约定，不是单方面流程说明书。
>
> 本文件只描述当前有效规范，不记录修订历史。

**English abstract.** This repository is developed in a human–AI pair-programming
("vibe coding") mode. The human is the **producer** (requirements intake and
product-level acceptance); the AI authors are the **coding agents** (requirements,
plans, implementation, tests, packaging, verification and reports). This document
states the norms both sides follow: an agent-suffixed versioning scheme, test-first
development, a fixed verification ladder (standardized tests → Web install → Web
real-machine verification → Desktop install → producer acceptance) with a hard
30-minute Web-verification budget, evidence-over-assertion reporting, rollback-first
environment discipline, a public record of accepted residue, and privacy boundaries
for committed documents.

---

## 0. 项目定位与形态基线

本项目是 **DSH 本体与插件的自动升级工作流**。产品形态固定为：

> **bundle 装载，skill 承载，脚本执行。**

- **bundle 装载**：以 DSH bundle 交付，`cordis.patch.yml` 只插一条隔离的 skill
  provider 行；`engines.dsh` 写宽，不引入精确 `peerDependencies`，不注册 service、
  不挂 engine hook、不做 UI。
- **skill 承载**：判断、审查、编排这类“每版都要重算”的知识放在 skill 与
  `references/`；随包 skill 只放“怎么判断”，绝不放“判断了什么”。
- **脚本执行**：确定性的扫描、快照、候选启动、A/B 比对、rename 切换与回滚由
  会话之外的 PowerShell 脚本完成；破坏性动作不在进程内自助完成。

**可删除性**是设计红线：删掉 bundle 行、`$DSH_HOME/auto-upgrade/`，并在人工确认后
删除 `$DSH_HOME/AUTO-UPGRADE-START-HERE.md`，本项目应完全消失。根入口文件是刻意
保留的救援入口，不静默自动删除，卸载步骤必须明确列出这第三个路径。

**永久不做 UI。** 不出面板、不出设置页；所有交互与配置经模型会话代办。

**防失效优先于补救。** 每次升级中观察到的失效模式，应沉淀为下一次升级的前置检查项
（症状 → 检查 → 判据）。

## 1. 角色与决策权

| 角色 | 职责 |
|---|---|
| **出品人**（人类） | 提交需求、裁定未决事项、批准版本位变化、批准 push/tag、在 Desktop 上做产品出口验收 |
| **AI 作者**（编码 Agents） | 撰写需求与计划、测试先行实现、构建打包、安装到 Web、与 Web 实机通信验证、准备 Desktop 验收、出具证据报告、本地提交 |

- **演进节奏由出品人控制**，控制手段是**需求提交**与**产品出口验收**。没有走完
  验证阶梯的版本不算交付。
- **AI 不得自行扩大需求范围。** 实现中发现的范围变化要回报出品人，回到需求文档
  重新审批，而不是“顺手做了”。
- **AI 对技术判断负责。** 出品人不承担“这个 API 还能不能用”这类判断；AI 也不把
  技术取舍包装成需求让出品人拍板。
- AI 是需求文档、开发计划与对外说明的主要撰写人；出品人保留否决与改写权。

## 2. 版本号治理

项目版本号形如 `X.X.X-agent.X`；新版本不再新增 `rc` 后缀。
`package.json`、`CHANGELOG.md` 标题、README 首屏与 git tag 必须一致。

| 情形 | 做法 | 示例 |
|---|---|---|
| AI/agent 做的修改 | 可自由递增 agent 序号，基三位不动 | `0.1.5-agent.4` → `0.1.5-agent.5` |
| 出品人明确指示 push 到 GitHub 的版本 | **第 3 位 +1，agent 重置为 0** | `0.1.5-agent.5` → `0.1.6-agent.0` |
| 大功能演进（第 2 位） | 必须先由出品人明确指示，再将第 2 位 +1、第 3 位与 agent 置 0 | `0.1.5-agent.5` → `0.2.0-agent.0` |
| 核心架构演进（第 1 位） | 同样须由出品人明确指示，再将第 1 位 +1、其余位置 0 | `0.9.0-agent.1` → `1.0.0-agent.0` |

- agent 序号使用非负十进制整数，按数值比较：`agent.10` 高于 `agent.2`。
  序号只增不减、不复用、不回退；一次交付只对应一个版本号。
- 同一版本号不得换内容重复打包。内容变化必须递增 agent 序号。
- 版本号只标识构建并按上表递增，不决定功能范围；需求实现仍按需求文档与 ROADMAP 推进。
  M4 的需求实现与项目版本号、agent 序号无关，不存在“自动升级候选版本”。
- 版本号写在 `package.json` 的 `version`；git tag 用 `v` 前缀同名，且只在出品人
  批准 push 时一并创建。
- 每次版本变更必须同步写 `CHANGELOG.md`（Keep a Changelog 结构：
  `Added / Changed / Fixed / Removed`，只记对外可见的变化）。
- 历史 `rc` 版本、changelog、事务记录与兼容 fixture 保持原样。
  `engines.dsh` 的宿主版本区间不受项目后缀规则影响；不得写精确 `peerDependencies`。

> **附注（版本迁移）：** `0.1.5-rc.3` 是最后一个 `rc` 开发版本；
> `0.1.5-agent.4` 是 agent 通道的首个工作版本。此注记只解释既有版本序列，
> 不改变上表规则。

[Keep a Changelog]: https://keepachangelog.com/

## 3. 测试先行

- **所有新功能**：先写测试（红）→ 实现（绿）→ 重构。测试必须先因“功能尚不存在”
  而失败；直接写出“一次就绿”的测试视为无效。
- **所有 bug 修复**：先补一个能复现该 bug 的回归测试，再修。
- 测试命令固定，显式 glob，不依赖目录参数：
  - JS/TS：`node --test "test/*.test.mjs"`
  - PowerShell：`pwsh -File test/ps/Run-All.ps1`
- 两者都适用时都要跑；交付报告给出本次实际通过数与总数，不以历史数字代替。
  README 只保留固定测试命令，不维护容易过时的计数。
- 纯文档、纯配置变更可豁免测试先行，但必须在交付报告写明豁免理由，并运行受影响的
  文档契约测试。

## 4. 验证阶梯（顺序固定，不可跳级）

默认生产环境是 DSH Desktop；DSH Web 用作影子检测 profile。若实际生产环境异常，
应向出品人核实验证环境。

每次交付按以下四级推进，上一级未通过不得进入下一级：

1. **标准化测试**：单元/集成测试全绿；构建通过；打包通过；`plugin_check` 自查。
2. **安装到 DSH Web**：备份 profile 的 `package.json` 与 `cordis.patch.yml`
   （时间戳 `yyyyMMdd-HHmmss`），安装，再逐文件哈希比对。
3. **Web 实机验证**：由 AI 直接与 DSH Web 通信（建会话、发指令、读回结果），
   不能只看日志。`/` 与 `/api` 对没有 cookie 的请求返回 `401`。
   - **取 token 换 cookie**：启动行形如
     `dsh web: http://127.0.0.1:<port>/?token=…`，用 `WebRequestSession` GET 该 URL
     获取 cookie，后续请求复用。**token 不写进报告、不贴进对话、不写入证据。**
   - **停宿主防呆**：必须按完整命令行确认目标是目标 Web profile 的宿主，绝不能按
     监听端口或进程名猜测。禁止对 Desktop host 或无法证明归属的进程执行停止动作；
     无法证明时交回出品人手工重启。
   - **调 RPC**：`POST /api/<endpoint>`，body 手写 JSON：
     `{"type":"client-request","rpcId":"<uuid>","method":"<endpoint>","payload":{"args":{…}}}`；
     `args` 里恰好一个 plain object；响应看 `result.ok` / `result.value`。
   - **核心端点**：`session/create`、`session/selectModel`、`session/prompt`；
     `session/wait` 读取完成回合。`session/create` 等 unary 方法走 HTTP，不走 WebSocket
     stream carrier。
   - **状态取证**：以 `skills/list` 的技能目录、会话返回、`reports/*-scan.md` 与
     `journal.jsonl` 的新增条目为证据，不以 RPC 返回 `ok` 为唯一依据。
   - **两个已知坑**：PowerShell `ConvertTo-Json` 可能把空嵌套对象序列化成网关不认的
     形状，RPC body 应手写；替换 `node_modules` 不会让运行中的宿主加载新代码，Web 需
     重启宿主；Desktop 用 `plugin_manager` disable→enable 重挂载。
   - **通道不通时**：如实报告阻塞（原始错误 + 已试路径），把可复制的验收步骤交回
     出品人；不把“没测”说成“测过”。
4. **安装到 DSH Desktop（仅限出品人批准）**：未获批准，禁止更新安装到 Desktop。
   **真实 Electron 验收必须显式 opt-in**；默认自动化测试只能使用临时目录与 fake
   adapter，不得以运行测试为名连接、停用或重启生产 Desktop。

**Web 实机测试闸门：**

- 每条测试设合理 timeout；超时即判定失败或中断，不允许无限等待。
- 必要时主动中断测试会话，并把中断原因与已得结论写入报告。
- **单个版本的 Web 实机测试总时长不超过 30 分钟**（含创建会话、调用、等待、重试）。
  超预算即收束为“已验范围 + 未验范围”，不得擅自延长。
- 这 30 分钟是本项目的开发验收预算，与产品运行期的
  `budget.webRealMachineMinutes`（默认 60 分钟、可配）不是同一个数。
- 确需增加预算时，向出品人申请并说明已用时长、剩余待验项与预计追加量。

不允许跳过第 2、3 级直接做 Desktop 验收；不允许把“自动化测试通过”表述为“已实机
验证”。实机验证证据包括：会话 id、技能目录摘要、工具调用与返回摘要、耗时、落盘产物
（报告 / journal 新增条目）。

## 5. 环境纪律与回滚优先

- **改动已安装环境前先留退路**：备份 profile 的 `package.json` 与
  `cordis.patch.yml`，记录时间戳；保留 `.prev-<ts>` 直到下一次升级成功。
- **DSH 本体升级**：先 disable 全部插件（包括本项目自身），确认本体能启动，再按批次
  启用并逐批验证；全程随时可回滚。
- **只升插件或升自身**：先升影子，再升自己。自更新由会话之外的脚本执行，不在进程内
  替换正在运行的宿主或自身。
- **每次升级留下本地证据**（journal、报告、基线、快照），并在 `$DSH_HOME` 根目录维护
  用户一眼可见的入口文件；工作流中断时，它是人工介入或第三方 Agent 救援的第一入口。
- **破坏性操作先确认**（删除、覆盖、移动、批量替换），除非它落在已批准的产品行为内
  （例如候选目录内的临时文件清理）。

## 6. 实证优先

- 关于状态的结论必须有可复核证据：
  - 仓库状态 → 实际跑 `git log` / `git status`；
  - 功能可用 → 实际调用一次并把返回读出来；
  - 安装成功 → 构建产物与已安装文件的哈希逐一比对；
  - 兼容性 → 实际跑目标版本的 `--dump-config` 闸门。
- **不确定就说不确定**；失败要如实、完整地报告，包括原始错误文本；不绕过、不改断言
  去迎合结果。
- 报告带上数值与路径（版本号、提交号、通过数、文件、哈希、耗时），让出品人能独立复核。

## 7. 追根因，不打补丁

- 症状出现时，逐层定位到机制层的根因再修，不用“看着像好了”的绕过。
- 根因在哪一层，就在哪一层修。
- 每次排查都问：这是什么时候开始错的？如果答案是“从第一天就错”，要修的是最初设计，
  而不是最近一次改动。
- 排查过程要产出结论（试过什么、为什么不行），避免重复走同一条死路。

## 8. 交付清单

1. **改动过依赖声明时**：同步锁文件，并
   `pnpm install --frozen-lockfile --ignore-scripts` 复现安装检查。
2. 构建；本项目无客户端 bundle 时跳过并说明。一旦产生构建产物，必须与源码同批提交。
3. 跑全部测试（§3），全绿。
4. 按 §2 调整版本号；同步 `CHANGELOG.md` 与 README 首屏版本。
5. `plugin_check` 自查打包元数据。
6. 打包出 tarball。
7. 安装到 DSH Web 影子 profile：备份 → 安装 → 哈希比对。
8. Web 实机验证（受 30 分钟闸门约束）。
9. DSH Desktop 安装（仅限出品人明确批准）；未获批准时跳过，不得改写 Desktop profile。
10. 本地 `git commit`（说明改了什么、为什么）。commit 不以出品人验收为前提。
11. 向出品人报告：结论、证据（数值/哈希/会话 id/commit 号）、Desktop 验收状态、已知
    残留、下一版本候选内容。
12. **验收与 push / tag**：出品人验收通过并明确批准后，才推送与打 tag。

> 顺序的用意：**本地先固定，对外最后走。** commit 是本地动作，随时可改可退；
> push 是对外动作，必须等验收与批准。

## 9. 已知残留必须公示

- 无法立即解决、或经权衡后有意接受的问题，写入 `ROADMAP.md`，标明现象、影响范围与
  缓解手段，不得静默丢弃。
- 上游问题与本项目问题分开定性；确认属上游的，记录结论与证据后结案，不挂在本项目
  待办里冒充未完成工作。

## 10. 权限边界与对外动作

- **`git push` 必须先问。** 本机与出品人的 GitHub 仓库已建立链接；权限存在不等于可以
  自行推送。
- 提交（commit）可自行完成并保持本地领先；推送、打 tag、改远程属于对外动作，须经
  出品人逐次明确批准。
- **不得**：未经批准 push、自行升大版本号、静默丢弃已知问题、把未验证的事说成已完成、
  在会话内直接替换正在运行的自身或宿主。
- 产品运行时会执行“停用插件、切换目录、重启宿主”这类动作，由需求文档与 policy 约束；
  开发过程中的同类动作仍受本节约束。

## 11. 文档、隐私与仓库布局

- **面向出品人的报告用中文**；仓库文档以中文为主，README 必须中英双语。
- **入库文档不得包含个人隐私或机器专属信息**：绝对路径中的用户名、真实姓名、邮箱、
  账号、token / 密钥；机器专属运维日志、provider 凭据、回滚记录、会话全文。
- 写路径时用环境变量或占位符，例如 `$DSH_HOME/profiles/<profile>/…`。
- 仓库内 `docs/` 是可追踪交付文档（需求、计划、设计、调研与本规范）；机器专属运行证据
  只存在于 `$DSH_HOME/auto-upgrade/`，不提交。
- 根目录只保留产品入口与治理文件：`README*`、`LICENSE`、`package.json`、
  `cordis.patch.yml`、`CHANGELOG.md`、`ROADMAP.md`、`docs/`、`lib/`、`scripts/`、
  `skills/`、`test/`。历史 tarball、日志、临时调试目录归入本地 `artifacts/`，该目录
  默认不提交。
- README 面向使用者与集成者；协作、验证与权限规则放在本文件，不复制到 README。
- 提交前自检：这份文档如果被陌生人看到，会不会暴露出品人的个人信息或本机结构？

## 12. 沟通约定

- **结论先行**：先说结论与影响，再说依据与细节。
- **数值说话**：版本、提交号、通过数、哈希、耗时，能量化就量化。
- **不夸大**：不用“完美/彻底解决”描述未经验证的结果；验证过了才说验证过了。
- **UI 类交付**：附组件结构与预期视觉效果，并把截图反馈纳入下一轮输入。
- 出品人指出规范层面的问题时，AI 应把结论固化进本文件，并同步 `CHANGELOG.md` 中的
  规范变化摘要。

---

_本规范只描述当前有效约定，保持准静态。修订直接更新正文；变更原因与影响记入
`CHANGELOG.md`，不在本文件保留修订史。_
