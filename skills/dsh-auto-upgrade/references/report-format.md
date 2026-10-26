# 报告与入口文件规范

## 扫描报告（`reports/<UTC ts>-scan.md` / `.json`）

事件 id 使用 UTC 毫秒；同一毫秒已有 JSON/MD 或 baseline 时追加确定性 `-NN`。保留策略读取
报告/基线内部的 `generatedAt` 排序，损坏或时间不可解析的文件保留并计入 `malformedSkipped`。

三段式，缺一不可。

```text
# 扫描报告 · <profile> · <ISO 时间>
DSH 版本：<version>      git：<available|unavailable>
闸门：dump-default exit=<n>，timedOut=<bool>，YAML 顶层序列=<ok|失败原因>，耗时 <ms>，警告 <m> 条

## 1. 插件状态
| 插件 | 来源 | 现值 | 声明 | 闸门 | 结论 |
（unknown 区分为 no-declaration / host-unknown / peer-unresolved / invalid-range）

## 2. 功能变化
（本次为只读扫描：仅列出声明变化；实际功能 diff 在 apply 报告中）

## 3. 待决事项
- <条目> [<reasonKind>]：现象 / 影响 / 可选动作 / 不处理后果
```

JSON 侧同一份数据，字段：

```json
{
  "ok": true,
  "status": "completed|no-profiles",
  "gatesOk": true,
  "generatedAt": "<ISO>",
  "mode": "scan",
  "dsh": { "version": "...", "source": "portable-runtime|global-npm|command-prefix|unknown" },
  "tooling": { "git": true, "online": false },
  "profiles": {
    "<name>": {
      "gate": { "gate": "dump-default", "ok": true, "exitCode": 0, "timedOut": false,
                "warnings": 0, "note": null, "durationMs": 123, "error": null },
      "snapshot": { "id": "...", "path": "$DSH_HOME/auto-upgrade/snapshots/...", "files": 3 },
      "dependencies": [
        { "name": "...", "spec": "...", "kind": "npm|file|git|link|workspace|unknown",
          "installed": "...", "engines": "...", "gate": "ok|version-mismatch|broken|unknown",
          "unknownKind": "no-declaration|host-unknown|peer-unresolved|invalid-range|null",
          "decision": "upgrade-available|hold|pending", "reasons": ["..."] }
      ]
    }
  },
  "pending": [ { "item": "...", "why": "...", "reasonKind": "...", "options": ["..."] } ],
  "retentionDeleted": 0,
  "retentionSkipped": "active-or-corrupt-transaction|null"
}
```

`ok=false/status=no-profiles` 时进程退出码为 **3**，`scan.end.ok` 同样为 false；
`gatesOk` 只描述跑过的闸门，不与“扫到了目标”混为一谈。

## 候选验证报告（`reports/<ts>-verify.json` / `.md`）

`schemaVersion=3`，采用 **pending → final** 两段发布。初始 JSON 的
`finalized=false`、`evidenceComplete=false`、`readyToPromote=false`；事务 finalize
后重写最终报告、把最终 hash 绑定回事务。提升时 Switch 同时校验：

- 事务记录为 `verified`，`evidenceComplete=true`、`readyToPromote=true`；
- 报告 hash 与事务记录一致，且报告自身的 `txnId`、`profile`、`schemaVersion` 与事务一致；
- 报告自身 `gatePassed=true`、`finalized=true`、`evidenceComplete=true`、
  `readyToPromote` 与事务一致，`verificationLevel` 与事务 phase 一致；
- 事务 schema v5 的 `candidate-content-v2` 在 DryRun/Confirm 时重算仍一致。报告
  `candidate` 字段记录内容 hash、文件数与总字节数；它只约束提升前的候选，激活后的运行期
  `settings.yaml` 由 ownership-v1 容纳。`candidate-content-v1` 的非终态记录不能 finalize
  或提升，必须重新 Verify；这不是内容篡改。v4 记录仍可读取和恢复：缺省 `kind=upgrade`、
  `attestations=[]`；v4 promoted 可在补 passed Postcheck 后 Commit，但不能绕过健康门。
- Revert 报告使用同一报告 schema，`mode=revert`、`sourceTxnId` 必须与事务的
  `kind=revert` / `revertOf` 一致；它证明源现场已验证，不代表已通过工具级 A/B。

任一条件不满足都拒绝提升。失败报告固定 `verificationLevel=failed`，不得保留
`verified` / `rehearsed`。

## Postcheck attestation（`$DSH_HOME/auto-upgrade/attestations/<txn>/…`）

Postcheck 不是只存在于 CLI 返回值。它必须落一份机器 attestation，并由事务
`attestations[]` 以 `path + sha256` 引用。至少校验：

- `schemaVersion=1`、`type=postcheck`、`scene=live-candidate`、`probeSuite.id=boot-web-v1`、
  `probeSuite.version=2`；
- `txnId` / `profile` 与当前事务一致；
- `result.status=passed`，且 `gateOk` 是真正的 JSON boolean `true`（字符串/数字不算）；
- 带 token 的启动 URL 必须得到 HTTP 200 且 marker=true；401 只允许用于无 token 降级探针；
- `artifactIdentity.liveOwnership` 与当前 live 重算值一致；
- `hostDescriptor.executable` 与 `version` 非空；
- `rawEvidencePath` 位于本 Home 的 attestations 下，且 `rawEvidenceHash` 匹配；
- raw JSON 必须可解析为 `kind=postcheck-raw`，txn/profile/scene、live identity、host、
  `gate.ok=true`、HTTP status 与 marker 都与主 attestation 一致；
- 事务引用的 attestation hash 与文件一致。任一不匹配、缺失或未知都禁止 Commit。

`Confirm -Postcheck` 与 promoted 状态独立 `-Postcheck` 都会写同一类证据；失败结果仍落盘，
随后按策略回滚。Commit 成功后事务才进入 `committed`，成功 Postcheck 本身不自动 Commit。

## 根目录入口文件（`$DSH_HOME/AUTO-UPGRADE-START-HERE.md`）

不依赖 DSH 能否启动，必须回答四问：

1. **现在到哪一步了**（phase + 时间 + 目标）
2. **生产面动没动**（未动 / 已切换 / 卡在 rename 的哪一步）
3. **一条恢复命令**（`Restore-AutoUpgrade.ps1` 的完整调用）
4. **证据在哪**（journal 末 N 行、候选目录、快照目录）

再给一段「交给第三方 Agent 时把哪几个文件一起给它」。

## 令牌与隐私

- 路径一律写成 `$DSH_HOME/...`，不写真实用户名。
- 键名命中 token / api-key / secret / password / cookie / authorization（含 camelCase、
  snake_case）时，结构化值整体替换为 `[REDACTED]`；文本与 JSON quoted-key 同样处理。
- 报告里不出现凭据、cookie、账号、机器名。
- 门禁证据只落 `ConvertTo-GateEvidence` 的白名单字段；原始 stdout/stderr 不落盘，
  因为启动行可能含 token，错误日志可能含本机路径。需要排查时只在交互输出中给有界尾行，
  且先脱敏。
