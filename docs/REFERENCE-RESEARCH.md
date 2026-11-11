# 参考项目调研与复用依据

> 本文保存技术选型的证据与许可边界，不承载当前待办。调研结论只描述所读版本；接入新机制前
> 仍须在当前 DSH 上重验。现行实现见 [TECHNICAL-DESIGN.md](TECHNICAL-DESIGN.md)。

## 1. 调研方法与总判断

方法：`npm pack` 取包、展开、从 source map 的 `sourcesContent` 还原 TypeScript，逐文件阅读；
不是只读 README。可移植的主要结论是：

1. 随包 skill 采用官方 badge 的 provider 注册形态，而不是 cwd 相对的 `bundledSkillDir`。
2. 可做到零 `@deepseek-ai/*` import，避免辅助插件在升级当天被精确 peer 闸门拒载。
3. 最值得复用的是「候选事务 + 门禁 + 快照 + journal + 确定性计划」；本项目额外需要
   基线对照与有限证据链，不能把绝对启动成功当作 A/B 等价。

## 2. `@linxin666/dsh-doctor` 0.3.24（BSD-3-Clause）

| 模块 | 已核实的机制 | 本项目取用方式 |
|---|---|---|
| `transaction.ts` | created/staged/promoted/committed/rolled-back/failed/aborted；恢复意图、同卷 rename、quarantine 与补偿 | 以 PowerShell 语义重写，保留目录事务，不复制代码 |
| `gates.ts` | bundle dump、隔离 Home 启动、URL 解析、boot marker、超时与退出检查 | 外部依赖可注入；当前再加全流形状、token 和 deadline 约束 |
| `snapshot.ts` | 清单白名单、逐文件哈希、大文件只记哈希、还原前校验 | 只作证据快照；rollback 不走逐文件 replay |
| `journal.ts` | append-only JSONL、seq 推导、撕裂行容错 | 保留可恢复审计，不让 journal 成为物理现场唯一权威 |
| `plan.ts` / `hash.ts` | 稳定动作排序、canonical JSON、planHash | 用于报告/计划身份绑定，不伪造跨资源原子提交点 |

它主要提供绝对断言（dump 是否过、是否启动、修复是否完成），没有本项目需要的同一探针矩阵
A/B 基线对照。许可允许语义重写；若未来复制具体片段，必须保留 BSD-3 版权声明与来源。

**明确不取：** 修复规则集、恢复控制台 UI、supervisor/受监管启动器。共存而不替代，不重造
第二个 doctor。

## 3. `dsh-plugin-guide` 0.3.35（Apache-2.0）

可复用的是表达与判据框架：

- 「事实表 → 对插件作者的后果 → 实践建议」，每条带可复核出处，未知标 `UNVERIFIED`；
- 「五个最新不是同一个东西」：npm latest / next / alpha、master tag、本机实际；
- `SKILL.md` + 分主题 references 的渐进式披露。

只改编格式和失败族框架，不搬运其大型知识库正文。来源与版本需在衍生 references 中注明。

## 4. `awesome-dsh-plugin-feed` 0.20261017.3（MIT）

`market.json` 与 `packages.json` 已提供 source repo、install target、profile、verified 状态等映射。
本项目只在用户点名新装包时作为来源校验参考，不集成市场、不做推荐，也不把其验证状态替代
本地兼容与候选门禁。

## 5. `dsh-plugin-check` 0.1.0（MIT）

当时核实的注册表接口为 `GET {origin}/api/v1/plugins/{packageName}.json`，findings 包括
`patch-shipped / rows-resolvable / client-half-shipped / prebuilt / stale`。后续平行调研发现原
`dshplugins.co` 服务已停更，因此这里只保留历史技术参考，不再计划接入在线注册表。可复用的是
离线 packaging 形状检查；它必须独立立项，且本地是否该升级仍由本项目证据链决定。

## 6. 官方 `@deepseek-ai/dsh-skill-badge`（MIT）

所读版本随 DSH `0.2.1-rc.2` 发货。其关键形态：

- 以包内 URL 定位 skill 与 resourceBase；
- candidate 包含 name/description/invocation/provider/source/rank/locator；
- provider 提供 `list()` 与 `get()`，由 `ctx.skills.registerProvider()` 注册。

本项目同构实现，但有两处刻意差异：

1. 不为 `BUNDLED_SKILL_RANK` import 精确 peer，直接使用有出处注释的字面量 600；
2. 注册判断 skill 与用户专用 apply skill，后者 `modelInvocable=false`。

## 7. 自家 `dsh-effort-router` 0.2.14

沿用其 bundle 单行 insert、`engines.dsh` 宽区间、文件白名单、`node --test` 布局和无重测试框架
的工程纪律。它是脚手架参考，不提供本项目的升级事务语义。

## 8. `dsh-undo-savepoint` 0.5.0（MIT）

调研方式为 `npm view` + 临时目录 `npm pack` 后只读，不安装、不挂载、不运行其测试。它解决的是
配置/插件改坏后的文件级撤销与急救，与本项目「是否升级及目录事务」不是同一层。

可借鉴：

- manifest BOM/JSON/shape、bundle 可解析性、重复 loader id 等离线预检的形状；
- bundle 安装目录/profile/宿主托管三分类；
- 全停插件时 bundles、profile patch、home patch 三面一致与备份；
- 秘钥正则、崩溃签名、注册器逐服务降级等失败族候选；
- 恢复前保护当前状态、执行前重证目标、保留 redo 来源与如实分级结果。

不得直接照搬：其依据包含较旧 DSH；当前宿主可能把 bundle 解析/兼容错误收进
`skippedBundles`，所以「解析不到即硬失败」必须逐版实测。

明确不取 blob 内容寻址库、vault、逐文件恢复、watcher、消息级撤销、局外 UI、ZIP 导入导出、
对宿主产物打容错补丁或版本豁免。这些与本项目目录事务、无 UI、生产零改动或收益/复杂度原则
冲突。

## 9. 当前复用矩阵

| 来源机制 | 当前落点 | 方式 / 许可 |
|---|---|---|
| doctor 事务、quarantine、恢复意图、补偿 | `AutoUpgrade.Transaction.psm1` + Switch/Restore | PowerShell 语义重写 / BSD-3 |
| doctor dump/boot、外部进程注入 | `AutoUpgrade.Gates.psm1` + Verify/Evidence | 语义重写并加本项目边界 / BSD-3 |
| doctor 快照、journal、hash | Core / Artifacts | 语义重写；自研稳定序列化 / BSD-3 |
| plugin-check 离线 packaging findings | 后续独立预检；不接入已停更注册表 | 只取判据，不复制实现 / MIT |
| feed 的来源映射 | 未来新装来源校验 | 读取数据，不集成市场 / MIT |
| undo-savepoint 的恢复语义 | 独立 Revert、失败族与预检参考 | 只取判据，不取逐文件恢复 / MIT |
| plugin-guide 的知识组织 | skill references | 引用与改编 / Apache-2.0 |
| skill-badge 注册器 | `lib/index.js` | 同构、去 peer import / MIT |
| effort-router 工程形态 | 全仓 | 自有复用 |

## 10. 调研时核实的环境事实

| 事实 | 所核实值 / 出处 |
|---|---|
| DSH 基线 | `0.2.1-rc.2`；后续兼容仍以当前实机重验 |
| dump 开关 | `--dump-config`、`--dump-config-schema`、`--dump-default-config` |
| Web boot 标记 | `__DSH_BOOT__`，见于 `dsh-client-modules/lib/client.js` |
| skill provider | `{ name, list(), get(candidate) }`，官方 badge 实现 |
| bundled skill rank | 600，`dsh-skill-filesystem` README |
| 开发运行时 | PowerShell 7、Node 22/24；具体版本以当前交付证据为准 |
| 许可 | doctor BSD-3；guide Apache-2.0；feed/plugin-check/undo-savepoint MIT |

这些事实解释技术路线从何而来，不构成对未读版本或未测平台的兼容承诺。

## 11. 2026-11 两份平行调研的补充结论

### 11.1 DSH 本体升级能力

- 插件更新能力首发于 `0.2.2-alpha.2`，在 `0.2.2-rc.1` 正式宣布；官方 GUI 的 in-place
  remove→install 与联网恢复，不替代本项目的隔离候选、目录事务、离线回滚和独立证据。
- `0.2.2` 会把不兼容 bundle 写为 stderr `skipping profile bundle`，进程仍可能 exit 0。
  目标 bundle 被 skip 必须失败；非目标 skip 只能形成 degraded 证据，不能伪装成完整 verified。
- `startup failed:` 与 warning / `did not activate` 必须分级；新增 startup log 只保存脱敏、
  有界的诊断投影，不把原始路径、token 或任意日志正文带入报告。
- 宿主 engines 检查采用包含 prerelease 的 semver 语义。本项目保留
  `>=0.2.0-rc.1 <0.3.0-0`，不因本轮适配提高最低版本。

### 11.2 近期社区同品类插件

- 四插件调研结论为“零替代”：以 `@moyumole/dsh-plugin-updates` 为代表的直接 live 修改、
  无快照/隔离/引导验证和联网回滚，不满足本项目恢复保证，反而验证现有技术路线。
- 可借鉴的是 latest/update/incompatible/failed/unsupported 等状态表达、npmjs→npmmirror
  回退、被动发现和批量交互；R15 只吸收前两项中对只读扫描必要且可测的部分，不引入 UI
  或批量升级。
- 离线 packaging gate、可选 trust-check、隔离第三方探针、pnpm 供应链取证、宿主
  engines-only 语义差异均需独立验收，登记在 [ROADMAP.md](../ROADMAP.md)，不在本轮顺带实现。
- 原报告区分【源】/【测】/【档】证据；这里只采纳能复核的结论，不把其他插件的 README
  当作本项目已经具备的能力。
