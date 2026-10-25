# dsh-auto-upgrade 开发计划

> **文档版本** v0.1（待出品人批准后开工）
> **对应需求** [REQUIREMENTS.html](REQUIREMENTS.html) v0.2（定稿）
> **第一作者** deepseek-v4.1-flash-1017 · **出品人** KEI · **日期** 2026-10-18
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
│  ├─ Restore-AutoUpgrade.ps1           rollback / 终止事务
│  ├─ lib/AutoUpgrade.Core.psm1         纯函数：canonicalJson/hash/journal/lock/semver/脱敏
│  ├─ lib/AutoUpgrade.Artifacts.psm1    快照、报告、入口文件、state 所有权
│  ├─ lib/AutoUpgrade.Transaction.psm1  事务、指纹、提升、恢复、finalize
│  └─ lib/AutoUpgrade.Gates.psm1        dump/boot 闸门与进程执行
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
| 输入 | `-Home <path>`、`-Profile <name>`、`-Target <kind>:<name>@<version>`、`-Policy <path>` |
| 输出 | stdout 一行 JSON：`{ ok, phase, target, evidence[], next, error? }` |
| 退出码 | `0` 成功 · `2` 门禁未过（预期失败） · `3` 需要人工（审批/待决） · `1` 意外错误 |
| 日志 | 追加 `journal.jsonl`；脚本自身不打印人类话术 |
| 副作用声明 | 每个脚本文件头写明「读哪些路径 / 写哪些路径」 |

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
| **M2 本体单端** | `0.1.2-rc.1` | 全停插件 → 本体切换 → 渐进启用 → 中断恢复 | AC-5/6/9；在本体上走通一次完整单端升级 |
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
| R4 | 跨卷 profile（用户把 `$DSH_HOME` 放别的盘） | rename 不原子 | 同卷断言 + 复制回退（写 journal），不假装原子 |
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

仍待决定：

- 工具级 A/B 探针矩阵仍属 **M1 未完成范围**（出品人已决定 rc.6 暂停）；M2 是本体单端，
  M3 才是双端编排。恢复 A/B 的优先级与起步时间仍待出品人决定。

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
