# dsh-auto-upgrade 开发计划

> **文档版本** v0.4（AutoUpgradeReady 技术路线）
> **对应需求** [REQUIREMENTS.html](REQUIREMENTS.html) v0.2（定稿）
> **第一作者** deepseek-v4.1-flash-1017 · **出品人** KEI · **日期** 2026-10-18
> **本轮增补** moonshotai-Kimi-K3.1-Pro · 2026-10-26（单 Web / 单插件技术路线讨论；
> R9 审查与任务设计）· DeepSeek-V4.1-Flash-1017 · 2026-10-26（R9 施工）
> · DeepSeek-V4.1-Flash-1017 · 2026-10-27（R10 施工与交付；R11 施工）
> · moonshotai-Kimi-K3.1-Pro · 2026-10-27（AutoUpgradeReady(action) 与模型接管循环讨论）
> · moonshotai-Kimi-K3.1-Pro · 2026-10-31（R14 代码审查、任务设计与施工前红灯测试）
>
> 本计划只回答「怎么做」。需求边界、决策门与验收标准以需求文档为准；两者冲突时，
> 需求文档胜，并回改本文。

---

## 0. 一页结论

1. **形态落地方式要修正一处**：随包 skill 不能用 `bundledSkillDir`——它是一个纯字符串，
   由 `resolve()` 按 **进程 cwd** 解析，而 bundle patch 是静态文件，安装路径因人而异。
   改用官方 `dsh-skill-badge` 的做法：**一条 `insert` 行 + 约 60 行注册器 +
   `import.meta.url`**。仍满足需求里「一条 insert、rank 600、隔离 provider、不注册
   service、不做 UI」的全部约束。
2. **可以零 dsh 依赖**：注册器不需要 import 任何 `@deepseek-ai/*`。badge 为了拿
   `BUNDLED_SKILL_RANK` 钉了 `peerDependencies`，我们改用字面量 `600` + 注释，
   于是**根本不存在版本闸门可拒的东西**。
3. **竞品里真正能搬的是「事务 + 门禁」**：`@linxin666/dsh-doctor` 的
   `transaction.ts` / `gates.ts` / `snapshot.ts` / `journal.ts` / `plan.ts` 五个文件
   把「候选 → 门禁 → 原子提升 → 回滚 → 审计」写全了，BSD-3 许可，语义可整体移植到
   PowerShell。**它没做的是基线对照**——那正是我们要加的那一层。
4. **首个里程碑 M0 只做只读**：扫描 + 快照 + 报告 + 入口文件，不碰生产。
   预计 3–4 个会话轮次，产出 `0.1.0-rc.1`。

---

## 1. 参考项目调研（读的是代码，不是 README）

调研方法：`npm pack` 取包 → 展开 → 从 `.mjs.map` 的 `sourcesContent` 还原原始
TypeScript → 逐文件读。下表的行号与结构均来自实际文件，可复核。

### 1.1 `@linxin666/dsh-doctor` 0.3.24（BSD-3-Clause）

| 文件 | 规模 | 它把什么做实了 |
|---|---|---|
| `src/core/transaction.ts` | 235 行 | 候选事务五相机：`created → staged → promoted → committed / rolled-back / failed / aborted`。提升 = 先把现役 rename 进 quarantine，再把 staging rename 进现役；**两步之前**先写一条持久化恢复意图（崩溃边界）；提升前断言 staging 与 profiles 同设备；回滚用补偿 rename，失败时再用 `discarded` 路径兜底 |
| `src/core/gates.ts` | 290 行 | 两道门。**Gate-1 `--dump-default-config`**：只跑 bundle 层、不解析用户 patch 层，所以坏 profile 挡不住它；**Gate-2**：隔离 home 启动 → 从 stdout 解析 `dsh web: http://127.0.0.1:<port>` → HTTP 探针断言 `__DSH_BOOT__` → SIGTERM 后要求优雅退出 0 → 再扫 fatal 模式。外部依赖全部注入，测试可无进程跑 |
| `src/core/snapshot.ts` | 214 行 | 快照只存清单文件（默认排除 `node_modules`/`.git`/`.pnpm`），逐文件 sha256，超过 1 MiB 只记录不存储，另存脱敏副本；还原时**先校验哈希再写**，不安全相对路径直接跳过 |
| `src/core/journal.ts` | 87 行 | append-only JSONL，`seq` 从最后一行推导，replay 遇到损坏行**计数而不抛错**——撕裂写不阻断恢复审计 |
| `src/core/plan.ts` | 147 行 | 诊断 → 确定性动作表（纯函数、稳定排序），`planHash = sha256Short(canonicalJson(actions))` 用来判断「是不是同一个计划」 |
| `src/core/hash.ts` | 72 行 | `canonicalJson` + 短哈希，计划与报告指纹都靠它 |

**它明确没做的**：基线对照。它的判据是「dump 过没过、启动过没过、修复成没成」，
全是**绝对断言**；没有「同一条探针矩阵在 A 与 B 上各跑一遍，比较偏离」这层。

**许可处理**：BSD-3。我们按语义重写为 PowerShell，不逐行复制；若将来复制任何片段，
保留版权声明并在文件头注明来源。

### 1.2 `dsh-plugin-guide` 0.3.35（Apache-2.0）

- `guide/migration-0.2.md`（34 KB）：分节 = 「事实表 → 对插件作者的后果 → 实践建议」，
  每条带 `path:line` 与提交号，取不到的标 `UNVERIFIED`。
- `guide/version-matrix.md`（24 KB）：核心框架是「**五个『最新』不是同一个东西**」——
  npm `latest` / `next` / `alpha` / master tag / 本机实际，并指出子包 `latest` 被冻结的陷阱。
- `SKILL.md` 开头就是「先认版本」的判据表；bundle 的 patch 只 insert 自己一行，
  技能正文随包放在 `SKILL.md` + `guide/` + `references/`。

**取用方式**：格式与判据框架照搬进我们的 `references/`（Apache-2.0，注明来源与版本），
**不搬运它的 34 KB 内容本身**——那是它的产品，我们只保留自己的失败族。

### 1.3 `awesome-dsh-plugin-feed` 0.20261017.3（MIT）

- `data/market.json`：`schema_version / generated_at / source_fetched_at /
  source_repo_count / pool_count / entries`
- `data/packages.json`：`entries` 以 `owner/repo` 为键，值是 `packages[]`，每项含
  `profile / install / source / command`，外加 `status`（`readme-verified` /
  `repo-fallback`）、`verified_date`、`verified_via`、`note`。

**取用方式**：只在「新装」流程当**校验参考**（用户点名包时确认它确实存在、来源是哪），
不集成市场、不做推荐。它的价值是把「repo → 可安装目标」的映射现成给你。

### 1.4 `dsh-plugin-check` 0.1.0（MIT，本机已装）

- 注册表接口：`GET {origin}/api/v1/plugins/{packageName}.json`
- 五类 findings：`patch-shipped`、`rows-resolvable`、`client-half-shipped`、`prebuilt`、
  `stale`（`compat.findings[].status === 'stale'`）

**取用方式**：不复制代码，直接**调同一个 API** 作为扫描的增强输入（它答「这个包本身健不健康」，
我们答「该不该升」）。

### 1.5 官方 `@deepseek-ai/dsh-skill-badge`（MIT，随 0.2.1-rc.2 发货）

53 行的完整注册器：

```js
const PROVIDER_NAME = "dsh-badge";
const SKILL_BODY_URL = new URL("../assets/dsh-badge.md", import.meta.url);
const RESOURCE_BASE = { kind: "directory", path: fileURLToPath(new URL("../assets/", import.meta.url)) };
const CANDIDATE = {
  name, description,
  invocation: { modelInvocable: true, userInvocable: true },
  provider: PROVIDER_NAME, source: "bundled",
  resourceBase: RESOURCE_BASE, rank: BUNDLED_SKILL_RANK, locator: SKILL_BODY_URL,
};
const provider = { name: PROVIDER_NAME, list: () => [CANDIDATE],
  async get() { return { ...CANDIDATE, content: await readFile(SKILL_BODY_URL, "utf8") } } };
const inject = ["skills"];
function apply(ctx) { ctx.skills.registerProvider(() => provider); }
```

**这是我们要复用的形态**（同构实现，不引入 import）。

### 1.6 自家 `dsh-effort-router` 0.2.14

- `cordis.patch.yml`：一条 `insert`（`id` + `name`）。
- `package.json`：`engines.dsh = ">=0.2.0-rc.1 <0.3.0-0"`，`files` 白名单。
- `test/*.test.mjs` 12 个文件，`node --test` 直跑，无测试框架依赖。

**取用方式**：脚手架、测试布局、版本与 CHANGELOG 纪律直接沿用。

### 1.7 `dsh-undo-savepoint` 0.5.0（MIT，补充调研 2026-10-25）

调研方法：`npm view` + `npm pack` 到系统临时目录，逐文件只读阅读；未安装、未挂载、
未运行其测试。版本 `0.5.0`，MIT（Copyright (c) 2026 lire1131），无运行时依赖。
它的定位是「配置/插件代码被改坏后的文件级撤销与崩溃急救」，与我们的
「新版本要不要装、装得对不对」不是同一层：它的恢复实现是逐文件
`write tmp → rename`（`lib/core.mjs:203-299`），没有本项目的目录级事务与恢复意图；
我们的 profile 两次 rename 仍是更强的机械件，不能替换。

**已核实的可借鉴机制（只取判据，不取实现）**：

| 机制 | 出处 | 对我们的用法 |
|---|---|---|
| 启动硬失败静态预检：manifest BOM/JSON/shape、bundles 可解析、`dsh.bundle.patch` 存在、`link:` 悬空、重复 loader id、上次启动未完成；每项标 `fixable`，修前快照、修后复检 | `lib/health.mjs:1076-1248`、`:1254+` | 作为 G1 在 `--dump-config` 前的**离线快检**候选；只取检查项形状，不照搬「解析不到即硬失败」 |
| bundle 解析口径：安装目录优先、profile 次之；`dsh.bundle.patch` 同时接受字符串和数组；宿主托管的官方 `@deepseek-ai/dsh-*` 不可解析不算异常（分可解析 / 宿主托管 / 真缺失三档） | `lib/health.mjs:694-737`、`:667-670` | 补扫描器的 bundle 可解析性判定；与本项目现有 `--dump-default-config` 证据并用 |
| FR-5.1「全停插件」的落盘姿势：bundles、profile patch、home patch 三面同改；三份备份；不可解析条目先中和；`homeFingerprint` 防跨机；桌面 profile 在写盘前拒绝 | `lib/health.mjs:738-874` | 作为 M2 本体升级「全停 → 渐进启用」的实现参考，不引入其救援产品 |
| 五类秘钥形态正则，含排除 redact 占位符的负向前瞻 | `lib/health.mjs:1439-1462` | 用于 FR-7.6 的报告/快照落盘自检，不引入 vault |
| 崩溃三类签名（会话损坏 / bundle 检查 / patch 树） | `lib/health.mjs:59-64` | 追加到 `references/failure-families.md` 的失败族候选 |
| 注册器逐服务 try/catch + logger 降级，单服务签名变化不炸整棵插件树 | `lib/index.js:215-222` | 审议我们的 `apply()` 是否加同类降级；不能让技能注册失败拖垮宿主 |

**必须先重验、不得整段照搬**：它的预检依据是 0.1.5-rc.2 / desktop 0.2.0-rc.2。
本机 DSH 0.2.1-rc.2 的 `@deepseek-ai/dsh-app-boot` 会把 bundle 解析/兼容错误收进
`skippedBundles`（`dsh-app-boot/lib/index.js:1020-1040`），所以「解析不到即硬失败」
不成立；其它检查项也必须在 0.2.1-rc.2 上逐条实测后再进入 G1。

**不取**：blob 内容寻址库与孤儿 GC（我们只有 7 个小清单文件，收益低于复杂度）、
脱敏 + 本机 vault + 三道守卫（快照白名单本就不含 `.env`）、逐文件写回恢复（与本项目
rename 事务冲突）、watcher 自动快照、消息级撤销、局外 WebUI/GUI/快捷方式、会话 zstd
修复、对 DSH 本体产物打容错补丁、ZIP 导入导出、`engines.dsh` OR 链 + 版本豁免。
这些分别与「不碰 service 层」「不做 UI」「生产零改动」「哈希比对已安装文件」冲突，
或收益不足。

**排期建议**：在 M2 前安排一个轮次消化 A/B/C 三项与两个小项；它们补 G1 静态门和
FR-5.1 的实现细节，不新增对外产品面。若 G1 实测证明 0.2.1 已吸收相应硬失败，
则只保留检查清单作为报告字段，不增加新的阻断。

---

## 2. 形态修正：随包 skill 怎么装（有证据的结论）

### 2.1 问题

需求 §4.2 写的是「`cordis.patch.yml` 只插一条：隔离的 skill provider 行（rank 600）」。
直觉做法是插一条 `@deepseek-ai/dsh-skill-filesystem` 行，配 `bundledSkillDir` 指向包内
`skills/`。**这个做法不可移植。**

证据链：

1. `dsh-skill-filesystem` 的 Config 里 `bundledSkillDir: z.string()`——**纯字符串**。
2. 实现是 `resolve(bundledSkillDir)`，`resolve` 的基准是 **`process.cwd()`**（宿主进程工作目录），
   不是包目录。
3. bundle patch 是随包发布的静态 YAML，安装路径（`$DSH_HOME/profiles/<p>/node_modules/...`）
   因人、因 profile、因版本而异。
4. 全仓搜索 `bundledSkillDir`：只有该包自身与它的 README 出现，**没有任何随包 bundle 用过它**。

替代方案 `!!js` 也不行：`!!js` 表达式在**插件 ctx** 上求值，能拿到 `ctx.<service>` 与
`dshHomePath(...)` 一类入口，但拿不到「本包安装位置」；它不是通用模块解析器。

### 2.2 结论

采用 badge 模式（§1.5）：bundle patch insert **我们自己的一行**，由 `lib/index.js`
在 `apply(ctx)` 里 `ctx.skills.registerProvider(...)`，用 `import.meta.url` 定位包内
`skills/`。这样：

| 需求约束 | 是否满足 | 说明 |
|---|---|---|
| 一条 insert 行 | ✅ | `- id: auto-upgrade-skill / name: dsh-auto-upgrade` |
| rank 600 隔离 provider | ✅ | `rank: 600`（字面量），`providerName: auto-upgrade` 唯一 |
| 不注册 service、不挂 hook | ✅ | 只调 `ctx.skills.registerProvider`，返回 disposer 由 Cordis 管 |
| 不做 UI | ✅ | 无 client 半、无插槽 |
| 版本闸门免疫 | ✅ **强于原设想** | 注册器**不 import 任何 `@deepseek-ai/*`**，无 peer 可拒 |

### 2.3 与 badge 的两处刻意差异

1. **不 import `BUNDLED_SKILL_RANK`**：badge 为了它钉了 `peerDependencies:
   {"@deepseek-ai/dsh-skill": "0.2.1-rc.2"}`——这正是「升级当天被闸门拒载」的构造。
   我们写字面量 `600` 并注释出处（`dsh-skill-filesystem` README 的 rank 表）。若上游改
   语义，降级表现是「skill 仍在但排序变化」，不是加载失败。
2. **两个 skill，不是一个**：`dsh-auto-upgrade`（`modelInvocable: true, userInvocable: true`）
   承载判定；`dsh-auto-upgrade-apply`（`modelInvocable: false, userInvocable: true`）
   承载破坏性执行——**模型在技能目录里看不见它**，只有人打 `/dsh-auto-upgrade-apply`
   能触发。这是「人工闸门」的机制级实现，写进注册器的 candidate 里，不靠文档求自觉。

> 此项属实现细化，不改需求条款；需求 §4.2 的「一条 insert、隔离 provider、rank 600」
> 表述继续成立。若出品人认为需要显式记录，可在需求 v0.3 加一条 D10。

---

## 3. 架构

### 3.1 一次升级的时序

```
scan（纯只读）
  └→ plan（判定 + 预算 + 批次）      ← skill / 模型在这里
      └→ stage（复制到 shadow）      ← 脚本，生产零改动
          └→ verify（Gate-1/2 + A/B）← 脚本，失败即清理
              └→ approve（可选）      ← 模式=approve 时等人
                  └→ promote（rename×2 + 恢复意图）← 脚本，毫秒级
                      └→ postcheck（极简探针）→ commit / rollback
```

与需求 §6.2 的 G0–G6 对齐：scan+plan = G0–G4（判定），stage+verify = G5，
approve = 模式分支，promote+postcheck = G6。

### 3.2 仓库结构

```
dsh-auto-upgrade/
├─ package.json                 engines.dsh ">=0.2.0-rc.1 <0.3.0-0"；无 dsh 依赖
├─ cordis.patch.yml             一条 insert：auto-upgrade-skill
├─ lib/index.js                 注册 provider、两个 candidate、部署执行器
├─ skills/
│  ├─ dsh-auto-upgrade/SKILL.md          判定 runbook
│  ├─ dsh-auto-upgrade/references/       失败族·红线·决策表·报告模板
│  └─ dsh-auto-upgrade-apply/SKILL.md    人工闸门：破坏性动作的显式入口
├─ scripts/
│  ├─ Invoke-AutoUpgradeScan.ps1        只读扫描 + 快照 + 报告 + 入口保真
│  ├─ Invoke-AutoUpgradeVerify.ps1      候选构建 + 形状/目标校验 + dump/boot + finalize
│  ├─ Invoke-AutoUpgradeSwitch.ps1      promote + postcheck + commit / rollback
│  ├─ Invoke-AutoUpgradeRevert.ps1      committed 后独立 T2
│  ├─ Restore-AutoUpgrade.ps1           rollback / 终止事务 + live-base 健康
│  ├─ lib/AutoUpgrade.Core.psm1         纯函数：canonicalJson/hash/journal/lock/semver/脱敏
│  ├─ lib/AutoUpgrade.Artifacts.psm1    快照、报告、入口文件、state 所有权
│  ├─ lib/AutoUpgrade.Transaction.psm1  事务、指纹、提升、恢复、finalize
│  ├─ lib/AutoUpgrade.Evidence.psm1     attestation 写入/校验与场景绑定
│  ├─ lib/AutoUpgrade.Gates.psm1        dump/boot 闸门与进程执行
│  └─ lib/AutoUpgrade.Health.psm1       回滚后 live-base 健康证据
├─ test/
│  ├─ *.test.mjs                node --test：纯函数契约、schema、注册器形态
│  └─ ps/*.ps1                  无依赖断言 harness：事务、快照、故障注入
├─ forks/<plugin>.md            本地修改声明（入 git）
├─ docs/                        需求、开发计划、验收记录
├─ README.md / README.zh.md     中英双语
└─ CHANGELOG.md
```

### 3.3 脚本契约（统一输入输出）

所有脚本遵循同一条约定，方便 skill 只认 JSON、不认实现：

| 约定 | 规则 |
|---|---|
| 输入 | `-DshHome <path>`、`-Profile <name>`、`-TxnId <id>`、`-DshCommand <shim>`、`-OutputPath <path>`；Verify 另需 `-Plugin`/`-Spec` |
| 输出 | stdout 一行 JSON；字段随命令变化，但错误时至少有 `ok=false`、`phase`、`error`（拒绝原因尽量带 `status`/`next`） |
| 退出码 | `0` 成功/幂等 no-op · `2` 门禁、前置或健康复验的预期失败 · `3` 锁忙、参数冲突或所有权需人工裁决 · `1` 未知状态、损坏记录、意外 I/O、无效显式 Home、OutputPath 写入失败 |
| 日志 | 追加 `journal.jsonl`；脚本自身不打印人类话术 |
| 副作用声明 | 每个脚本文件头写明「读哪些路径 / 写哪些路径」 |
| DryRun | 零业务写入；与真实 mutation 使用相同 lifecycle owner 判定；Restore DryRun 仍持锁 |
| 恢复健康 | 物理 `rolled-back` 后另跑 `live-base` 探针；结果字段 `rollback.healthStatus/physicalMs/healthMs/totalMs`，失败转 ATTENTION 且不自动再提升 |

`Invoke-AutoUpgradeScan.ps1` 的 `-DryRun` 是默认值；只有 `Switch` 会动生产。

**两级时间预算，实现时必须分开命名**：`budget.candidateMinutes`（默认 15）与
`budget.webRealMachineMinutes`（默认 60）是**产品运行期**给被测目标留的预算，读
`policy.yml`；**开发验收**（测 auto-upgrade 自己）的 Web 实机预算是 **30 分钟/版本**，
由协作规范约束，**不读 `policy.yml`**、也不随产品参数放宽。代码里不要共用一个变量名。

### 3.4 事务模型（移植 doctor 的语义，PS 重写）

```text
created ──stage──▶ staged ──verify──▶ verified ──promote──▶ promoted ──postcheck──▶ committed
   │                  │                    │                    │
   │                  └──abort─────────────┴────rollback────────┘
   └────────────── abort（无副作用）
phase 记录在 record.phase；每次迁移先写 journal，再动文件。
```

硬性顺序（照搬 doctor 的崩溃边界设计）：

1. `beforePromote`：先把 `{txnId, profile, livePath, stagingPath, quarantinePath, phase: 'promoting'}`
   **原子写**到 `<txn>.json`——这是恢复意图。
2. `rename live → quarantine/<ts>/original`
3. `rename staging → live`
4. `postcheck` 通过 → `phase: committed`；失败 → 反向 rename，`phase: rolled-back`。

配套约束：

- 提升前断言 staging 与 `profiles/` **同卷**（不同卷直接拒绝，不做跨卷「rename」）。
- 实现里所有 rename 用 `[System.IO.Directory]::Move`（同卷原子）；跨卷直接拒绝提升，
  **不**用「复制 → 删除源」伪装原子切换。
- 回滚只做反向 rename，不依赖网络、不依赖旧版本可获取。

### 3.4.1 transaction manifest：统一事务契约（2026-10-26 批准）

**transaction manifest 是统一的生命周期描述，不是一种能让跨资源操作自动原子化的特殊文件。**
本设计不新增第二套平行事务库，而是以现有 `tx/<txnId>.json` 为基础，明确字段、读写路径、
状态迁移与恢复语义。单文件可以原子替换，但目录 rename、事务记录、验证授权、journal、
活动指针与入口文件没有一个共享的物理原子提交点；系统必须通过恢复协议收敛，不能假装没有中间态。

| 载体 | 权威边界 | 不得承担的职责 |
|---|---|---|
| transaction manifest | 记录 `txnId / kind / profile / target / paths / schema / phase / authorizationRef / identity / intent / steps / terminal / revertOf`；是生命周期与恢复意图的统一描述 | 不得脱离磁盘现场单独宣称 rename 已完成 |
| live / candidate / quarantine / discarded | 提供物理真实现场；与 manifest、身份指纹共同决定恢复动作 | 目录存在本身不证明内容仍属于当前事务 |
| 机器 attestation | 保存候选授权、Postcheck 健康等可核验证据；由 manifest 以路径 + 哈希引用 | 不用自然语言结论替代真实探针输出，不代替恢复记录 |
| `journal.jsonl` | append-only 记录意图、动作、失败与恢复过程 | 尾部可能撕裂或滞后，不单独作为物理恢复权威 |
| `state.activeTransaction` | 当前事务所有权与入口保护的指针/缓存 | 不证明没有其他非终态记录，不证明 live 健康 |
| `AUTO-UPGRADE-START-HERE.md` | 给人与接管模型提供 txnId、最后已知阶段、恢复命令和证据入口 | 是派生导航，不是最终事实；从它开始，但不得只信它 |

统一不变量：

1. **先写 action × resource × phase 判定表，再改实现。** DryRun、Confirm、Postcheck、Commit、
   Rollback、Restore、Revert 各自需要的目录形状、schema、身份、授权证据和允许的 runtime drift
   必须显式列出；统一不变量不等于把所有指纹合并成一个超级哈希。
2. **M1 在一个外层 `$DSH_HOME` 内只允许一个非终态事务。** 历史 `committed / rolled-back /
   aborted` 记录数量不限。Verify 在锁内发现既有 active/corrupt 事务时返回 exit 3；所有
   live-touching 命令必须在任何记录或目录写入前核验当前所有权，不得靠入口写入失败事后发现冲突。
3. **首尾标记采用 `created → intent/steps → terminal`，而不是两个布尔值。** 每次危险动作前写
   下一步 intent，动作后追加 step；`terminal=null` 只表示尚无完成证明，不等于必然失败或必然回滚。
4. **外部触发与人工判断分离。** 崩溃执行器不能自行续跑，必须由用户消息、启动/定时任务或另一
   脚本重新触发。触发后先跑只读恢复预检；仍在原批准范围内且现场可识别时可由脚本收敛，身份
   不符、现场歧义或动作超出原计划时返回 `manual`，不要求每次恢复都由模型重新判断。
5. **schema 必须有版本化读取与迁移语义。** 新增字段不得再以“不是当前版本”为由让所有在途
   事务一律转人工；每个旧版本在各 phase 能否恢复、补证据、迁移或只能人工，必须有明确表格和测试。

### 3.4.2 Committed 后 revert：独立反向事务（2026-10-26 批准）

Committed 后 revert 指插件升级已经 committed 后，用户又要求从新版退回旧版。它**不是 Git revert，
也不是重开旧 committed 事务**。设原事务为 T1，回退必须创建新的 T2：

- T2 使用新的 `txnId`，记录 `kind=revert` 与 `revertOf=T1`；T1 保持 committed 历史，不改写其终态。
- T2 创建前重新证明：当前 live 仍属于 T1 提升后的候选，T1 quarantine 仍属于 T1 的原版，且
  Home/profile/路径归属、目标插件与同卷条件都符合。现场已被后续事务接管或证据不足时，零 rename
  fail-closed。
- T2 把当前 live 登记为自己的 base 与恢复点，把 T1 原版登记为自己的 candidate；实际切换仍只通过
  T2 的 durable intent 和两次目录 rename 完成。当前新版必须保留为 T2 quarantine，使 revert 自身
  失败时可恢复，也为后续 redo 留下来源。
- T2 成功后经过 Postcheck 才能 committed；失败则恢复 T2 切换前的新版。恢复不依赖网络、snapshot
  replay 或逐文件写回，不采用 `dsh-undo-savepoint` 的逐文件恢复替代目录事务。

```text
T1: 1.0 → 1.1 → committed（历史保持不变）
                         │
                         ▼
T2: 验证 live=1.1、T1 original=1.0 → 写 T2 intent
    → live(1.1) → T2 quarantine → T1 original(1.0) → live
    → Postcheck → T2 committed；失败则反向恢复到 1.1
```

`dsh-undo-savepoint` 对本设计的主要借鉴是：**恢复前保护当前状态、执行前重新确认目标、保留 redo
来源并如实报告恢复结果**。它面向任意保存点的逐文件恢复与本项目的目录级 revert 不是同一层。

### 3.5 门禁实现（G1/G5）

| 门 | 命令 | 判据 | 超时 |
|---|---|---|---|
| G1-a 静态（bundle 层） | `dsh --profile <p> --dump-default-config` | 退出 0 且 stdout 为非空、顶层 YAML 序列（宿主序列化器负责 YAML 语义；空/垃圾/映射拒绝） | 30 s |
| G1-b 静态（用户层） | `dsh --profile <p> --dump-config` | 退出 0；记录 `patch: entry <id> not found` 警告数 | 30 s |
| G5-a 候选启动 | 隔离 `DSH_HOME` + `dsh web --port 0 --no-open` | stdout 出现 `dsh web: http://127.0.0.1:<port>`；HTTP 200 且正文含 `__DSH_BOOT__`；SIGTERM 后退出 0；stderr 无 `fatal load failure` / `did not activate` | 45 s（可配） |
| G5-b A/B 探针 | 同一矩阵对 A/B | 差异分四类（回归/官方吸收/警告/既有失败），只有「回归」否决 | 每探针 60 s |

候选环境变量固定加 `DSH_TELEMETRY_DISABLED=1`（照搬 doctor，避免候选制造遥测噪音）。

**已实测确认**（2026-10-18，本机 0.2.1-rc.2）：三个 dump 开关都存在；
`--dump-default-config` 能打印 bundle 层；`__DSH_BOOT__` 确实在已安装的
`dsh-client-modules/lib/client.js` 里。

### 3.5.1 四场景证据链（2026-10-26 批准）

统一使用 A、A₀、B₀、B 四个场景角色。证据设计追求**范围明确、可复核的有限保证**，不要求数学上
证明所有行为等价；出品人可接受探针范围之外的剩余风险，但证据缺失、错绑或未执行不得被包装成
剩余风险。

| 阶段 | 要建立的命题 | 证据含义 |
|---|---|---|
| A → A₀ | `A ≈_P A₀` | 在探针集 P 下，未修改影子与生产没有不可解释差异；Home、端口、会话 ID 与静音策略等声明差异不参与误判。这是复制保真门，不要求字节完全相同 |
| A₀ → B₀ | `diff_P(A₀,B₀)` 仅含预期 Δ 且无回归 | 同一矩阵比较未修改影子与升级候选；结论是“未发现所定义的回归”，不是所有功能绝对正确 |
| B₀ → B | `B₀ =bytes B(t₀)` + 部署身份相符 | 同卷 rename 提供提升瞬间的物理连续性；路径敏感配置、链接目标与后续宿主写入仍需另行检查 |
| B 的生产健康 | `H_Q(B)=passed` | 对实际激活后的 live 运行 Postcheck；只证明探针集 Q 覆盖的健康级别，不外推未来、全部功能或 Desktop |

所有场景共用一种机器 attestation 外壳，至少包含：

- `schemaVersion / attestationId / txnId / scene / profile / hostDescriptor`；
- `artifactIdentity`（按阶段选择 manifest、ownership、candidate-content 或激活后身份）；
- `probeSuiteId / probeSuiteVersion / planHash / normalizationVersion`；
- `status / startedAt / finishedAt / rawEvidencePath / rawEvidenceHash / error? / parentAttestations[]`。

机器 attestation 放在 `$DSH_HOME/auto-upgrade/attestations/`，由 transaction manifest 记录路径与
SHA-256；Markdown 和人类报告是可重建视图，不作为授权权威。`scene` 固定为 `live-base /
shadow-base / shadow-candidate / live-candidate`，并以 `derivedFrom / promotedFrom` 串起证据链。

### 3.5.2 固定骨架与 Skill 现场判断的分工（2026-10-26 批准）

原则是：**模型决定“问什么问题”，脚本证明“实际问了没有、回答是什么”，固定门禁决定
“这些证据是否足够进入下一状态”。**

| 层 | 确定性脚本负责 | Skill / 现场模型负责 |
|---|---|---|
| 证据与身份 | attestation schema、scene、txn/profile/host/artifact 绑定、哈希、持久化、脱敏、父证据链 | 不得自行补写身份、伪造执行结果或用叙述替代证据 |
| 通用结构探针 | 能稳定采集的工具、skill、配置、加载状态、插槽与导出能力的目录和集合 diff | 指出目标插件最重要的能力面，决定哪些结构项与本次升级相关 |
| ProbePlan | 校验计划 schema、安全策略、超时与允许动作；在 A/A₀/B₀/B 执行相应计划并保存原始返回 | 根据当版工具/schema、配置、失败族，选择少量只读语义探针、安全输入与预期观察点，产出带 planHash 的计划 |
| 规范化与机械 diff | 集合增减、加载状态变化、schema 变化、错误/超时、结果哈希；明确工具消失和探针失败等硬失败 | 对返回结构、默认行为、官方吸收、既有失败等语义差异分类 |
| 未知与副作用 | 未获真实输出的项目不得记 passed；未知动作 fail-closed | 将写数据、外呼、账号授权、Desktop 原生行为或未知副作用标为 pending / U3 / U4，不得猜测通过 |
| 最终门禁 | 缺失、错绑、计划未执行、硬回归、健康未通过时禁止前进；显式豁免也要落证据 | 只解释歧义和撰写报告，不能以“风险可接受”绕过固定门 |

执行顺序固定为：`Skill 提议 ProbePlan → 脚本校验并执行 → 脚本生成机械事实与 diff →
Skill 解释语义 → transaction planner 机械判定`。长期不为每个第三方插件维护 PowerShell 特判；
新失败族优先沉淀为 Skill references，而不是增加脆弱的插件名分支。

### 3.5.3 Postcheck 是 Commit 的健康硬门（2026-10-26 批准）

Postcheck 是候选已经 promote 为 live 后、Commit 前执行的提升后复验。Commit 只表示在有限证据下
接受剩余风险并保留新版，不表示所有功能已被完备证明；但**约定的最低健康标准不得跳过**。

- attestation 必须绑定 `txnId`、`scene=live-candidate`、当前 live 身份、hostDescriptor 和探针套件；
  控制台的一段成功文本不构成充分证据。
- `passed` 只获得 Commit 资格，不等于必须自动 Commit；`failed` 按策略 Rollback；
  `notRun / interrupted / unknown / stale / 证据错绑` 均禁止 Commit，可重新复验或选择回滚。
- **Postcheck 是 Commit 的必要条件，不是充分条件。** 它只补 G6，不替代需求 G5 的 A/B；A/B 尚未
  恢复前，本机制只用于出品人逐项批准的人工工程彩排，不得开启自动生产升级或宣称 M1 已闭环。
- 保留 `Confirm -Postcheck` 的便捷路径，同时提供 promoted 状态下独立重跑 Postcheck 的入口，覆盖
  提升后崩溃、证据缺失或证据过期。Commit 必须重新核验 attestation 哈希与当前 live 身份。
- rc.7 的 BootGate 只能作为 `boot-web-v1` 级健康证据，不能改名为工具级 A/B、正常生产宿主完整
  健康或 Desktop/Electron 健康。后续扩大 Q 的探针范围必须显式记录 suiteVersion。
- Rollback/Revert 同样不得只凭反向 rename 就宣称生产健康；恢复原目录后仍要执行相应复验。

### 3.5.4 AutoUpgradeReady(action)：标准脚本与模型接管循环（2026-10-27 讨论定稿，未实施）

`AutoUpgradeReady(action)` 表示**当前现场是否适合执行某一个标准动作**，不表示整个 DSH
健康，也不是一个全局 `DSH ready` 布尔值。宿主健康不等于旧事务可以 Commit；宿主停止时也可能
正适合目录提升。状态哈希是 readiness 的必要证据之一，但不是 readiness 本身。

分线依据是**机械可判定还是需要语义解释**，不是复杂程度：复杂但确定的工作仍由脚本承担；
简单但涉及含义、意图与风险接受的工作由 Skill/模型负责。用户拥有现场的最高控制权；插件可以
拒绝继续或紧急停车，但不得为了回到旧计划而自动回滚 foreign live、覆盖用户的新状态。现有
apply 人工闸门与协作权限约束不变。

#### A. 输出契约与有限性（独立审查后冻结）

每次评估针对一个明确 action 返回 `ready / deny / model-required` 之一，并携带
`schemaVersion=1 / action / readyClass / preview / decision / reasonCode / facts / lastDurableStep /
missingEvidence / allowedNextActions`：

- `ready`：唯一授权态，只允许执行一个有界标准步骤，随后必须做写后验证；只能配 `OK` 或
  `ALREADY_TERMINAL`，且 `missingEvidence=[]`。
- `deny`：明确违反硬约束，模型可解释但不能建议绕过；不得调用 executor。
- `model-required`：现场超出标准路径或无法可靠分类，脚本停止新的副作用并交模型接管；
  **model-required 不等于模型可以直接放行，也不保证存在非空标准后继。**

对固定 readiness schemaVersion，标准 action 集合 A、六个 family、三种 decision、每动作
reasonCode、事实字段、规则表和 `allowedNextActions` 都是显式有限集合；每个 next action 都属于 A，
空数组合法且只表示“允许重新求值的候选”，不是已获得的执行能力。任何表外 action、未知分支、
必需事实缺失/不可读或规则求值异常均不得返回 ready。闭合只表示标准执行器不会走出已声明动作及
重评估边，不表示外部状态有限、所有现场均可自动恢复，也不追求通用动作 DSL。

标准 action 固定为以下 9 个；DryRun 是同一 action 的 `preview=true`，不新增 family：

| action | readyClass | 独立规则摘要 |
|---|---|---|
| `SCAN` | `SCAN_READY` | 只授权有界证据写入和现场观察，不授权恢复 mutation；一般观察不能代替 RECOVER preview 的执行资格判定 |
| `VERIFY` | `VERIFY_READY` | 创建/安装/shadow/dump/boot/freeze/finalize；NoBoot 只产 rehearsed，不得 Promote |
| `REVERT_CREATE` | `VERIFY_READY` | committed T1、live=T1 candidate、T1 quarantine=T1 base；创建独立 T2，Confirm 另走用户 apply |
| `PROMOTE` | `PROMOTE_READY` | preview/execute 共用 planner 和 lifecycle owner；execute 额外要求锁与用户 apply，且每个 rename 前重评 |
| `POSTCHECK_LIVE_CANDIDATE` | `POSTCHECK_READY` | promoted、activated identity、probe plan、attempt/intent；passed 只给重评 COMMIT 的资格 |
| `COMMIT` | `COMMIT_READY` | 首次要求 activated shape/ownership、当前 passed live-candidate attestation 和 host binding；already-committed retry 只修 journal/entry/active，不重验旧 live |
| `RECOVER` | `RECOVERABLE_READY` | 直接映射有限 recovery planner action；manual→model-required，committed→deny 并给 REVERT_CREATE preview |
| `CLOSE_FAILED` | `RECOVERABLE_READY` | 独立人工出口：supported schema + failed + manual + candidate 不存在 + live 存在 + 用户授权；**不要求 live=base，绝不修改 live** |
| `POSTCHECK_LIVE_BASE` | `RECOVERABLE_READY` | 与物理恢复分开：rolled-back、无更新 owner、live 精确匹配 base、probe/evidence 可执行；运行后再过独立 validator |

终态 Restore/Rollback retry 同属 RECOVERABLE，但必须区分 noop、entry repair 和 health-repair；
有更新 owner 时不得重探旧 live 或覆盖新 entry。ready 列表只是 family 能力目录，不是一张批量
通行证；Confirm 内部仍须在每个副作用边界重新求值。

输出 envelope 另遵守：

- `reasonCode` 只允许 `OK / ALREADY_TERMINAL / INVALID_ACTION / INVALID_CONTEXT / LOCKED /
  SCHEMA_UNSUPPORTED / PHASE_CONFLICT / OWNER_CONFLICT / APPLY_AUTHORIZATION_MISSING /
  EVIDENCE_MISSING / EVIDENCE_INVALID / POSTCHECK_REQUIRED / IDENTITY_MISMATCH / FOREIGN_DRIFT /
  RECOVERY_AMBIGUOUS / HOST_BINDING_INVALID / PROBE_PLAN_INVALID / CLOSE_FAILED_NOT_APPLICABLE /
  LIVE_BASE_HEALTH_FAILED / EVALUATION_UNKNOWN`。
- `facts` 只允许 `txnId / phase / activeOwner / liveIdentity / candidateIdentity / hostBinding /
  evidenceStatus`；`lastDurableStep` 和各事实值按 action 子规则收紧，不能把任意异常文本当控制字段。
- `missingEvidence` 只允许 `VERIFICATION_REPORT / CANDIDATE_IDENTITY / BASE_IDENTITY /
  LIVE_CANDIDATE_ATTESTATION / LIVE_BASE_ATTESTATION / HOST_DESCRIPTOR / PROBE_PLAN /
  APPLY_AUTHORIZATION / RECOVERY_INTENT`；`allowedNextActions` 每项只含 `{action, preview}`。
- 每动作规则表固定求值顺序和 primary reasonCode 优先级；不得靠正则解析 planner 的自由文本
  errors/reason 来拼 code，应让内部 planner 返回结构化代码并复用现有 planner/validator。
- apply 仍是外层用户专用入口的授权信号，PowerShell 不声称能证明人的意图。本阶段不新增另一套
  授权协议；readiness 只机械检查该信号是否存在，并与 action、txn、preview 和当前 plan 重新绑定。
- host 条件固定为 `currentHostDescriptor == approvedHostDescriptor`，无法唯一解析即
  `HOST_BINDING_INVALID`；probe plan 的可实例化不等于语义充分，充分性仍由 Skill/模型判断。

#### B. 插件 ↔ 模型接管循环

```text
模型提出目标与计划
  → 脚本从当前磁盘重新评估 AutoUpgradeReady(action)
    → ready：执行一个有界标准步骤 → 写后验证并返回事实/下一状态 → 重新评估
    → deny：拒绝并报告硬约束
    → model-required：紧急停车并保留现场
      → 模型以已有权限进行非标准排查、修复与指挥
      → 脚本重新读取现场并评估，不能凭模型“已修好”的声明恢复标准操作
```

live-base 健康失败意味着标准流程已经终止，不应由脚本自行创建新事务继续升级或假定旧事务可以
自然重试。模型接管后，可以调查、改变计划或放弃，但重新进入标准流程前必须重新满足某个
`AutoUpgradeReady(action)`。因此 `newer terminal owner` 不应成为预期闭环内的常规状态；它主要是
用户中断、另一 Agent/进程或旧命令在新事务完成后重试时需要识别的漂移边界。

脚本在下列有副作用边界重新检查，而不是承诺持续监控整个文件系统：获取锁后任何写入前、写
intent 前、每次 rename 前、外部进程或 probe 返回后、Commit/终态发布/旧事务重试前。检查失败
立即停止新的副作用，报告最后完成步骤与漂移事实；不得自动覆盖 foreign live。该机制是有限采样，
不宣称解决 ABA。

#### C. 证据可追加性与 transaction manifest 的后续覆盖范围

证据是否可追加不能在执行前被二元保证。已知静态阻断可提前 deny；其余情况由 transaction
manifest 的 intent、steps、证据引用和写后逐资源事实处理。raw/main/tx/journal 的部分持久化必须分别
呈现，不能用一个 `appendable=true/false` 推断整个动作成功或失败。首个 intent 无法持久化时不得
发生后续生产副作用；terminal 缺失只表示尚无完成证明，不直接等同于事务结构损坏。

既有 transaction manifest 已覆盖 Promote/Rollback、pending→final 和磁盘恢复，但下列“应覆盖而未
覆盖”的部分列入下一小阶段施工范围，具体实现顺序在施工任务中拆分：

1. 为 Postcheck 登记本轮 intent/attempt，并把 raw、主 attestation、tx reference、写后 validator
   纳入同一 finalizer；候选两条入口和 fresh/existing live-base 必须使用同一成功判据。
2. 为所有非只读动作补齐独立 schema 前置门，Postcheck 与 Commit 不得相互代偿；前置拒绝必须结构化
   返回，不能落入会写 failure entry 的通用 catch 而制造新副作用。
3. 将 readiness 输出、模型接管原因和允许返回的标准动作接入 Skill runbook；模型可建议非标准操作，
   但不得自行填写 ready、readyToPromote、gatePassed 或 attestation 授权字段。
4. 保留执行器第二次 recovery planning、Revert 连续性重读、候选 fresh hash 与 intent→rename→Save
   顺序；合并的是判据与 finalizer，不是删除磁盘复查或另建事务框架。

`AutoUpgradeReady(action)` 给宿主安装身份与 executor 部署提供了统一的检查和交还位置，但不自动
解决 HostDescriptor 分裂、证据新鲜度、部署固定路径空窗或 N/N+1 共存；这些仍按各自议题单独
评估，不能借 readiness 宣告顺带完成。

### 3.6 快照与回滚

- 快照范围：`profiles/<p>/` 下的**清单文件**（`package.json`、`cordis.patch.yml`、
  `pnpm-workspace.yaml`、`pnpm-lock.yaml`、`settings*.yaml` 等），排除
  `node_modules`/`.git`/`.pnpm`；单文件 >1 MiB 只记哈希不存内容。
- 快照 ID：`<profile>.<yyyyMMddHHmmss>-<hash8>`（hash 由清单内容算）。
- 还原：先逐文件校验哈希，再写；哈希不符即中止并报告，不写半套。
- 保留（rc.7 已实现）：每 profile 最近 5 份快照、30 组报告 JSON/MD 与 30 份 baseline；
  清理在扫描锁内、报告发布后执行，活动/损坏事务时暂停，删除动作入 journal。

### 3.7 审计与报告

- `journal.jsonl`：`{seq, at, phase, target, op, ok, detail, evidence}`；
  `seq` 从末行推导；replay 容忍撕裂行（计数上报，不抛错）。
- 报告三段式（需求 FR-7.5）：插件状态 / 功能变化 / 待决事项。
- 脱敏：报告写入前过一遍规则（绝对路径 → `$DSH_HOME/...`；`token|key|secret|password`
  值 → `[REDACTED]`；用户名段 → `<user>`）；规则可加，不允许关。

### 3.8 与 `@linxin666/dsh-doctor` 的接口对齐

- **不抢它的启动缝**：我们的 `Switch` 只做 profile 目录的 rename，不改启动器；
  若检测到它的受监管启动器在管这条缝（`~/.dsh` 下存在其状态文件），把切换结果写成
  它可读的 journal 记录，交由它的健康监控继续观察。
- **共享词汇**：`candidate / quarantine / promote / rollback / commit` 直接沿用，
  报告里不另造词。
- **不重复它的能力**：profile 修坏、patch 语法错误、bundle 行缺失 → 交给它，
  我们只报「这属于救援范畴」。

---

## 4. 复用矩阵（代码级）

| 来源 | 具体件 | 我们落在哪 | 方式 | 许可 |
|---|---|---|---|---|
| doctor `core/transaction.ts` | 五相机、quarantine、恢复意图、同卷断言、补偿回滚 | `Switch-AutoUpgrade.ps1` + `Restore-AutoUpgrade.ps1` | 语义移植（PS 重写） | BSD-3，注明 |
| doctor `core/gates.ts` | `runDumpDefaultGate` / `runStartGate` / `parseServerUrl` / `gateEnvironment` / `runToExit` | `Verify-AutoUpgrade.ps1` | 语义移植；正则与 `__DSH_BOOT__` 判据原样采用 | 同上 |
| doctor `core/snapshot.ts` | 排除规则、`maxFileBytes`、哈希清单、还原前校验、不安全路径跳过 | `Snapshot-AutoUpgrade.ps1`（含在 Verify 内） | 语义移植 | 同上 |
| doctor `core/journal.ts` | `seq` 推导、replay 容错 | `AutoUpgrade.Core.psm1` 的 `Add-JournalEntry` / `Read-Journal` | 语义移植 | 同上 |
| doctor `core/plan.ts` | 确定性排序、`planHash`、`samePlan` | `Plan-AutoUpgrade.ps1` | 语义移植 | 同上 |
| doctor `core/hash.ts` | `canonicalJson` + 短哈希 | `ConvertTo-CanonicalJson` / `Get-ShortHash` | 语义移植（须自研稳定序列化） | 同上 |
| doctor `core/fs.ts` | `movePath`（rename + EXDEV 回退）、`copyTree` | `AutoUpgrade.Os.psm1` | **待读该文件后**再定移植范围 | 同上 |
| `dsh-plugin-check` | 注册表 `GET /api/v1/plugins/{pkg}.json`、五类 findings | `Scan` 的可选增强 | 调同一 API，不复制代码 | MIT |
| `awesome-dsh-plugin-feed` | `packages.json` 的 `owner/repo → install` 映射 | 「新装」流程的来源校验 | 读取数据，不集成市场 | MIT |
| `dsh-undo-savepoint` 0.5.0 | pre-restore 后悔档、目标复核、redo、恢复结果分级 | Committed 后独立 revert 的语义参考 | 只取恢复语义；保留目录 rename，不取逐文件恢复/blob/vault/UI | MIT |
| `dsh-plugin-guide` | 「五个最新」框架、迁移缝的「事实→后果→实践」格式 | `skills/.../references/` | 引用 + 改编 | Apache-2.0，注明 |
| 官方 `dsh-skill-badge` | 53 行注册器形态、candidate 字段、`resourceBase` | `lib/index.js` | 同构实现（去掉 peer import） | MIT |
| 自家 `dsh-effort-router` | 脚手架、`engines` 宽区间、`node --test` 布局 | 全仓 | 直接沿用 | 自有 |

**不取的东西**（避免造第二个 doctor）：

- 它的修复规则集（`D-020/D-030/D-040/D-050/D-080`）与恢复控制台 UI；
- 它的 supervisor / 受监管启动器（共存，不替代）；
- `dsh-plugin-guide` 的知识库正文（不搬运 34 KB）。

---

## 5. 测试计划（测试先行，按协作规范 §3）

### 5.1 分层

| 层 | 载体 | 覆盖什么 | 命令 |
|---|---|---|---|
| 契约 | `test/*.test.mjs` | 注册器形态与零 dsh import、bundle patch 单行、skill frontmatter、包不变量（无依赖、engines 宽区间） | `node --test "test/*.test.mjs"` |
| 核心与工件 | `test/ps/*.ps1` | canonical JSON、semver/区间、spec 分类、journal 容错、锁、原子写、快照与完整性、报告与入口文件 | `pwsh -File test/ps/Run-All.ps1` |
| 故障注入 | `test/ps`（M1 起） | 在 SCANNING / CANDIDATE / SWITCHING 三处 kill；跨卷；只读目录；重复投递 | 同上 |
| 实机 | DSH Web 会话 | 装配、skill 可见、真实 profile 扫描 | 协作规范 §4 阶梯 |

> 说明：Pester 3.4 在本机可用但版本偏旧，脚本测试用**零依赖断言 harness**
> （自写 `Assert-*` 函数 + 退出码），避免测试框架本身成为版本风险；将来需要时再引 Pester 5。
> M0 实测：node 9 个测试、PowerShell 73 条断言全绿。

### 5.2 验收标准 → 测试映射

| AC | 测试 |
|---|---|
| AC-1 扫描 5 分钟内、零 token | 集成：计时 + 报告字段校验；无模型调用 |
| AC-2 候选存在、生产哈希不变 | 集成：失败路径前后 `Get-FileHash` 比对 |
| AC-3 切换只有 rename | 集成：journal 事件序列断言（无 install 事件） |
| AC-4 回滚 10 秒内 | 集成：计时 + 哈希校验 |
| AC-5 三处 kill 后入口文件正确 | 故障注入 ×3 |
| AC-6 本体升级前 100% disabled | 集成：升级前后插件清单快照 |
| AC-7 契约握手失败不切换 | 单元 + 集成：假 N+1 脚本返回不匹配版本 |
| AC-8 报告三段式且无凭据 | 单元：结构校验 + 脱敏正则 |
| AC-9 Web 实机 ≤30 分钟（开发验收预算，非产品参数） | 实机：计时汇总 |
| AC-10 任务自举 | 集成：升级前后 `policy.yml` 与任务清单对比 |

### 5.3 测试夹具

- `test/fixtures/home/`：一个最小 `$DSH_HOME`（空 profile + 一份 patch 层），
  集成测试全部在临时目录里跑，绝不碰真实 `~/.dsh`。
- 假 DSH 可执行：一个 `.cmd` 打印 `dsh web: http://127.0.0.1:<port>` 并监听端口，
  用于门禁与超时的确定性测试。

---

## 6. 里程碑

版本号按协作规范：小功能演进进第 3 位并重置 rc；动第 2 位需出品人批准。

| 里程碑 | 版本 | 内容 | 退出条件 |
|---|---|---|---|
| **M0 只读骨架** | `0.1.0-rc.1` | bundle + 注册器 + 两个 skill + scan + 快照 + 报告 + 入口文件 | AC-1、AC-2（只读部分）；`skill` 工具能看到两个技能；Web 实机装一次 |
| **M1 单插件闭环** | `0.1.1-rc.1` | stage / Gate-1·2 / A/B / promote / rollback / 审计 | AC-2/3/4/8；对一个真实插件完成一次影子升级与回滚演练 |
| **M1.1 事务/健康/Revert** | `0.1.2-rc.1` | transaction manifest、单活动生命周期、Postcheck 硬门、独立 committed-revert、真实 kill/变异回归 | N1–N5；单 Web 单插件事务闭环；不宣称 A/B 或 M1 全部完成 |
| **M2 本体单端** | `0.1.3-rc.1` | 全停插件 → 本体切换 → 渐进启用 → 中断恢复 | AC-5/6/9；在本体上走通一次完整单端升级 |
| **M3 双端编排** | `0.2.0-rc.1`（需批准） | Web 先行 → Desktop 预置 → 重启续测 | 双端实机走通一次 |
| **M4 自更新** | `0.2.1-rc.1` | N 驱动 N+1、契约握手、自动化任务自举 | AC-7/10 |
| **M5 新装与配置** | `0.2.2-rc.1` | 明文点名安装、自然语言改配置 | 需求 S6 走通 |

排期以**会话轮次**计（不虚构人日）：M0 约 3–4 轮，M1 约 4–5 轮，M2 约 4–6 轮；
每轮含测试、Web 实机与报告。

**进度（2026-10-18）**：M0 已验收发版（`0.1.0-rc.1`）；M1 开发完成（`0.1.1-rc.1`：
136 条 PS 断言 + 9 个 node 测试，含离线端到端彩排）。**Web 实机验证按出品人安排延后**，
等真实插件升级需求出现再做，届时补 M1 的 Web 段。

**进度（2026-10-24）**：`0.1.1-rc.3` 完成一轮 P0/P1 硬化，不扩产品范围。修复了
事务锁覆盖、`promoting/failed` 中断恢复、激活后写盘失败的状态一致性、SemVer
fail-open、Scan/Boot 闸门证据、portable 宿主解析、入口文件状态与生成命令。测试为
**220 条 PowerShell 断言（7 个文件）+ 10 个 Node 测试**；SemVer 与 DSH 宿主语义做了
256 组差分对照。Web profile 已安装 rc.3，并通过一次自主 RPC 会话完成只读扫描；
Desktop 实机安装与出品人验收仍未执行。另补充 §1.7 的 `dsh-undo-savepoint` 调研，
结论是有限借鉴、不改变现有事务骨架。

**进度（2026-10-25）**：`0.1.1-rc.4` 完成质量收束，不新增产品面。

- 事务：回滚 `rolling-back` 意图 + 稳定 discarded 证据；promote/rollback 两侧崩溃窗口
  可由现场收敛；`rolled-back` 只描述真实恢复；Commit 校验 activated 形态且重试幂等。
- CLI：Switch 只接受一个动作，`-DryRun` 与 Rollback/Commit 互斥；DryRun 与真实提升
  共用 planner；所有 mutation 持锁；锁忙 exit 3。Restore dry-run 也持锁，旧终态 noop
  不覆盖新入口。
- Verify：安装有硬超时并杀进程树；候选校验 manifest/依赖；`-NoBoot` 仅产 `rehearsed`；
  报告+入口写完才 finalize `verified`；取消或异常都收敛事务状态。
- Scan：unknown 拆为 no-declaration / host-unknown / peer-unresolved / invalid-range；
  只有无声明 hold；门禁证据走安全字段投影；`gatesOk` 与流程完成分离。
- 测试与工件：共享 PowerShell harness；注册器 Node 测试全部临时 home；快照 >1 MiB
  记哈希不存正文；报告文件名带毫秒。当前 **311 条 PowerShell 断言（7 文件）+ 12 个
  Node 测试**。
- 已知残留迁入 `ROADMAP.md`：工具级 A/B、HostDescriptor 统一、本地依赖闭包、在线并发
  与 journal/log 性能重写。
- 实机：Web profile 安装 rc.4，22 个文件哈希零差异；RPC 新会话确认两个 skill 的可见性
  标志，只读扫描报告 `20261025-172407-675-scan.md`，1026 ms、gatesOk=true、pending=6，
  journal seq 75–76。未执行 Verify/Switch/Restore 真实事务。
- Desktop profile 经 `plugin_manager` 安装（application=applied），22 个文件哈希零差异，
  当前技能目录已出现 `dsh-auto-upgrade`；Desktop 重启与出品人出口验收仍待完成。

**进度（2026-10-25）**：`0.1.1-rc.5` 完成事务与证据完整性收束，不新增产品面。

- 事务 schema v2：base/candidate `manifest-v1` 指纹、显式 `readyToPromote`、提升前重算
  报告 SHA-256；stale Confirm/Commit/Rollback 零 rename 拒绝。`state.activeTransaction`
  只负责入口所有权，tx + 文件系统仍是崩溃恢复权威；Scan 只合并 `lastScan*`，活动事务下
  不发布 IDLE，损坏 tx 进入 `ATTENTION` 并保留入口。
- Verify 必须显式给 `Plugin`/`Spec`，校验安装包 name/version、SemVer/range 与 source spec；
  dump/boot 结束后才冻结候选指纹，finalizer 之后才进入 `verified`，失败报告不再伪装成
  verified/rehearsed。
- 回滚先恢复 original，再写非必要 tx/journal；可捕获持久化失败不再扩大 live 空洞，
  Restore 的 `changed` 与磁盘一致；终态入口写失败后重跑同事务可幂等修复。
- 报告、快照基线与 journal 在持久化边界脱敏；CLI JSON 同样走安全投影，空数组/单元素
  数组保持 JSON 数组形状。
- 执行器部署戳改为 `版本 + scripts 树 SHA-256`，同版本重打包会刷新已部署脚本。
- 测试：**460 条 PowerShell 断言（8 文件）+ 13 个 Node 测试**。
- 打包：`dsh-auto-upgrade-0.1.1-rc.5.tgz`，22 个文件；SHA-256
  `561B80FF9912EE90AB9BFE7457B58697ABF83CD371AECEEA6E6A1A37BE6E2092`。
- Web 实机：rc.5 安装 22/22 匹配；新会话确认 skill 可见性（apply 仍不可模型调用）；
  agent 只读扫描 981 ms、gatesOk=true、pending=6，报告无真实 home/用户名。真实事务
  `clearai-dsh` 0.5.6→0.5.7（txn `web-20261025185551-4aca1d`）：Verify 49.5 s（dump+boot），
  提升后宿主 401 alive、版本 0.5.7；promoted 状态 Scan 990 ms，active/入口保持；Restore 后
  版本回 0.5.6、active 清空、tx phase=rolled-back。最终部署包再跑 Scan：1060 ms、
  `profiles`/`corruptTransactions` 保持数组、CLI 无真实 home 路径。
- Desktop：经 `plugin_manager` 替换为 rc.5（application=applied），22/22 哈希匹配，
  patch 未变，执行器版本戳 rc.5；Desktop 重启与出品人出口验收待完成。

**进度（2026-10-25）**：`0.1.1-rc.6` 完成 R6 质量收束，不新增产品面。目标是把
“现有单插件闭环”从测试通过推进到行为可信：

- T1：修复 `-Postcheck` 被同名变量清空的问题；事务 schema v3 同时记录完整
  `manifest-v1` 与激活后 `ownership-v1` 指纹。运行时 `settings.yaml` 不再让
  Commit/Rollback 误判 stale；提升前配置变化与提升后 package/patch 变化仍拒绝。
  `rolling-back` 的 live 缺失恢复必须先验证 quarantine ownership，legacy 记录转 manual。
- T2：候选报告改为 pending → final 两段发布，planner 同时校验事务与报告内容；
  `-OutputPath` 失败只产生 `outputError`，不改已验证事务/入口；committed 元数据未收尾时
  引导幂等 `-Commit` 重试。
- T3：URL userinfo、带空格外来用户路径与 `state.json.lastReport` 均完成脱敏。
- T4：执行器部署按源/目标文件树 hash 校验，staging + 受控替换 + 镜像清理，失败不写成功戳。
- T5：BootGate 使用整门 deadline、进程级环境、Windows Job Object 与增量有界日志；
  probe 超时不再拖到独立 10 秒，launcher 退出后的子进程可证明被清理。
- T6：spec 分类复用 range parser；full/partial SemVer 共用严格标识符规则；超长 numeric
  prerelease 用长度+序数比较；删除 caret 死分支。
- 测试：**529 条 PowerShell 断言（8 文件）+ 14 个 Node 测试**。
- 打包：`dsh-auto-upgrade-0.1.1-rc.6.tgz`，22 个文件；SHA-256
  `CB3CB236E084BF240492EC387A4B72C37CC5B3F409B98964077069C0157FB8EF`。
- 安装：Web 22/22 文件哈希一致；Desktop 经 `plugin_manager` 得到
  `application=applied`，22/22 一致，profile patch 未变，部署执行器 stamp 为
  `0.1.1-rc.6 04d4503c…`，部署 Scan/Gates 与源码树哈希一致。
- Web 实机（RPC `session-315eaac9-58c5-4759-9a7b-02a4c465c922`）：8/8 PowerShell 文件、
  **529 条断言**全通过；Node 14/14；部署戳与 Gates 哈希一致；只读扫描 1266 ms、
  `gatesOk=true`、`pending=6`；证据
  `$DSH_HOME/auto-upgrade/reports/web-rc6-session-evidence.json`，且无真实 home/用户名。
  会话未对真实 profile 执行 Verify/Switch/Restore，postcheck 与 committed 重试由 hermetic
  CLI 测试覆盖；未重启宿主，因此本轮 Web 用时远低于 30 分钟闸门。
- `plugin_check`：本 bundle 无问题；唯一 finding 属于无关的已安装 `dsh-excel-chat`。
- 已知残留：事务 inventory 可单次读取、快照 hash/copy TOCTOU、journal O(file size)、
  online 并发与 Snapshot replay 继续留在 `ROADMAP.md`；rc.4/rc.5 在途事务需先收敛再装 rc.6。

**进度（2026-10-25）**：`0.1.1-rc.7` 完成 R7-1~R7-6 质量收束，不新增产品面。

- R7-1：事务 schema v4 增加 `candidate-content-v1`，覆盖候选 profile 的物理文件（含
  `node_modules`，reparse point 只记目标不跟随）；证据 validator 统一核对 schema/txnId/
  profile/readiness；Switch/Restore 校验事务路径属于当前 Home/DataDir。
- R7-2：SafeValue 按敏感键遮蔽，SafeText 覆盖 JSON quoted-key 与文本末尾带空格外来路径；
  两条空脱敏断言改为真实 dummy secret。
- R7-3：dump 闸门要求非空、顶层 YAML 序列；`SettleSeconds=0` 也做最终存活检查；
  `Process.Start` 未成功时清理不再二次抛错；Boot 日志读取抽成共享有界状态机。
- R7-4：no-profiles 改为 exit 3，scan.end 记录实际 ok，attention 修复后清空；Switch/
  Restore 共享终态 finalizer，Commit 修复的 changed 与真实写盘一致；Verify 意外异常回 1，
  失败 Markdown 写 failed。
- R7-5：每 profile 保留 5 快照、30 组报告与 30 baseline，删除入 journal；活动/损坏事务
  暂停清理。journal 追加从全部有效记录取 max(seq)+1。
- R7-6：Rehearsal 改为默认 pnpm 成功安装 E2E；contract 测试检查真实 tarball；人工
  runbook 补 `-Postcheck`/Commit，快照降级为证据，A/B 明确仍属暂停的 M1。
- 测试：**586 条 PowerShell 断言（8 文件）+ 15 个 Node 测试**（本地全量结果）。
- 安装/实机：最终包 SHA-256 `EEFB20F5…`；Web 21/22 字节一致、package.json 语义一致，
  RPC `session-bb65752d-…` 只读扫描 `20261025-230111-655-scan.md` 为 `ok=true`、
  `gatesOk=true`、6 pending、1202 ms；Desktop 安装后已 disable。无真实 Desktop 事务，
  出品人验收与 push/tag 仍未执行。

**进度（2026-10-26）**：`0.1.2-rc.1` 完成 N1–N5。事务 schema v5 引入 `kind / revertOf /
revertSource / attestations[]`，v4 reader 兼容；一个外层 Home 仅一个非终态事务，所有
live-touching 动作在写盘前核验 owner。Postcheck attestation v1（`live-candidate / boot-web-v1`）
绑定 txn/profile/live ownership/host/suite，Commit 缺 passed 证据即 exit 2；promoted 可独立重跑
Postcheck。Committed revert 通过独立 T2 完成，T1 历史不改写。测试为 **755 条 PowerShell 断言
（13 文件）+ 15 个 Node 测试**，新增真实子进程 kill 窗口和 3 条删守卫变异检查。Web 实机完成
`clearai-dsh 0.5.6 → 0.5.7 → 0.5.6` 两个 committed 事务，T1 记录哈希前后一致；Desktop 安装
24/24 文件并保持 disabled。A/B 仍属未完成 M1 范围，本版本不宣称 M1 全部完成。

### 6.1 本轮阶段：事务清单、健康门与 Committed-revert（`0.1.2-rc.1`，已完成待验收）

本阶段只在**单生产 Web、单第三方插件**范围内落地 §3.4.1～§3.5.3，目标是形成
`transaction manifest → Postcheck attestation → Commit → 独立 Revert` 的可验证闭环。完整
A/A₀ 保真门与 A₀/B₀ 工具级 A/B 仍属后续 M1 工作，本阶段不得宣称“A/B passed”或“M1 已完成”。
在 A/B 恢复前，所有真实切换都只是出品人逐项批准的人工工程彩排，不开启自动生产升级。
**本轮施工已完成并产出 `0.1.2-rc.1`；下表保留为验收对照，不代表 A/B 或 M1 已完成。**

所有实现任务遵循测试先行：先写能因缺陷存在而失败的测试，再施工。版本号已按协作规范 §2
核定为 `0.1.2-rc.1`（新增 Committed-revert 能力，不是纯 bug fix 的 rc 递增）。

| # | 技术路线 | 验收目标 |
|---|---|---|
| **N1 · 统一 transaction manifest 与单活动生命周期** | 以现有 `tx/<txnId>.json` 为唯一生命周期清单，先落 action × resource × phase 判定表，不新增平行事务库。Verify 在锁内拒绝既有 active/corrupt；Confirm/Postcheck/Commit/Rollback/Restore 在任何记录或目录写入前统一校验所有权。新增字段采用版本化读取；v4 缺省 `kind=upgrade`、缺少 Postcheck 视为 `notRun`，不得只因版本号把可识别现场一律转人工。 | 构造两个非终态事务，第二个 Verify 被拒；旧事务 Commit/Rollback 在新 owner 存在时于零写盘、零 rename 前拒绝。v4 promoted 可在补齐健康证据后收尾，歧义/证据不足仍明确 manual；入口、active 与磁盘结果一致。 |
| **N2 · 落地 attestation v1 与 Postcheck 健康硬门** | 实现通用 attestation 外壳，本阶段只接入 `scene=live-candidate` 的 `boot-web-v1` 生产者，其他场景只保留枚举不伪造证据。Switch 增加 promoted 状态独立 `-Postcheck` 入口，保留 `Confirm -Postcheck`；attestation 落盘后由 manifest 记录路径和 SHA-256，hostDescriptor 至少记录实际执行文件与版本；attestation 与所属事务同生命周期清理，活动/损坏事务禁止清理。Commit 统一核验 txn/profile/live 身份、suite、结果与哈希。 | 未运行、失败、interrupted/unknown、错误 scene、旧 live、错误 txn 或篡改哈希均使 Commit 在零状态变化前拒绝；passed 才允许 Commit。 promoted 中断后可独立重跑；Postcheck 失败按原策略回滚，成功不自动 Commit。 |
| **N3 · 实现 Committed 后独立 Revert** | 新增独立 Revert DryRun/Confirm 入口，以源 committed txn=T1 创建 `kind=revert`、`revertOf=T1` 的 T2，后续复用统一 manifest、Postcheck、Commit/Rollback。 planner 重新验证 live=T1 candidate、T1 quarantine=T1 base，并冻结 T2 身份；T2 使用自己的 intent/quarantine，当前 live 必须保留为恢复与 redo 来源，不改写 T1 终态；Revert 只经用户专用 apply 闸门触发。 | 在临时 Home 完成 1.0→1.1 committed，再经独立 T2 回到 1.0 并 Postcheck/Commit；T1 仍保持 committed，T2 有独立 txnId 和证据链，apply 仍 `modelInvocable=false`。T2 失败恢复 1.1；live 或原版被后续改动时零 rename 拒绝，全程无网络、无 snapshot replay。 |
| **N4 · 真实中断、恢复与证据有效性回归** | 在临时 Home 用真实子进程补充 promote intent 后、rollback 第一次 rename 后和 Postcheck 中断的 kill 测试，不只在目录夹具里摆状态。接管必须从 START-HERE 找到 txnId，再跑只读恢复预检；为单活动、Postcheck、Revert 的关键守卫做删守卫必红的变异检查。 | 可识别现场由脚本收敛，未知/错绑现场只读保留并返回 manual；缺少健康证据绝不能 committed。报告、journal 和 CLI 无凭据/真实用户路径，测试数量按实际结果更新，不把夹具通过表述为真实 kill 通过。 |
| **N5 · 当前产物完整验收与交付** | 依次跑完整 JS/PS 测试、构建/打包、`plugin_check`、Web 备份安装与哈希比对，再经 Web RPC 执行真实会话。经出品人当次批准为人工工程彩排，选择一个可回退插件完成当前产物的升级→Postcheck→Commit→独立 Revert→Postcheck→Commit；宿主停启只按完整命令行或由出品人执行，不能证明归属则停下。最后安装 Desktop 并保持 disabled。 | 留存当前 artifact 的真实 Web 证据：事务 ID、attestation、版本前后、正常宿主实机健康检查记录（不伪装为 attestation）、报告/journal 与耗时；开发 Web 验证≤30分钟。安装文件哈希一致，Desktop disabled，无真实 Desktop 事务声明；本地 commit 后提交出品人验收，push/tag 仍逐次批准。 |

本阶段明确不做：完整 A₀ 保真与工具级 A/B 探针矩阵、插件特定硬编码适配器、正常宿主/Desktop
外部健康 attestation 的产品化、本体升级、双端编排和自更新。阶段出口是上述五项全部有证据；若真实 Web
验证受阻，必须报告原始错误和未验范围，不得退回“单元测试很多所以可验收”。

### 6.2 R8 质量收束（`0.1.2-rc.2`，已完成，证据见 §9.1）

R8 不新增产品面，只修复上一轮审查确认的正确性、证据与效率问题。所有缺陷先落红灯测试；
事务 schema v5、验证报告 v3、attestation v1 的字段形状不变，但授权布尔、revert 来源和 raw
证据的校验更严格。

| # | 已落地技术路线 | 验收 |
|---|---|---|
| R8.0 | 根级调试目录加入 `.gitignore`，交付前检查暂存差异中的本机路径与凭据 | 调试目录不再进入 `git add -A` 候选；未删除既有本机证据 |
| R8.1 | 移除 candidate-missing 直接写 `rolled-back` 的特判，要求 live 为已证明的 base 才可关闭为 aborted，无法证明的 failed 现场用显式 `Restore -CloseFailed` 收敛且不碰 live；授权布尔改为严格 JSON boolean；revert 报告绑定 mode/source；raw attestation 解析并交叉核对身份与结果 | 四类候选缺失现场不误写终态且 failed 有受控出口；字符串/数字布尔、错误来源、跨事务 raw 均拒绝；合法 v4 补证据路径保持可用 |
| R8.2 | 结构化键检查与文本 quoted JSON、赋值、query 共用同一敏感键定义；journal/entry 测试改用真实 dummy secret；新增删守卫变异 | 复合凭据不进入 journal/report/entry；普通 `tokenCount` 不被误伤；移除键守卫时 Core 测试必红 |
| R8.3 | 门禁 capture 改为管道增量解码、有界 tail 和全流 dump 形状状态机；使用 Stopwatch、单次有界 drain、幂等 cleanup；完整 token URL 仅在内存探针中使用，证据 URL 去 query | 持续日志与慢关闭有明确上限；>16 MiB 的完整 dump 不因尾部截断误判；有 token 要求 200+marker，无 token 才保留 401 alive |
| R8.4 | 失败 DryRun 不写入口/事务/状态；Revert 最终化后保留可接管 T2 并返回真实 changed/next；修正 Postcheck/Commit/Restore 引导；Scan 晚期错误返回已发布 phase/report；入口输出复用共享 JSON 投影；Verify 报告模板合并 | DryRun 零业务写入；T2 收尾失败可恢复；`changed` 反映实际持久化；Scan 报告始终带 retention 字段；旧 next/恢复指引不再指向不可执行路径 |
| R8.5 | retention 删除后才记结果，仅淘汰完整 JSON/MD 对并覆盖 scan/verify/revert；删除结果按类别批量追加 journal，一次读取 seq、一次 append；journal 自身写失败时返回 `unjournaled`，回放拒绝非数字 seq | 删除失败有 `ok=false`；单边报告不占名额；revert 报告有界；批量 seq 连续；已删未记事件不会静默清空；单次 append 的 O(file) 残留继续记录在 ROADMAP |
| R8.6 | 版本、CHANGELOG、双语 README、ROADMAP、计划与 skill runbook 同步；跑完整测试、打包、plugin_check、Web 安装/实机与 Desktop disabled 安装 | 测试数字更新；安装文件哈希一致；Web 实机证据留存；真实切换须出品人逐项批准，push/tag 另行批准 |

acceptance 仍以 [COLLABORATION.md](../COLLABORATION.md) §4 的四级阶梯为准；R8 不宣称 A/B
或 M1 完成，也不把 `boot-web-v1` Postcheck 表述为工具级 A/B。

---

## 7. M0 任务清单（可直接开工）

| # | 任务 | 产出 | 验收 |
|---|---|---|---|
| T0.1 | 仓库初始化 | `git init`、`.gitignore`（排除 `node_modules`/`*.tgz`/临时目录）、`LICENSE`（**待定**） | 目录干净、无敏感文件 |
| T0.2 | 包骨架 | `package.json`（`engines.dsh` 宽区间、`files` 白名单、无 dsh 依赖） | `npm pack` 内容符合 `files` |
| T0.3 | 注册器 | `cordis.patch.yml` + `lib/index.js`（两个 candidate、rank 600、无 import） | 单测：注册器对象形状断言；实机：`skill` 工具可见 |
| T0.4 | skill 正文 | 两个 `SKILL.md` + `references/`（决策表、失败族、报告模板） | 内容与需求 §6 一一对应 |
| T0.5 | 纯函数库 | `AutoUpgrade.Core.psm1`：canonical JSON、短哈希、journal、锁、spec 解析 | 单测全绿（含撕裂行、重复 seq） |
| T0.6 | 扫描脚本 | `Invoke-AutoUpgradeScan.ps1`（两 profile、四类来源、闸门三分类） | 真实 profile 出完整 JSON；零 token |
| T0.7 | 快照 + 报告 + 入口文件 | 快照清单、`reports/<ts>-scan.md`、`AUTO-UPGRADE-START-HERE.md` | 哈希可复算；入口文件四问答齐全 |
| T0.8 | 测试与夹具 | `test/*.test.mjs`、`test/ps/*.ps1`、`fixtures/home` | 全绿；不碰真实 `~/.dsh` |
| T0.9 | 文档 | `README.md` + `README.zh.md`、`CHANGELOG.md`（`0.1.0-rc.1`） | 双语首屏含版本号 |
| T0.10 | 装配与实机 | 备份 → 装 Web → 哈希比对 → 实机验证（≤30 分钟，开发验收预算）→ 报告 | 协作规范 §4 四级走完 |

M0 **不做**：任何生产变更（无 stage/promote）、Desktop 安装、任务注册。

---

## 8. 风险登记

| # | 风险 | 影响 | 缓解 |
|---|---|---|---|
| R1 | 注册器写法与上游 provider 契约不符 | skill 不出现，整个 L2 失效 | M0 第一件事就实机验证 `skill` 可见；契约形状以官方 badge 为准 |
| R2 | PowerShell JSON 序列化不稳定（键序、数字格式） | planHash 不稳定，误判「计划变了」 | 自研 `ConvertTo-CanonicalJson`（有序字典 + 固定数字格式），单测覆盖 |
| R3 | rename 被 Windows 文件锁阻塞（EPERM 族） | 切换失败或半途 | 先停进程、重试用尽即回滚；失败路径已由 txn 补偿覆盖 |
| R4 | 跨卷 profile（用户把 `$DSH_HOME` 放别的盘） | rename 不原子 | 同卷断言；跨卷直接拒绝提升，不用复制回退伪装原子 |
| R5 | 与 doctor 抢启动缝 | 两端互相踩 | 只改目录不改启动器；检测到它接管即走对齐分支 |
| R6 | 上游 0.3 改 skill provider 契约 | 注册器失效 | 零 import + 契约最小化；失败降级为「skill 不可见但脚本仍可跑」 |
| R7 | 快照体积失控 | 磁盘与耗时 | 清单白名单 + 1 MiB 上限 + 保留 5 份 |
| R8 | 实机测试超预算 | 拖慢交付 | 开发验收 30 分钟闸门 + 中断即收束结论；产品运行预算（默认 60）另算 |

---

## 9. 出品人确认记录（2026-10-18）

原「待出品人确认」三项已全部批准：

1. **仓库许可证**：MIT ✅（已写入 `LICENSE`）。
2. **`git init` + 首次本地提交（不 push）** ✅（已建仓并提交；push 仍每次需批准）。
3. **M0 范围**：只读扫描 + 快照 + 报告，不碰生产 ✅（`0.1.0-rc.1` 已验收发版）。

后续批准：

- **M1 开工** ✅（当时约定暂缓 Web 实机测试；随后改为用真实插件升级
  `clearai-dsh`、`@changfenhuang/dsh-genui` 触发 Web 测试）。
- **协作规范 §8 顺序调整** ✅：本地 commit 前移到 Desktop 安装之后，push / tag
  仍留在最后并需验收批准。
- **transaction manifest 统一事务契约** ✅（2026-10-26）：以现有事务记录收敛生命周期、身份、
  授权与恢复语义；M1 一个外层 Home 仅一个非终态事务，START-HERE 是接管导航而非唯一事实。
- **Committed 后 revert 采用独立反向事务** ✅（2026-10-26）：不改写旧 committed 历史，重新验证
  现场并保护当前版本，复用目录 rename 与 Postcheck，不走 snapshot replay。
- **证据固定骨架与 Skill 现场判断分工** ✅（2026-10-26）：四场景共用 attestation；脚本固定身份、
  执行与门禁，Skill 负责 ProbePlan 和语义判断。接受有限证据之外的剩余风险，但 Postcheck 是 Commit
  不可跳过的健康硬门。

仍待决定：

- 工具级 A/B 探针矩阵仍属 **M1 未完成范围**（出品人已决定 rc.6 暂停）；M2 是本体单端，
  M3 才是双端编排。恢复 A/B 的优先级与起步时间仍待出品人决定。

---

## 9.1 R8 施工与验证记录（2026-10-26）

- **版本**：`0.1.2-rc.2`，纯质量收束；未重开 A/B，未改 M2 本体，未做双端编排。
- **测试**：Node 15/15；PowerShell 13/13 文件、893/893 断言，退出码 0。
- **候选 tarball**（Web 实机所用代码）：24 个文件，SHA-256
  `0EBE23A522C6A708BB225E8626F6B4EE3E6F3BE0D51F235B548D5644C8F50B93`。
- **最终文档版 tarball**：24 个文件，SHA-256
  `DC293CC18E51B8314B0C775225F6C55A84742BD2EA37E582674977E034E299A0`；
  Web 与 Desktop 均按 24/24 文件哈希比对一致。最终包只比候选包多 CHANGELOG 的已验证记录。
- **Web 备份**：`$DSH_HOME/auto-upgrade/install-backups/20261026-072202-web/`。
- **Web 实机**：`session-9ff38b8c-275c-4b8b-bb6b-c540d4cc502a`；
  `dsh-auto-upgrade` modelInvocable=true，`dsh-auto-upgrade-apply`=false；
  只读扫描报告 `reports/20261026-073700-317-scan.{json,md}`：
  `ok=true`、`status=completed`、`phase=SCANNED`、`gatesOk=true`，
  dump gate exit 0/0 warnings/444 ms，snapshot `web.20261026-073700-6380561f`（6 files），
  journal 新增 16 条，state `IDLE`、无 active transaction。
- **Desktop**：同一最终 tarball 已安装，`dsh-auto-upgrade` rc2、24/24 哈希一致；bundle 行
  `auto-upgrade-skill` 已写 `disabled: true`。
- **真实 Web 事务（获批后）**：`clearai-dsh 0.5.6 → 0.5.7`，T1
  `web-20261026075355-28fc60` `kind=upgrade/committed`；独立 T2
  `web-20261026075707-0b3590` `kind=revert/committed`，`revertOf=T1`。两笔
  Postcheck 均 `passed`（suite `boot-web-v1`，HTTP 200 + marker），T1/T2 后又各启动
  一次正常 Web 宿主验证 200 + marker；最终 live 回到 `clearai-dsh 0.5.6`，
  `state=IDLE`、无 active transaction。完整路径与哈希见
  [WEB-REAL-TRANSACTION-20261026.md](WEB-REAL-TRANSACTION-20261026.md)。
- **未执行**：Desktop 真实事务、push/tag；这些仍停在出品人逐项批准闸门前。
- **既有噪声**：`plugin_check` 仅报告 `dsh-excel-chat` 的既有依赖范围问题；本插件无上报。

---

## 9.2 R9 施工与验证记录（2026-10-26）

- **版本**：`0.1.2-rc.3`，纯质量收束；不重开 A/B、不扩 M2/M3/M4/M5、不做真实生产切换。
- **范围**：只处理审查确认的高价值缺陷与可局部验证的效率问题；部署目录的固定路径
  rename 窗口、执行器同步哈希、Switch/Restore 大合并、recovery planner 懒指纹读取进入
  `ROADMAP.md` 的后续项，不在本轮夹带。
- **测试先行**：每个缺陷先落红灯；新增 `RecoveryMatrix.Tests.ps1` 覆盖恢复矩阵、TxnId
  写入边界与 legacy 指纹迁移。当前本地结果见 §9.2.1。

### 9.2.1 任务与结果

| # | 技术路线 | 结果 |
|---|---|---|
| R9.1 | planner 先处理 `promoted` 缺 quarantine 与 discarded 指纹缺失；`restore-original` 在唯一 rename 前持久化 `rolling-back` intent；TxnId/RevertOf 共用路径段校验 | 三类错误终态改 manual；Save 失败重试收敛 `rolled-back`；非法 id 零外部写入；`RecoveryMatrix` 35 断言 |
| R9.2 | writer 拒绝非 Boolean 授权字段；writer/validator 共用 plan seed；校验 suite version、planHash 与 livePath；主文档缺 section 返回 problems | 字符串/数值布尔在落盘前拒绝；coherent re-hash 仍不能改 host plan；Evidence 73 断言 |
| R9.3 | 扩展文本 JSON scalar（number/bool/null）脱敏；修 Unix spaced path；加入“无任何规则可能命中才跳过”的 fast path | 新增语料无原文落盘；千条普通字符串基准中位数 24 ms（基线 2533.7 ms）；Core 147 断言 |
| R9.4 | 全局 Ordinal 路径排序、单次目录扫描；整数/decimal/non-finite canonical JSON；`candidate-content-v2` 迁移；UTC 毫秒快照 id + 冲突后缀；所有 latest 用 UTC 比较 | 跨文化 hash 一致；v1 在途记录明确 reverify/manual；decimal round-trip、DST/同秒快照有回归 |
| R9.5 | 逐逻辑行与 final carry 检查 1,048,576 字符；Close 统一 Dispose Process；删除无调用整文本 YAML 包装 | 跨块超限/EOF 均失败；合法大行通过；重复 Close 幂等且 Process 已释放；Gates 68 断言 |
| R9.6 | 脚本路径与参数 PowerShell 安全引用；attention 单次推导；最终 duration 在 retention/state/entry 后刷新；合法裸 dist-tag 识别；删重复 target 检查与死变量 | 特殊字符参数原样绑定；report/summary/journal 同终值；stable/custom tag 归 npm；Scan 70、Workflow 190 断言 |
| R9.7 | 版本、双语 README、CHANGELOG、ROADMAP、report-format 与本计划同步；全量测试、打包、Web/Desktop 安装与 RPC 验证 | 完成；Node 15/15、PowerShell 1,003/1,003（14 文件）；包 24 文件、SHA-256 `006AFEFC…84BB`；Web/Desktop 均 24/24，Web RPC 只读扫描 `gatesOk=true`，Desktop disabled |

### 9.2.2 兼容与迁移

- 事务 schema 仍为 v5；`fingerprintVersion` 新增候选内容 v2。非终态 v1 记录不能
  finalize/promote，错误必须指向“重新 Verify”，不得被展示成候选篡改。
- 快照 id 改为 UTC 毫秒并允许 `-NN` 冲突后缀；读取仍以 `manifest.json` 内的
  `profile/createdAt` 为准，删除范围不变。
- capture 的 1 MiB 是 **1,048,576 个 UTF-16 字符/逻辑行** 的实现契约，不是 UTF-8
  字节上限；文档与兼容说明统一用这个口径。
- attestation schema 仍为 v1；R9 交付时 suite `boot-web-v1` 为 version 1，R10 升到 version 2
  以失效旧的 token+401 弱证据（见 §9.3）；新增的 planHash/livePath
  校验只让旧证据 fail closed，不改变合法证据的 schema。

### 9.2.3 R9 发布与实机证据

- **包**：用于 Web 实机的候选包 24 个文件，SHA-256
  `006AFEFC1266932B098F3A7F4346E485DA8A114E8D5D050D70743A1D62AE84BB`；最终
  文档包 24 个文件，SHA-256
  `8DCF9E8D044DF0C0987F64A505D19B9FF87CD93C849842829EC415E3BD528C4A`。两者仅
  CHANGELOG 文本不同，代码树相同；最终包已重新安装到 Web/Desktop 并重新做 24/24 比对。
- **Web**：备份 `$DSH_HOME/auto-upgrade/install-backups/20261026-144404-web/`；候选包与
  最终 8DCF 包各做一次 24/24 文件比对，均一致。最终包 RPC 会话
  `session-51d49178-50e7-4116-9ae5-8cc07f72241b` 中 `dsh-auto-upgrade`
  modelInvocable=true、apply=false。仅 web profile 的只读扫描报告
  `20261026-145246-584-scan.{json,md}`：`ok=true`、`phase=SCANNED`、`gatesOk=true`、
  6 pending、1,852 ms、collection 1,307 ms、dump 411 ms、snapshot
  `web.20261026065246584-bd41d1df`，journal seq 220–225 全 ok，state IDLE。候选包会话
  `session-1d96b73f-…` 的 web-only 报告 `20261026-144750-263-scan` 同样通过；最终包重跑
  用于消除文档版本差异。
- **Desktop**：备份 `$DSH_HOME/auto-upgrade/install-backups/20261026-144749-desktop/`；
  24/24 文件一致；部署脚本 10/10 一致，stamp
  `0.1.2-rc.3 fc7aa4f6…6153`；`auto-upgrade-skill` 仍 disabled。
- **plugin_check**：Web/Desktop 均只报告既有的无关 `dsh-excel-chat` 依赖范围问题。
- Web 宿主在验证后按完整命令行确认并停止，恢复“测试前无 Web 宿主”的现场；未执行真实
  Verify/Switch/Commit/Revert，未 push/tag。

### 9.3 R10 施工记录（2026-10-27，`0.1.2-rc.4`）

R10 是 Kimi-K3.1-Pro 审查后的纯质量收束，不重开 A/B、本体升级、双端编排或新装流程。
施工按测试先行，顺序如下：

| # | 任务 | 落地结果 |
|---|---|---|
| R10.1 | 门禁与候选门后语义 | token URL + 401 必败，tokenless 401 才可存活；dump/boot 后、指纹前复跑 `Assert-CandidateShape`；Postcheck suite 升到 version 2，旧弱证据必须重跑 |
| R10.2 | 恢复协议 fail-closed | RecoveryPlan 只接受 v4/v5 schema 与已知 phase；未来/不可解析 schema、未知 phase 返回 manual；`promoting` 缺 quarantine 的 abort 先证明 live=base；no-id Restore 复用 non-terminal+corrupt 语义 |
| R10.3 | Revert 持久化与中断 | catch 用磁盘 record/report 推导 durable-finalized；构造前预分配 T2 id，构造失败仍返回真实 txnId/changed；新增四个真实 T2 kill 窗口 |
| R10.4 | 无效部署源保护旧树 | 源根缺失、空源或必要入口缺失时 fail-closed，不替换 target、不写成功 stamp；provider 注册仍继续 |
| R10.5 | 工件时间与保留 | Scan/Verify/Revert 使用共享 UTC event-id + 冲突后缀；retention 按 embedded `generatedAt/createdAt` 的 UTC 顺序；非法/不可解析证据保留并计数 |
| R10.6 | Scan 报告契约 | IDictionary/PSCustomObject 均能渲染 `reasonKind`；表格 cell 转义管道与换行；corrupt+multiple-active 共用 attention descriptor |
| R10.7 | 同决策点去重与守卫 | Scan 每次只解析一次宿主 descriptor；Revert 保留构造前唯一 source proof；Commit 保留内层唯一 health gate 并映射 `postcheck-required`；import detector 覆盖裸导入；新增 token/schema/durable mutation |

**兼容与迁移**：transaction schema 仍为 v5，report schema v3，attestation schema v1；只把
Postcheck `probeSuite.version` 从 1 升到 2。rc.3 及更早产生的 promoted suite-v1 证据不能
直接 Commit，必须重跑 `-Switch -Postcheck`。Recovery 的 v4/v5 读取路径保持不变；未来 schema
和未知 phase 只进入 manual，不会因“能解析路径”而执行 rename。

**实现契约补充**：事件 id 形如 `<UTC yyyyMMdd-HHmmss-fff>[-NN]`；retention 无法解析
`generatedAt/createdAt` 时保留文件并计入 `malformedSkipped`，不把未知年龄解释成最旧。
token-bearing 启动 URL 的 401 是认证失败，不是 alive 证据；无 token 才允许 401 降级。

**交付位置**：§9.3.1 记录本地测试与包哈希；§9.3.2 记录 Web/Desktop 安装与 RPC 证据。

### 9.3.1 本地验证与包

- `node --test "test/*.test.mjs"`：17/17。
- `pwsh -File test/ps/Run-All.ps1`：15/15 文件、1,131/1,131 断言、exit 0。
- 候选包 `dsh-auto-upgrade-0.1.2-rc.4.tgz`：24 文件，SHA-256
  `9D82CB573B10C186014BB4418C8C54D4F113E958FE552FF45ED69785860222D5`。
  最终文档包仅 Markdown 与候选包不同；其 SHA-256、24/24 安装比对写入
  `$DSH_HOME/auto-upgrade/reports/rc4-delivery-evidence.json`，因为包无法包含自身哈希。
- 调试安装目录（`.review-debug-*`、`*.tgz`）均被 gitignore，不进入提交。

### 9.3.2 Web/Desktop 安装与 RPC

- **Web**：备份 `auto-upgrade/install-backups/20261027-060147-web/`；安装 24/24 文件哈希
  一致，profile patch 未改。RPC 会话 `session-fc1e3d88-0772-4603-b89a-901251fa68d2`
  中 `dsh-auto-upgrade` modelInvocable=true、apply=false；只读扫描报告
  `20261026-220631-688-scan.json`：`ok=true`、`phase=SCANNED`、`gatesOk=true`、
  6 pending、1,464 ms，宿主启动 20,321 ms；验证后仅停止本次自管宿主。
- **Desktop**：备份 `auto-upgrade/install-backups/20261027-060644-desktop/`；最终从 tgz
  安装，24/24 文件一致、无 junction，`auto-upgrade-skill` 保持 `disabled: true`。
  不宣称真实 Desktop 事务或出口验收。
- `plugin_check` 在 Web/Desktop 只报告既有的无关 `dsh-excel-chat` peer 范围问题。
- 未执行真实 Verify/Switch/Commit/Revert，未 push/tag。

---

### 9.4 R11 施工记录（`0.1.2-rc.5`）

R11 是 Kimi-K3.1-Pro 审查后的纯质量收束，不重开 A/B、本体升级、双端编排或新装流程。
按测试先行顺序落地：

| # | 任务 | 结果 |
|---|---|---|
| R11.1 | 统一敏感键 | 扩展 sessionToken/privateKey/secretAccessKey/passphrase 等明确凭据键；四类文本通道与结构化投影共用同一判据 |
| R11.2 | 单次身份读取与 Promote 守卫 | `Get-ProfileIdentitySnapshot` 一次读取 7 个 allowlist 文件派生两套旧向量；Promote 同时校验 manifest 与 ownership；旧已知向量保持不变 |
| R11.3 | Revert 身份连续 | source proof 后、T2 base/candidate 冻结后交叉绑定 ownership；两个构造窗口漂移均收敛 aborted |
| R11.4 | CLI 与最终化契约 | DryRun/真实动作共享 lifecycle；无 Home 单行 JSON；预期失败 2、未知 I/O 1；失败报告不再 ok=true；durable 后修复 FINALIZING；缺 Postcheck 的 next 指向 Postcheck；future committed 先转 manual |
| R11.5 | 门禁边界 | pnpm exit 0 也检查 capture/cleanup；拒绝第二个 YAML document marker；支持 npm partial comparator 并保留项目 prerelease 语义 |
| R11.6 | live-base 回滚健康 | Restore、Switch Rollback、自动回滚和终态重试写 scene=live-base attestation；返回 physical/health/total 耗时；健康失败转 ATTENTION，不自动再提升 |
| R11.7 | 快照 staging | files+manifest 在 `.staging-*` 完成后一次 rename；失败零残留；遗留半成品计入 malformedSkipped |
| R11.8 | 文档与交付 | 版本、双语 README、CHANGELOG、ROADMAP、skill references 同步；全量测试、打包、安装与 Web RPC 证据按 §9.4.1 记录 |

未施工残留：Postcheck ABA 持续监测、候选整树重复哈希测量、Switch/Restore 大恢复器合并、
异步部署/缓存、journal O(file) 重写；均已写入 `ROADMAP.md` 或维持既有记录。

### 9.4.1 本地验证与包

- `node --test "test/*.test.mjs"`：17/17，exit 0。
- `pwsh -File test/ps/Run-All.ps1`：18/18 文件、1,373/1,373 断言，exit 0；墙钟 26.3 分钟。
- 新增三个测试文件：`CliContract.Tests.ps1`（57）、`InstallGate.Tests.ps1`（11）、
  `RollbackHealth.Tests.ps1`（42）。
- 本机无 PSScriptAnalyzer；运行时 PowerShell 文件已用 `[Parser]::ParseFile` 全量解析通过。
- `plugin_check` 仅报告既有的无关 `dsh-excel-chat` peer 范围问题；本 bundle 无上报。
- 候选包 `dsh-auto-upgrade-0.1.2-rc.5.tgz`：25 文件，SHA-256
  `44A5B15CE3065769888CE54CFF15A6A39B58FBE429B5AF3A1E50EF8A929193DA`。
- 最终文档包仅在 Markdown 上不同；其哈希与最终重装比对写入
  `$DSH_HOME/auto-upgrade/reports/rc5-delivery-evidence.json`，因为包不能包含自身哈希。

### 9.4.2 Web/Desktop 安装与 RPC

- **Web**：备份 `auto-upgrade/install-backups/20261027-090247-web/`。25/25 预期文件均在，
  24 个字节一致，`package.json` 仅被 npm 重排键序且 JSON 语义相等；依赖指向 rc.5 tgz。
  RPC 会话 `session-2344d01f-37e2-4fe4-9785-ee89f884cd5c`：两个 skill 可见，
  `dsh-auto-upgrade` modelInvocable=true、`dsh-auto-upgrade-apply`=false。只读扫描
  `reports/20261027-010548-959-scan.json`：`ok=true`、`phase=SCANNED`、`gatesOk=true`、
  6 pending、2,218 ms（collection 1,502 ms）；journal scan.end seq 242，报告无真实 Home/用户名；
  部署执行器 stamp 为 `0.1.2-rc.5 c2753acc…`。验证从投放 prompt 到报告完成约 10 秒，
  低于 30 分钟闸门；随后仅停止本次自管 Web 宿主。
- **Desktop**：备份 `auto-upgrade/install-backups/20261027-090601-desktop/`；经
  `plugin_manager` 安装（`application=applied`）。最终文档包重装后 25 个预期文件均在，
  24 个字节一致，`package.json` 仅键序重排且 JSON 语义相等；`auto-upgrade-skill` 保持
  `disabled: true`。不宣称真实 Desktop 事务或出口验收。
- Web/Desktop 最终文档包重装与哈希比对见 `$DSH_HOME/auto-upgrade/reports/rc5-delivery-evidence.json`。
- 未执行真实 Verify/Switch/Commit/Revert，未 push/tag。

---

### 9.5 下一阶段施工前任务：AutoUpgradeReady 与安全收束（已施工，见 §9.6）

独立有限性审查的结论为**有条件可行**：六个 family 足以覆盖当前标准动作，但必须固定 §3.5.4
的 9 个 action，并把 CloseFailed、live-base health-repair、already-committed retry 分开处理。
本阶段不实现完整 N/N+1 handoff、CandidateArtifactSnapshot、工具级 A/B 或 M2，也不把 readiness
做成复制所有 planner 的集中式 god function。

| # | 技术路线 | 验收目标 | 施工前测试 |
|---|---|---|---|
| **R12.1 输入、隐私与证据读取硬化** | 完整 JSON 尽量 parse 后复用结构化脱敏；嵌入文本遇容器型敏感值采用保守遮蔽，禁止平衡括号正则。补 `X-API-Key/X-Auth-Token`，保留 publicKey/accessKeyId/tokenCount。依赖名在拼路径前校验并标 broken/invalid-name。Evidence 用一次 identity snapshot 同时派生 manifest/ownership；Scan 透传 retention malformed 计数。 | object/array/nested 与 header sentinel 在 SafeText/SafeValue 和至少 journal/report/CLI 各一类落点均不可见；非法依赖名不读取越界路径且不判 present；7 个 allowlist 文件在 attestation 中只哈希 7 次且指纹向量不变；report/CLI 均返回准确 `retentionMalformedSkipped`。 | `SafetyHygiene.Tests.ps1` |
| **R12.2 AutoUpgradeReady 封闭 envelope 与动作规则** | 新增轻量 readiness 模块和 `Get-AutoUpgradeReadiness`，实现 §3.5.4 的 9 action、6 family、三 decision、固定字段/reasonCode/next 闭包；复用现有 planner/validator，readiness 自身零业务写入。CloseFailed、health-repair、committed retry 使用独立分支，preview 与 execute 不共享 apply 结论。 | 9 个 action 均返回合法 envelope；表外 action/未知事实/求值异常不 ready；next 全在集合内且可为空。CloseFailed 允许 foreign live 但不改 live；rolled-back + 无更新 owner + live=base 可健康重入；committed retry 不要求 fresh evidence；ready 仅配 OK/ALREADY_TERMINAL 且 missingEvidence 为空。 | `Readiness.Tests.ps1` |
| **R12.3 统一 HostDescriptor 与证据新鲜度** | 以 `Resolve-AutoUpgradeHostDescriptor` 从实际 executable 所属安装解析 version/source/packageRoot/node/pnpm，贯穿 Scan/Verify/Gates/Postcheck/Commit；显式 DshCommand 不得回退 ambient。attestation writer 收同一 descriptor，planHash 绑定 version/source/packageRoot 并升 suite v3；validator/Commit 重查当前 host。 | 双 fake host A/B 全链路只选 B；显式 host 无所属版本时 fail closed。同 executable 路径版本改变、host-A exe+host-B version、raw/main source 不一致均使证据无效并阻止 Commit；正常同安装证据仍通过，旧 suite v2 必须重跑。 | `HostIdentity.Tests.ps1` |
| **R12.4 transaction manifest 补齐与标准动作集成** | 为 Postcheck 登记 attempt/intent，raw/main/tx reference 与写后 validator 共用 finalizer；候选两入口和 fresh/existing live-base 同判据。所有非只读动作独立 schema 门，前置拒绝结构化返回。恢复保留第二次 planner；health-repair 不要求手工重设 active，异常计时应在外层 finally。 | future schema 的 Postcheck/Commit 在零新 host/evidence/record/rename 下拒绝；Gate=true+fresh validator=false 时两候选入口均不 passed/next Commit，fresh live-base 不 passed 而转 ATTENTION；自然健康重试不再 ok noop；写证据异常 healthMs>0 且 total=physical+health。 | `ManifestReadiness.Tests.ps1` |
| **R12.5 executor deployment readiness（不含 N/N+1）** | `deployScripts()` 返回结构化 ready/published/path/hash/error，不再只给 string/null；apply 仍保持 skill provider 可注册，但 provider.get 必须向模型明确 `EXECUTOR_NOT_READY/model-required`，禁止把 stale executor 当当前版本。保留 source/target/staging 校验和旧树保护，不引入版本化部署。 | 正常部署 ready=true 且 runbook 无告警；只读 Home/无效源/目标写入失败时 ready=false，旧树与 stamp 不被伪造，provider 注册仍成功但 get 返回明确非 ready 指引；现有部署回归全绿。本项不宣称固定 rename、并发 mount 或 N/N+1 已解决。 | `registrar.test.mjs` 新增用例 |

施工顺序为 **R12.1 → R12.2 → R12.3 → R12.4 → R12.5**；R12.4 依赖前两项的
readiness 与 HostDescriptor，R12.5 可独立收尾。所有测试先因功能不存在或现有缺陷失败，再允许
修改生产代码；不得通过删除断言、降低身份/证据要求或把 model-required 改成自由文本来求绿。
现有 **1,373 条 PowerShell 断言 + 17 个 Node 测试**为回归基线。版本号在实现与交付内容确定后
按协作规范核定，本阶段不预改版本。

#### 9.5.1 施工前红灯记录（已完成）

| 测试 | 当前结果 | 红灯所证明的缺失/缺陷 |
|---|---|---|
| `SafetyHygiene.Tests.ps1` | **39 断言：21 失败 / 18 通过** | 容器型凭据与两种 header 漏脱敏、非法依赖名越界读取并误判 present、attestation 将 7 文件哈希 14 次、Scan 未透出 2 个 malformed artifacts |
| `Readiness.Tests.ps1` | **1 失败（功能缺失提前结束）** | `AutoUpgrade.Readiness.psm1` 尚不存在；功能实现后执行完整 9-action envelope 与特殊分支矩阵 |
| `HostIdentity.Tests.ps1` | **7 失败（功能缺失提前结束）** | 公共 HostDescriptor resolver、writer/validator 的 `-HostDescriptor` 和 suite v3 尚不存在；功能齐备后执行 36 条断言 |
| `ManifestReadiness.Tests.ps1` | **47 断言：32 失败 / 15 通过** | future schema 可 Postcheck/Commit、Gate=true+fresh validator=false 可误报 passed、fresh live-base 误判健康、自然重试 noop、异常 healthMs=0、无 Postcheck attempt/intent |
| `registrar.test.mjs` | **20 测试：3 失败 / 17 通过** | 部署仍返回 string/null，失败对模型不可见，无效源没有结构化 readiness；17 个既有测试保持通过 |

测试自身已复核：`22/22` 个 PowerShell 测试文件解析通过，`node --check test/registrar.test.mjs`
通过，`git diff --check` 通过。漂移场景使用可执行 `.cmd` fake host；异常计时在 probe 后注入
attestation 写失败，不把前置拒绝误计为 health work。`test/fixtures/fake-host/` 只提供测试专用的
所属安装、版本、node/pnpm 入口，不给生产代码增加测试特判。既有 `Gates.Tests.ps1` **73/73** 与
`Rehearsal.Tests.ps1` **24/24** 已在该 fake host 下通过。

本阶段只修改开发计划、测试与测试夹具，**没有修改生产代码，没有 commit/push，也没有运行完整
Run-All 来制造预期的整组红灯**。施工者应先逐项让上述新测试转绿，再执行完整回归和交付阶梯。

### 9.6 R12 施工记录（`0.1.2-rc.6`，已由 §9.7 返修收口）

R12 已按 **R12.1 → R12.2 → R12.3 → R12.4 → R12.5** 完成施工，没有新增需求面，也没有把
readiness 做成复制全部 planner 的集中式决策器。新增模块 `AutoUpgrade.Readiness.psm1` 只做
逐动作投影，复用 Promote/Recovery planner、schema 门、Postcheck validator、生命周期清点与
现有 finalizer。

| # | 结果 | 验证 |
|---|---|---|
| R12.1 | 完整 JSON 先结构化脱敏，嵌入文本的容器值由确定性扫描遮蔽；覆盖 `X-API-Key`/`X-Auth-Token`；依赖名先校验再拼路径；attestation 单次 identity snapshot；Scan 报告/CLI 透出 malformed 计数 | `SafetyHygiene.Tests.ps1` **39/39** |
| R12.2 | 新增 `Get-AutoUpgradeReadiness`：9 action、6 family、三 decision、固定 reasonCode/facts/next 闭包；CloseFailed、live-base health-repair、committed retry 独立分支；readiness 零业务写入 | `Readiness.Tests.ps1` **352/352** |
| R12.3 | `Resolve-AutoUpgradeHostDescriptor` 从 executable 所属安装解析完整 descriptor；显式命令 fail closed；writer/validator/Commit 绑定同一宿主；suite 升 v3，planHash 绑定 version/source/packageRoot | `HostIdentity.Tests.ps1` **36/36** |
| R12.4 | Postcheck 先落 `postcheck-intent`（attemptId）再探针，raw/main/tx reference 同 id；写后 validator 与 probe 共同判定成功；future schema 独立门；漂移停 ATTENTION 不回滚 foreign live；live-base 自然重试与异常计时修复 | `ManifestReadiness.Tests.ps1` **49/49** |
| R12.5 | `deployScripts()` 返回 `ready/published/path/sourceHash/targetHash/error`；失败保留旧树与 stamp、仍注册 provider，并在 runbook 追加 `EXECUTOR_NOT_READY / model-required` | `registrar.test.mjs` 新增 3 例，全组 **20/20** |

实现要点：

- 脱敏不再依赖平衡括号正则：纯 JSON 走 `ConvertFrom-Json` 后复用结构化投影；混合文本由
  `Hide-AutoUpgradeJsonContainerSecrets` 逐字符扫描字符串/转义与嵌套深度，未闭合容器遮蔽到
  文本末尾（只会多遮，不会漏遮）。
- `Get-ProfileDependencies` 对每个声明名先执行 npm 包名校验；非法名生成
  `present=false / kind=invalid` 的结构化条目，`Test-PluginCompatibility` 返回
  `broken + invalid-name`，全程不触达越界路径。
- readiness 的 schema 前置门优先于 phase/evidence 分支；`ready` 只允许 `OK`/
  `ALREADY_TERMINAL` 且 `missingEvidence` 为空，否则在 envelope 构造函数内降级为 deny。
- Postcheck 成功判据统一为 `gate.ok && freshValidator.ok`。候选两入口、Restore/Switch
  终态重试与 live-base 探针都走同一判据；probe 成功但写后身份漂移时只写 ATTENTION，
  不把已变为 foreign 的 live 强行回滚。
- host descriptor 的 `node`/`pnpm` 缺失不伪造：只记录实际存在且属于该安装的入口；显式
  `-DshCommand` 无所属 `package.json` 时直接失败，不回退 ambient。

施工中对既有测试/契约的必要修正（均为夹具或版本契约维护，未删除断言、未降低身份/证据要求）：

1. `Evidence.Tests.ps1`：suite 当前版本断言由 2 改为 3；未知 suite 篡改值改为 4。原因是
   R12.3 明确把探针套件升级为 v3，旧 v2 证据必须重跑。
2. `HostIdentity.Tests.ps1`：修正 candidate 路径为 `shadow/<txnId>/home/...`，并让每个场景
   使用独立 data home。原夹具会让所有提交先撞路径上下文或多 owner 闸门，测不到宿主绑定。
3. `ManifestReadiness.Tests.ps1`：漂移 launcher 改为位于带所属安装的 fake-host 副本中，
   符合 R12.3「显式命令 fail closed」；异常注入点更新为新的 live-base writer 调用。
4. `Evidence.Tests.ps1`、`Revert.Tests.ps1`、`Workflow.Tests.ps1`：Postcheck 使用显式
   `-DshCommand` stub 的场景，Commit 传入同一 stub；这正是 R12.3 的宿主一致性要求，而非放宽。
5. `Mutation.Tests.ps1`：guard 删除锚点更新为新的 Commit health 校验文本。
6. `contract.test.mjs`：打包文件数基线 25→26，并把 `AutoUpgrade.Readiness.psm1` 加入必需
   运行面清单。

本地验证（2026-10-30）：

- `pwsh -File test/ps/Run-All.ps1`：22/22 文件、**1,849/1,849 断言**、exit 0。
- `node --test "test/*.test.mjs"`：**20/20**，exit 0。
- 36 个 PowerShell 源码/测试文件 `[Parser]::ParseFile` 全部通过；`node --check` 与
  `git diff --check` 通过。
- 候选包 `dsh-auto-upgrade-0.1.2-rc.6.tgz`：26 文件，SHA-256
  `071664C87C1C15A3575B8B5B32394C907742C14D35B7BAC02B612F6DDA58405F`（`npm pack
  --ignore-scripts`，未安装）。

未完成/待出品人：

- 未安装到 Web/Desktop，未做 Web RPC 实机验证；按交接要求停在验收前。
- 未 push、未打 tag；commit 由本地完成后在简报中给出。
- 不宣称 M1/M2/M3/M4 或 N/N+1 已完成；ROADMAP 残留项（固定路径 rename 窗口、ABA、
  工具级 A/B 等）保持不变。

### 9.7 R12 验收返修施工记录（`0.1.2-rc.7`，本地待验收）

Kimi-K3.1-Pro 复核 rc.6 后确认：六处测试/夹具修正本身合理，但施工仍有五组测试未覆盖的
反向边界。返修仍按测试先行执行，未扩大需求面，也未删除既有断言或降低身份/证据要求。

| # | 复核发现 | 返修结果 | 回归 |
|---|---|---|---|
| 1 | Scan/Verify 对显式 `-DshCommand` 解析失败仍回退 ambient；Scan 甚至返回 `ok=true` 并采用 ambient 版本 | 两个入口都在写 report、建事务之前解析显式宿主；失败返回 `status=host-descriptor-invalid`、`reasonCode=HOST_BINDING_INVALID`、exit 2 | HostIdentity 新增 6 条无写入断言 |
| 2 | `AutoUpgradeReady(COMMIT)` 未把当前 descriptor 交给 validator；同一证据可直接 validator=false 而 readiness=ready | readiness facts 与 COMMIT validator 都接收当前 `HostDescriptor`；`gate.ok` 不再是独立授权 | HostIdentity 新增 readiness 正/反断言 |
| 3 | Restore/Switch 复用既存 live-base 证据时未传当前 descriptor；终态 noop 只看 `reference.status=passed` | 两入口的 existing/fresh validator 共用当前 descriptor；Restore 与 Switch 均用新鲜 validator 决定 `healthNeedsRepair`，并归一化空 owner；需修复时重探并追加当前宿主证据 | ManifestReadiness + RollbackHealth 各新增真实 CLI 场景 |
| 4 | v3 live-candidate 证据可在 raw/main/tx 同删 attemptId 后通过 validator 与 Commit | writer 与 validator 都要求 `scene=live-candidate` 的非空 attempt；拒绝缺失、单边缺失和错绑；标准调用与直接测试 writer 全部显式绑定 | ManifestReadiness + HostIdentity 新增 writer/validator/Commit 反向例 |
| 5 | `deployScripts()` 在 stamp 写入前删除 backup；stamp 失败会留下“新树 + 旧 stamp”，旧树已丢失 | stamp 改为 sibling 文件原子发布；backup 保留到发布成功；失败时把新树移回 staging 并恢复旧树；失败 readiness 保留 sourceHash | registrar 新增只读 stamp 故障注入，证明旧树/旧 stamp 恢复 |

补充覆盖：`Evidence.Tests.ps1` 明确拒绝旧 suite-v2 证据，证明 rc.5 及更早证据必须重跑。

测试先行红灯（生产代码修改前）：

- `HostIdentity.Tests.ps1`：11/50 失败；显式 Scan/Verify、writer attempt、readiness host 均复现。
- `ManifestReadiness.Tests.ps1`：6/57 失败；终态宿主重验与 attempt 删除均复现。
- `registrar.test.mjs`：1 个新增部署用例失败；旧树断言实际读到新树。

本地验证（2026-10-30）：

- `pwsh -File test/ps/Run-All.ps1`：22/22 文件、**1,877/1,877 断言**、exit 0。
- `node --test "test/*.test.mjs"`：**21/21**，exit 0。
- 36 个 PowerShell 源码/测试文件 `[Parser]::ParseFile` 通过；`node --check` 与
  `git diff --check` 通过。
- 候选包 `dsh-auto-upgrade-0.1.2-rc.7.tgz`：26 文件，SHA-256
  `B8E9F8B41330218C1B5ED7071940055D9AC2A4019B45015314BF6DECDA61B0FF`。

#### 9.7.1 Web 安装与实机验证

- **备份**：`$DSH_HOME/auto-upgrade/install-backups/20261030-194223-web/`（package.json +
  cordis.patch.yml，2 文件）。
- **安装**：先停止已由完整命令行确认的 `dsh web --no-open` 宿主（PID 29736），执行
  `dsh plugin --profile web add file:<candidate> --ignore-scripts --prefer-offline`，再用
  `wscript $DSH_HOME/DSH-Hidden-Launcher.vbs` 启动。安装后依赖为 rc.7 tgz，
  `profiles/web/node_modules/dsh-auto-upgrade` 版本为 `0.1.2-rc.7`。
- **哈希比对**：26/26 预期文件齐全；25 个文件字节一致，`package.json` 经 JSON 语义比较一致；
  `cordis.patch.yml` 哈希不变（`494FD313…38FD1`）。
- **RPC 凭据**：从启动日志取得 token URL 后换取 session cookie；token 未写入报告、本计划或对话。
- **技能目录**：探针会话 `session-6c64a279-834f-4a2c-8dbd-9475822f5fbe` 中两个技能均可见：
  `dsh-auto-upgrade.modelInvocable=true`、`dsh-auto-upgrade-apply.modelInvocable=false`。
- **只读扫描**：成功会话 `session-b43c1e90-bb74-4ec2-88d7-0b3367d7a686`；报告
  `$DSH_HOME/auto-upgrade/reports/20261030-114432-755-scan.json`（Markdown 同名）：
  `ok=true`、`gatesOk=true`、6 个 pending、`generatedAt=2026-10-30T19:44:32+08:00`、
  `durationMs=2810`、`collectionDurationMs=1568`，插件项为 rc.7。最新 scan journal 边为
  seq 243→248，均 `ok=true`；前序两次重复只读扫描也均正常结束，未发生 mutation。
- **终态**：state `IDLE`，无 active transaction；报告与 Markdown 均不含用户名、`C:\Users\`
  路径或 token。Web 宿主保持运行，供验收查看。
- Web 实机验证从建会话到报告落盘约 25 秒，远低于 30 分钟闸门。

#### 9.7.2 Desktop 安装

- **备份**：`$DSH_HOME/auto-upgrade/install-backups/20261030-194508-desktop/`（2 文件）。
- CLI 正确拒绝直接管理 Electron 独占的 desktop profile；改用 `plugin_manager`
  安装同一 rc.7 tgz，返回 `application=applied`、`version=0.1.2-rc.7`。
- **哈希比对**：26/26 文件齐全；25 个字节一致，`package.json` 语义一致。
  `cordis.patch.yml` 哈希不变（`CC173D70…D0BF1`），`auto-upgrade-skill disabled: true` 保留。
- **共享执行器**：`$DSH_HOME/auto-upgrade/scripts` 与 rc.7 包内 scripts 12/12 哈希一致；
  stamp 为 `0.1.2-rc.7 696ee9f0…b518f5`。
- `plugin_check` 仅报告既有的无关 `dsh-excel-chat` peer 范围问题。

未完成/待出品人：

- 请出品人重启 Desktop 后完成产品出口验收；本轮未重启、未宣称 Desktop 原生行为已验收。
- 未 push、未打 tag。
- 固定路径 rename 窗口、跨进程部署锁、ABA 持续监测、工具级 A/B 与 N/N+1 仍是已公示
  残留，不由本次返修关闭。

### 9.8 下一阶段施工前任务：R13 安全边界与代码质量收束（已施工，见 §9.9）

本轮审查覆盖全部生产脚本、注册器与主要测试，并并行复核核心库、事务/恢复路径。结论是**不安排独立的大规模性能或去重改造**：候选整树哈希位于不同安全边界，不能为减少 I/O 随意缓存；Switch/Restore 只合并本轮需要的终态 owner 判据，不重写整个恢复框架；journal、部署同步哈希等继续按 ROADMAP 保留。R13 只处理已能复现的错误授权、证据失真、泄漏与误删风险。

现有回归基线：Node **21/21**；PowerShell **22/22 文件、1,877/1,877 断言**，exit 0。以下测试均已在生产代码保持不变的前提下单独运行并取得预期红灯。

| # | 技术路线 | 验收目标 | 施工前测试 |
|---|---|---|---|
| **R13.1 脱敏边界统一** | Authorization/Proxy-Authorization/Cookie/Set-Cookie 在 generic assignment 前按完整逻辑行遮蔽，Bearer 规则保留作纵深；嵌入 JSON 的 scalar/container 共用 quoted-key scanner，先 JSON-unescape 再走同一敏感键判据，不重写通用 assignment。 | 复合 header 不残留第二段，空格/escaped key 不泄漏，多行下一行保持；journal 落点同样无 sentinel，tokenCount/publicKey 控制值不消失。 | `InputBoundary.Tests.ps1` 的 redaction 用例 |
| **R13.2 dump 多文档状态修复** | 在流式 YAML 状态机中，只允许内容前的单个 `---`；`documentSeen` 或 `seenContent` 后再出现 marker 即判 second document。保留全流校验与有界 capture，不回退到 tail 猜测。 | 开头单 marker 正常；`- id → --- → - id` 必须 `ok=false` 且错误指向 second document，现有双 marker/大流行为不变。 | `InputBoundary.Tests.ps1` 的 dump 用例 |
| **R13.3 readiness 与 executor 同判** | 抽共享 executor-preflight，复用 transaction context/lifecycle，不让 VERIFY/PROMOTE/POSTCHECK/COMMIT/RECOVER 各自补一套。REVERT_CREATE 传全 Home/DataDir 并区分 preview/execute 授权；CLOSE_FAILED 复用 RecoveryPlan 且只接受 manual。 | 合法 committed T1 preview/execute 均可 ready，execute 缺 apply 仍拒绝；双 active、copied-home、已有 active Verify 均与 CLI 同判；owner/context 错误优先于证据分支，非 manual CloseFailed 不得 ready。 | `ReadinessExecutor.Tests.ps1` |
| **R13.4 Promote 每次 rename 前重证身份** | 增加阶段感知 guard，不能直接重跑只接受 verified 的 PromotePlan。第一次前重证 live=base 与 candidate=verified，第二次前重证 candidate manifest/ownership/content、quarantine=base 且 live 空缺；补偿恢复前也必须证明 quarantine 仍是可信 base。 | intent 后 live 漂移零 rename；第一次 rename 后 candidate content 漂移不激活且安全恢复 base；quarantine 漂移不恢复、不标 rolled-back，保留人工恢复现场。既有 move-failure/kill 路径保持。 | `PromoteBoundary.Tests.ps1` |
| **R13.5 终态 health-repair 先核 owner，`changed` 按持久化事实** | Switch/Restore 共用终态修复 owner planner：active 为空时还要解析 latest terminal owner，旧事务在任何 probe/attestation 前拒绝；readiness 的 RECOVER/POSTCHECK_LIVE_BASE 使用同一判据。catch 用 action 前后 record hash 兜底计算 changed，不只依赖内存 flag。 | 旧 rolled-back + 新 terminal + active=null 时，Restore/Switch 均 exit 3、零 probe、零 evidence、entry/tx 不变；若健康证据已写后 entry 失败，JSON.changed 与 tx hash 变化一致。合法当前 owner 的健康重试仍可用。 | `TerminalRepairBoundary.Tests.ps1` |
| **R13.6 证据 executable 与 retention 归属** | HostDescriptor 与 Gates 共用 shim 规范化，`.ps1` 记录为实际 `.cmd/.exe/.bat`；writer 在写文件前拒绝 Gate/Descriptor executable 不一致，validator 同时校验 raw gate。retention 的 known 直接来自已解析 inventory.records.txnId，删除第二次 tx 枚举。 | A Gate+B Descriptor 写前拒绝且零文件；coherent re-hash 的 raw mismatch 仍 invalid；合法 `.ps1→.cmd` 正例通过。alias 文件名/内嵌 victim 下 victim 证据保留，真 orphan 仍删除。 | `EvidenceBoundary.Tests.ps1` |
| **R13.7 文档、全量回归与交付** | 施工后同步 ROADMAP、双语 README、CHANGELOG 和本计划；按实际改动核定 rc，不预改版本。依次跑完整 JS/PS 测试、解析、打包、plugin_check 与协作规范的 Web/Desktop 阶梯。 | 新红灯全部转绿且旧 1,877 断言无回归；交付报告给实际通过数、包哈希和实机证据，真实切换仍需当次批准，push/tag 逐次批准。 | 全量回归与交付阶梯 |

施工顺序建议为 **R13.1 → R13.2 → R13.4 → R13.5 → R13.3 → R13.6 → R13.7**：先收小边界，再处理生产 rename；终态 owner planner 先于 readiness 复用，避免再造一套判据。不得通过删除断言、放宽身份/owner 要求、把预期拒绝改成自由文本或跳过二次磁盘复查来求绿。

#### 9.8.1 施工前红灯记录（已确认）

| 测试 | 当前结果 | 红灯所证明的缺失/缺陷 |
|---|---|---|
| `InputBoundary.Tests.ps1` | **30 断言：17 失败 / 13 通过** | Cookie/Set-Cookie 等复合 header 只遮首段、嵌入 spaced/escaped key 泄漏、中央 `---` 被接受；开头 marker 与非敏感控制通过 |
| `ReadinessExecutor.Tests.ps1` | **31 断言：18 失败 / 13 通过** | Revert preview/正路径不可用，VERIFY/PROMOTE/POSTCHECK/COMMIT/RECOVER 与 executor 的 owner/context 判据漂移，非 manual CloseFailed 错放 |
| `PromoteBoundary.Tests.ps1` | **18 断言：17 失败 / 1 通过** | intent 后 live 漂移、rename 间 candidate-content/quarantine 漂移均可进入 promoted，且磁盘 phase 同样错误 |
| `TerminalRepairBoundary.Tests.ps1` | **27 断言：19 失败 / 8 通过** | 旧 terminal health-repair 先 probe/写证据再发现新 owner；readiness 同样错放；已证明 probe+attestation 发生后，tx 已变时 changed=false |
| `EvidenceBoundary.Tests.ps1` | **12 断言：9 失败 / 3 通过** | Gate/Descriptor executable 未交叉校验、`.ps1` 证据身份未规范化、retention 按文件名误删 victim；合法 writer/真 orphan 控制通过 |

合计 **118 条新断言：80 失败 / 38 通过**。Promote/Terminal 初次运行曾先暴露测试变量命名问题，已仅修夹具并重跑；独立复核后又补齐 Set-Cookie、changed 目标路径证明、磁盘 phase 与身份错误断言并再次重跑，以上均为最终计数。46 个 PowerShell 源码/测试文件已做语法解析。施工前只修改开发计划、ROADMAP、测试与测试夹具，**没有修改生产代码，没有 commit/push，也没有在新增测试后运行完整 Run-All**。

### 9.9 R13 施工记录（`0.1.2-rc.8`，本地待验收）

R13 按 **R13.1 → R13.2 → R13.4 → R13.5 → R13.3 → R13.6 → R13.7** 施工。所有生产修改均发生在对应红灯之后；没有删除既有断言、放宽 owner/身份要求或跳过磁盘复查。新增行为只覆盖 R13 已批准范围，不重开 A/B、本体升级、双端编排或新装流程。

| # | 落地结果 |
|---|---|
| R13.1 | 复合 header 在 generic assignment 前按完整逻辑行遮蔽；嵌入 JSON 的 scalar/container 共用 quoted-key 语法，并先做 JSON 转义解码再走敏感键判据。新增 `ConvertFrom-AutoUpgradeJsonQuotedKey`。 |
| R13.2 | 流式 YAML 状态机只接受内容前的单个 `---`；`documentSeen` 或 `seenContent` 后再次出现 marker 即判 second document。 |
| R13.4 | 新增 `Get-AutoUpgradePromoteIdentityProblems`、`Assert-AutoUpgradePromoteIdentity` 与 `Test-AutoUpgradeQuarantineMatchesBase`。两次 rename 前分别重证 physical identity；补偿只移动已证明为 base 的 quarantine，drifted quarantine 保留为 failed 现场。 |
| R13.5 | 新增 `Get-AutoUpgradeRepairOwnerDecision`：corrupt、foreign active owner、多个 active、latest terminal 时间相同均 fail-closed。Restore/Switch 只在健康修复这一有副作用分支调用；普通旧终态 no-op 保持 exit 0。catch 用 record 前后哈希补 `changed`。 |
| R13.3 | 新增 `Get-ReadinessExecutorPreflight`，按 action 复用 context/lifecycle。`REVERT_CREATE` 传入完整 Home/DataDir/StateOwner，preview 不再要求 apply；`CLOSE_FAILED` 复用 RecoveryPlan 并要求 `manual`；VERIFY 对任何既有记录不再宣称可 resume，返回 `OWNER_CONFLICT`。 |
| R13.6 | Core/Gates 共用 `Resolve-AutoUpgradeExecutableShim`；writer 在任何目录/文件写入前比较 Gate/descriptor executable，validator 交叉核对 raw gate；retention 的 attestation 归属改为 inventory 中解析后的 `txnId`，并移除第二次 tx 目录枚举。 |

**兼容性**：transaction schema 仍为 v5，verification report v3，attestation schema v1 / `boot-web-v1` suite v3。raw Gate 与 descriptor executable 不一致的旧证据会 fail closed，必须重跑 Postcheck；合法 v3 证据不变。旧终态记录只有在需要健康修复时才要求成为 latest terminal owner；无副作用的只读 no-op 契约保持不变。

#### 9.9.1 本地验证与交付证据

- `pwsh -File test/ps/Run-All.ps1`：**27/27 文件、1,995/1,995 断言**，exit 0。
- `node --test "test/*.test.mjs"`：**21/21**，exit 0。
- 46 个 PowerShell 源码/测试文件 `[Parser]::ParseFile` 通过；`node --check test/registrar.test.mjs` 与 `git diff --check` 通过。
- 新 R13 五组测试全部由施工前 **118 断言 / 80 失败**转为全绿；旧 1,877 条断言无回归。
- 候选包 `dsh-auto-upgrade-0.1.2-rc.8.tgz`：26 文件，SHA-256
  `180C7FB664D2A903481FB5AEA8B2A63433F47C4AB4ED340C09C4F157EAA0AABD`。
- 最终文档包（仅 Markdown 与候选包不同）：26 文件，SHA-256
  `B58350CF9D8263B9CAB5AC5A1639B39F08C3BE0B0C0915345F6C8748FAA40DBC`；最终包哈希
  记录在外部证据 `$DSH_HOME/auto-upgrade/reports/rc8-delivery-evidence.json`。
- `plugin_check`：48 个已安装插件中仅报告既有的无关 `dsh-excel-chat` peer-range 问题；
  本 bundle 无上报。

**Web 安装与实机**：

- 备份 `$DSH_HOME/auto-upgrade/install-backups/20261030-234940-web/`（package + patch，
  package SHA-256 `A7121DD5…D239`，patch `494FD313…8FD1`）。
- 先按完整命令行确认真实 Web 宿主 PID 38720（父进程 `dsh.cmd web --no-open` 且日志重定向到
  `web-portable.stdout.log`）后停止；安装 rc.8 并重启 launcher。
- 安装后 26/26 预期文件齐全：25 个字节一致，`package.json` 语义一致；profile patch 哈希
  保持 `494FD313…8FD1`。
- RPC 会话 `session-dbe87e43-2cfb-4051-bbe0-e3800858eb56`，模型
  `deepseek-account/deepseek-flash`、effort auto。两个技能均可见：
  `dsh-auto-upgrade.modelInvocable=true`、`dsh-auto-upgrade-apply.modelInvocable=false`。
- 只读扫描报告 `20261030-155239-305-scan.json`：`ok=true`、`status=completed`、
  `phase=SCANNED`、`gatesOk=true`、6 pending、`durationMs=2253`、`collectionDurationMs=1480`；
  journal seq 249–254 全 ok，state `IDLE`、无 active transaction，报告隐私检查通过。
- 部署执行器 stamp：`0.1.2-rc.8 cf423f39…b11592`。RPC prompt 到报告完成仅数秒，远低于
  30 分钟开发闸门；Web 宿主保持运行供验收查看。
- 最终文档包重装时发现 pnpm 对同版本同路径本地 tarball 复用了候选实体；将
  `node_modules/dsh-auto-upgrade` 移到同 profile 的 `.prev-<ts>` 备份后，用 lockfile 重建。
  装后 26/26 文件一致（25 字节 + package.json 语义），最终宿主 HTTP 200 + `__DSH_BOOT__`。
- RPC 的 `session/selectModel` 曾把 Web profile patch 中 `reasoningEffort` 从 auto 写成 high；
  安装完成后已按备份恢复 patch，SHA-256 回到 `494FD313…8FD1`。这属于模型选择的环境副作用，
  不是安装器改 patch。

**Desktop 安装**：

- 通过 `plugin_manager` 安装同一 rc.8 候选包（`application=applied`）；26/26 预期文件齐全，
  25 个字节一致 + `package.json` 语义一致；patch 哈希保持 `CC173D70…8BF1`，
  `auto-upgrade-skill disabled: true` 保留；共享执行器 stamp 同为 rc.8。
- 因 `plugin_manager` 未自动生成 profile 备份，补建
  `install-backups/20261030-235318-desktop-pre-rc8/`，其 `package.json` 从安装前读取内容
  还原为 rc.7 依赖（SHA-256 `62296B05…8C87`），patch 为当前未变的 `CC173D70…8BF1`。
- 未重启 Desktop，不宣称 Desktop 原生行为已验收。最终文档包通过同 profile `.prev-<ts>`
  备份 + 内置 pnpm 11.28.5 重建，26/26 文件再次一致；patch 保持
  `CC173D70…8BF1`，`auto-upgrade-skill disabled: true`，执行器 stamp 仍为 rc.8。
- 外部交付证据：`$DSH_HOME/auto-upgrade/reports/rc8-delivery-evidence.json`。
- 未执行真实 Web/Desktop 升级事务，未 push/tag；Web 宿主保持运行，Desktop 等待出品人重启验收。

### 9.10 R14 施工前任务：恢复与证据边界收束（已施工，见 §9.11）

R14 来自 Kimi-K3.1-Pro 对 rc.8 的全量代码审查与三路并行复核。审查覆盖 12 个生产脚本/模块、
注册器及主要测试。结论是**先修高置信的授权、恢复与证据失真，再做局部效率优化**；不把安全边界上的
新鲜身份/内容重读当成冗余，也不安排独立的大规模性能或恢复框架重写。A/B、本体升级、双端编排、
自更新、N/N+1 与固定路径部署改造均不在本轮范围内。

现有回归基线已在修改生产代码前重新执行：Node **21/21**；PowerShell **27/27 文件、1,995/1,995
断言**，exit 0。以下新测试均已单独运行并取得预期红灯；施工者不得通过删除断言、放宽身份/owner/
证据要求或改变测试期望来求绿。

| # | 技术路线 | 验收目标 | 施工前测试 |
|---|---|---|---|
| **R14.1 Restore 的关闭与预览结果必须如实** | CloseFailed 使用独立 outcome：`aborted` 只表示人工关闭事务，`status=closed-unverified`、`liveHealth=unknown`，清 active 后 state/entry 均为 ATTENTION，不再把 foreign live 写成“IDLE/生产未动/生产面可用”；普通 candidate abort 保持原文案。DryRun 按 planner action 返回 `canExecute`，manual/committed 为 false + exit 2，noop/可执行恢复为 true；`-DryRun -CloseFailed` 作为参数冲突 exit 3。 | foreign live 字节不变、record=aborted、active 清空，但 JSON/state/entry 不暗示健康且明确需人工核验；普通 abort 仍回 IDLE。manual/committed DryRun 与真实执行同拒，所有 DryRun 的 tx/state/journal/entry 零写入，参数冲突有结构化结果。 | `CloseFailedOutcome.Tests.ps1`；`RestoreDryRun.Tests.ps1` |
| **R14.2 Promote 补偿只依赖 quarantine 证明** | `Test-AutoUpgradeQuarantineMatchesBase` 改为只读取 quarantine 的一次 identity snapshot，继续同时证明 base manifest 与 base ownership；不再通过会枚举 live/candidate 的全资源 fingerprint helper。保留两次 rename 前的现有身份重证和失败记录语义。 | 第二次 rename 失败且 candidate-only identity read 抛错时，仍能恢复 proven base：phase=rolled-back、live 为原字节、quarantine 被消费、candidate 留在隔离区。quarantine 本身漂移仍不得恢复。 | `PromoteCompensation.Tests.ps1` |
| **R14.3 首次 COMMIT 与 executor 共用身份前置门** | 抽取首次 Commit 的共享 preflight，供 readiness 与 `Complete-Transaction` 同用： activated shape（live 存在、candidate 不存在、quarantine 存在）、live=candidate、quarantine=base 与当前健康证据缺一不可；committed retry 继续走独立分支，不重验旧 live。ownership-v1 同时匹配 base/candidate 时按 phase/scene 归类：rolled-back→base、promoted→candidate，不扩大接受 foreign ownership。 | valid attestation 下缺 quarantine、candidate 重现、quarantine drift 均使 readiness deny/IDENTITY_MISMATCH 且 executor 同拒、tx 零写入。runtime-only candidate 可保持 manifest 不同而 ownership 相同，rolled-back 能健康重入，promoted 仍识别 candidate。 | `CommitReadiness.Tests.ps1` |
| **R14.4 readiness 封闭输出与 preview/apply 去重** | recordPath 重读失败直接 deny/EVALUATION_UNKNOWN，禁止回退旧对象授权；以统一求值边界把 state/inventory I/O 异常收敛为封闭 envelope。所有 mutating action 复用同一 apply-required 判定：`preview=true` 不要求 apply，execute 必须要求；noop/terminal 特殊路由不变。 | 损坏的 persisted record 即使持有合法旧 committed 对象也不能 ready；REVERT_CREATE、RECOVER、POSTCHECK_LIVE_BASE 遇 malformed state 均返回合法 deny envelope 且零写入。COMMIT、mutating RECOVER、CLOSE_FAILED 的 preview 无 apply 可 ready，execute 无 apply 必拒，授权 execute 正路径不变。 | `ReadinessContract.Tests.ps1`；`CommitReadiness.Tests.ps1` 的 COMMIT preview 用例 |
| **R14.5 SemVer 分裂比较器 fail-closed** | 删除会把 `> =` / `< =` 归一成 `>=` / `<=` 的宽松预处理，使用一条明确的 token 解析路径：合法 `>= 1.2.3` 仍接受，独立 operator 后的 operand 不得是另一个 operator 或 `=...`。不是只删二次合并循环；根本问题是空格归一化改变了 token 边界。 | `> = 1.2.3`、`< = 2.0.0` 及其无空格 operand 变体均抛错，compatibility 返回 unknown/invalid-range；现有合法比较器、caret/tilde、partial 与 prerelease 矩阵不回归。 | `SemVerBoundary.Tests.ps1` |
| **R14.6 快照 manifest 形状严格校验** | `Test-SnapshotIntegrity` 在遍历前验证 manifest 与 `files` 集合形状；逐项验证 path/hash，`stored` 若存在必须为真实 JSON boolean。 malformed JSON/结构错误统一返回 `ok=false` 与 mismatches，不抛异常、不做零检查通过。空 files、合法 hash-only 与 stored 正常项保持兼容。 | `{}`、files=null/标量/对象、缺 path/hash、非法 hash、stored:'false'、损坏 JSON 全部 fail-closed；空 files 与合法 hash-only 仍 ok，正常文件通过、篡改仍失败。 | `SnapshotManifest.Tests.ps1` |
| **R14.7 executor 发布与旧备份清理拆分错误域** | tree + stamp 已成功发布后固定 `ready=true / published=true / targetHash=sourceHash`；旧 backup 删除失败仅写入独立 `cleanupError`，不得覆盖发布 readiness 或触发 EXECUTOR_NOT_READY。staging/target/stamp 校验及 stamp 失败恢复旧树的规则保持不变。 | 只注入 backup `rmSync` 失败时，新 tree/stamp 保留且 provider 无 NOT_READY，cleanupError 可见；现有 stamp 写失败回滚、无效源保护旧树测试继续通过。 | `registrar.test.mjs` 新增 backup-cleanup 用例 |

施工顺序建议为 **R14.1 → R14.2 → R14.3 → R14.4 → R14.5 → R14.6 → R14.7**。R14.3 先建立
共享 Commit preflight，R14.4 再收统一求值/授权边界，避免继续复制分支；R14.5～R14.7 相互独立。
本阶段只修上述边界，不顺带合并 Switch/Restore 全部恢复编排，不引入跨调用身份/证据缓存，也不改变
Postcheck suite、transaction schema 或 verification report schema。

#### 9.10.1 施工前红灯记录（已确认）

| 测试 | 当前结果 | 红灯所证明的缺失/缺陷 |
|---|---|---|
| `CloseFailedOutcome.Tests.ps1` | **21 断言：9 失败 / 12 通过** | foreign live 被写成健康 IDLE，state/JSON 无 unverified 语义；普通 abort 对照通过 |
| `RestoreDryRun.Tests.ps1` | **45 断言：10 失败 / 35 通过** | manual/committed DryRun 假成功、CloseFailed preview 未拒绝、正路径缺 canExecute；零写入断言通过 |
| `PromoteCompensation.Tests.ps1` | **7 断言：4 失败 / 3 通过** | candidate-only 读取故障阻断 proven quarantine 补偿，live 缺失；故障注入与隔离 candidate 控制通过 |
| `CommitReadiness.Tests.ps1` | **24 断言：10 失败 / 14 通过** | 首次 COMMIT 缺 activated shape/base 证明、same-ownership 误分类、COMMIT preview 错要 apply；valid executor/identity 对照通过 |
| `ReadinessContract.Tests.ps1` | **72 断言：23 失败 / 49 通过** | 损坏记录回退旧对象、preview/apply 漂移、三类 state I/O 异常逃逸；封闭 envelope 与 execute 控制通过 |
| `SemVerBoundary.Tests.ps1` | **14 断言：7 失败 / 7 通过** | `> =` / `< =` 被误接受到 compatibility=ok；合法空白与正常 compatibility 对照通过 |
| `SnapshotManifest.Tests.ps1` | **33 断言：19 失败 / 14 通过** | 多类畸形 manifest 零检查通过或抛错，字符串 stored 被宽松转型；空/hash-only/正常/篡改对照通过 |
| `registrar.test.mjs` | **22 测试：1 失败 / 21 通过** | 只删旧 backup 失败就把已发布新 tree/stamp 错标 NOT_READY；21 个既有 Node 用例保持通过 |

合计 **216 条新 PowerShell 断言：82 失败 / 134 通过**，另有 **1 个 Node 用例**按预期失败。
初次夹具运行只修正了测试自身问题（普通 abort 的 tx 后缀匹配、tilde 合法对照版本、快照 RawJson 可选参数
与 Core 导入），未改生产代码或降低断言。新增测试后不再运行完整 Run-All 制造整组红灯；施工者应先逐项
转绿，再执行完整回归与协作规范的交付阶梯。

#### 9.10.2 本轮审查但不进入 R14 的项

- **保留的安全复查**：Promote/Verify 在不同副作用边界重复 candidate-content、manifest 与 ownership
  哈希有独立威胁模型；没有测量与安全等价证明前不合并。Postcheck 的有限采样也不宣称解决 ABA。
- **后续小优化候选**：attestation 同毫秒命名冲突、readiness 同次双验证与 entry inventory 双读、
  CLI OutputPath 成功路径双序列化、SemVer 同次重复解析、Gate 长逻辑行 carry 的近 O(n²) 拼接。
  这些均有明确局部路线，但优先级低于本轮授权/恢复正确性；处理时须用调用计数或分配基准证明收益。
- **后续维护性候选**：Switch/Restore outcome、CLI home/host/Postcheck failure 窄 helper、retention
  时间戳解析骨架、Node 三模式 fixture 与可选 PS 并行/计时。默认串行测试与 CLI 子进程隔离仍是回归
  基线，不为吞吐牺牲隔离。

### 9.11 R14 施工记录（`0.1.2-rc.9`，本地待验收）

R14 按 §9.10 的红灯与顺序完成，没有新增产品面，也没有放开任何身份、owner、证据或授权要求。
版本按协作规范只递增 rc 序号；transaction v5、report v3、attestation v1 / suite v3 均不变。

| # | 落地结果 |
|---|---|
| R14.1 | CloseFailed 使用独立 outcome：`status=closed-unverified`、`liveHealth=unknown`、state/entry 为 ATTENTION，live 未验证且未修改；普通 abort 保持 IDLE。Restore DryRun 返回 `canExecute`，manual/committed exit 2，正常恢复预览 exit 0，`-DryRun -CloseFailed` 在取锁/写入前 exit 3。 |
| R14.2 | `Test-AutoUpgradeQuarantineMatchesBase` 只读取 quarantine 的一次 identity snapshot，同时核对记录的 base manifest 与 ownership；candidate-only 读取故障不再阻断 proven base 补偿。 |
| R14.3 | 新增 `Get-AutoUpgradeCommitPreflight`，readiness 与 `Complete-Transaction` 共用 activated shape、双 ownership 与 live-candidate 证据门；committed retry 独立。ownership 同时匹配时按 phase/scene 归类。 |
| R14.4 | recordPath 缺失/不可读直接返回封闭 deny；统一 try 边界把 state/owner I/O 异常收敛为 EVALUATION_UNKNOWN；所有 mutating action 共用 `Test-ReadinessAuthorized`，preview 不需要 apply。 |
| R14.5 | 删除会把 `> =` 归一成 `>=` 的空格预处理；token 合并拒绝把 operator/`=...` 当作 operand，合法 operator 空白保持。 |
| R14.6 | 快照完整性先校验 manifest/files 形状，再逐项验证扁平 path、64 位 hash 与真实 Boolean stored；畸形 JSON/结构返回 ok=false + mismatch，不抛错、不零检查通过。 |
| R14.7 | executor tree+stamp 发布成功后固定 ready/published/targetHash；旧 backup 删除失败只写 `cleanupError`，不再把已发布执行器标成 NOT_READY。 |

**兼容与测试维护**：唯一既有测试修正是 `Mutation.Tests.ps1` 的删守卫锚点随共享 Commit
preflight 移动；变异仍删除同一健康门并应使 Evidence 套件变红，没有删除断言。CloseFailed 的
JSON/state 语义、Restore DryRun 的 exit/canExecute 契约与 Commit 共享前置门属于对外可见行为，
已同步 README、CHANGELOG、ROADMAP、决策表与 apply runbook；同时把 runbook 中过时的 suite v2
表述校正为 v3。

本地验证：

- `pwsh -File test/ps/Run-All.ps1`：**34/34 文件、2,213/2,213 断言**，exit 0。
- `node --test "test/*.test.mjs"`：**22/22**，exit 0。
- 53 个 PowerShell 源码/测试文件 `[Parser]::ParseFile` 通过；`node --check` 与
  `git diff --check` 通过。
- 新增七组 PS 套件共 216 条断言由施工前 82 红全部转绿；既有断言的 +2 条来自
  Readiness 套件随新语义实际执行到更多合法分支，没有删减断言。
- 候选包 `dsh-auto-upgrade-0.1.2-rc.9.tgz`：26 文件，SHA-256
  `C93384FA4CF6CCB0A9F347D067C8D9127EE5A26D984F64BE9ED9CAA5FC190FD3`。
- 最终文档包同 26 文件，SHA-256
  `697C983DA6B5966F6BD3DF35DEA28463BA0ED65ED3C46F625EC895CED9165E6D`；因包无法包含自身哈希，
  该值与最终重装比对不写入包内，只记录在外部
  `$DSH_HOME/auto-upgrade/reports/rc9-delivery-evidence.json` 和本计划。

**Web 安装与实机**：

- 备份 `$DSH_HOME/auto-upgrade/install-backups/20261031-120538-web/`（package + patch；
  package SHA-256 `1A2628B5…67CDF`，patch `494FD313…38FD1`）。
- 先按完整命令行确认 Web 宿主（`dsh.cmd web --no-open` 及其 node 子进程）后停止，安装候选包并
  重启 launcher；26/26 预期文件齐全，25 个字节一致、`package.json` 语义一致，patch 哈希不变。
- RPC 会话 `session-f9614caa-8efe-49cf-9ab9-143705beda36`：两个技能均可见，
  `dsh-auto-upgrade.modelInvocable=true`、`dsh-auto-upgrade-apply.modelInvocable=false`。
  只读扫描 `20261031-040915-722-scan.{json,md}`：`ok=true`、`status=completed`、
  `gatesOk=true`、6 pending、2,824 ms；journal seq 260 `scan.end ok=true`，state `IDLE`，
  无 active transaction，报告隐私检查通过，执行器 stamp 为 rc.9。
- 最终文档包通过字节相同的 `dsh-auto-upgrade-0.1.2-rc.9-final3.tgz` 重装，避免 pnpm 对
  同版本同路径 tarball 的缓存复用；最终 ROADMAP 增补两条已公示残留后再次打包重装，
  26/26 一致，patch 仍为 `494FD313…38FD1`；最终宿主 HTTP 200 + `__DSH_BOOT__`。
  最终 RPC 会话 `session-6429a702-c026-41a3-955c-d094376c7b4a` 再次完成只读扫描：
  `20261031-041134-941-scan.{json,md}` 为 `ok=true`、`gatesOk=true`、6 pending、2,196 ms，
  journal seq 266，隐私检查通过。Web 宿主保持运行供验收。

**Desktop 安装**：

- 备份 `$DSH_HOME/auto-upgrade/install-backups/20261031-120935-desktop-pre-rc9/`（package + patch）。
- 候选包经 `plugin_manager` 安装，随后最终文档包以字节相同的 `-final3.tgz` 重装，
  `application=applied`；26/26 预期文件齐全，25 个字节一致、`package.json` 语义一致。
  patch 保持 `CC173D70…8BF1`，`auto-upgrade-skill disabled: true`，共享执行器 stamp 为 rc.9。
- 未重启 Desktop，不宣称 Desktop 原生行为已验收；不把“已安装且 disabled”表述成产品出口验收。

**其他证据与未执行项**：

- `plugin_check`：48 个已安装插件中，本 bundle 无 finding；仅既有的无关
  `dsh-excel-chat` peer 范围问题与 private/local 包未上架提示。
- 外部证据 JSON 记录候选/最终包哈希、两端 26/26 比对、两次 RPC 扫描、journal、stamp 与
  测试计数。
- 未执行真实 Verify/Switch/Commit/Revert/CloseFailed 事务；未 push、未打 tag。
  本地 commit 在完成本节与最终复核后生成，提交号写入交付简报。
- 本轮末审查新识别、已写入 ROADMAP 但未施工的两项：CloseFailed 的 ATTENTION 会被下一次
  clean scan 覆盖；executor backup 清理失败只报告一次、不自动重试。两者均不改变本轮
  即时行为验收，留给下一轮设计，不在收尾阶段夹带实现。

---

## 10. 事实清单（本计划依据，可复核）

| 事实 | 值 / 出处 |
|---|---|
| DSH 版本 | 0.2.1-rc.2（npm 全局） |
| dump 开关 | `--dump-config`、`--dump-config-schema`、`--dump-default-config` 均存在（`dsh --help`） |
| boot 标记 | `__DSH_BOOT__` 在 `dsh-client-modules/lib/client.js` |
| skill rank | `bundledSkillDir` 按 rank 600（`dsh-skill-filesystem` README） |
| provider 契约 | `{ name, list(), get(candidate) }`（官方 badge 实现） |
| PowerShell | 7.6.7 Core；Pester 3.4.0 可用（版本旧） |
| Node | v24.18.1 |
| doctor 许可 | BSD-3-Clause |
| guide / feed / plugin-check 许可 | Apache-2.0 / MIT / MIT |
