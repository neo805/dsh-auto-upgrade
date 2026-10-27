# dsh-auto-upgrade 开发计划

> **文档版本** v0.3（R9 质量收束）
> **对应需求** [REQUIREMENTS.html](REQUIREMENTS.html) v0.2（定稿）
> **第一作者** deepseek-v4.1-flash-1017 · **出品人** KEI · **日期** 2026-10-18
> **本轮增补** moonshotai-Kimi-K3.1-Pro · 2026-10-26（单 Web / 单插件技术路线讨论；
> R9 审查与任务设计）· DeepSeek-V4.1-Flash-1017 · 2026-10-26（R9 施工）
> · DeepSeek-V4.1-Flash-1017 · 2026-10-27（R10 施工与交付；R11 施工）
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
