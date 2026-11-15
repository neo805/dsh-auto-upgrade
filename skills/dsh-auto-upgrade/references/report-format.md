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
- 报告 `hostIdentity` 是 Verify 所用宿主的完整安全投影，`hostIdentityDigest` 与其一致；
  事务 `verificationHostIdentityDigest` 必须同值。Switch、Postcheck、Commit 在当前宿主
  重算后不一致即拒绝；无该字段的旧记录保持兼容读取，但不得凭 HTTP 200 越过宿主身份门；
- 事务 schema v5 的 `candidate-content-v2` 在 DryRun/Confirm 时重算仍一致。报告
  `candidate` 字段记录内容 hash、文件数与总字节数；它只约束提升前的候选，激活后的运行期
  `settings.yaml` 由 ownership-v1 容纳。`candidate-content-v1` 的非终态记录不能 finalize
  或提升，必须重新 Verify；这不是内容篡改。v4 记录仍可读取和恢复：缺省 `kind=upgrade`、
  `attestations=[]`；v4 promoted 仍可恢复或回滚，但升级方向的新 Commit 必须有 v5 工具
  证据，不能只凭 boot-only 证据越过健康门。
- 升级报告必须冻结 `toolProbe`（`tool-ab-v1` 完整矩阵）与 `toolProbeHash`；`sceneA` 绑定
  Verify 时 live 内容指纹，`sceneB` 绑定候选内容指纹（staged 候选用 `candidateSourceContentHash`
  记录提升前的字节）。没有矩阵的 fresh install 只能停在 `rehearsed`，由 Switch 在首次
  rename 前用 `Set-AutoUpgradeStagedToolEvidence` 补证据后才允许提升。
- Revert 报告使用同一报告 schema，`mode=revert`、`sourceTxnId` 必须与事务的
  `kind=revert` / `revertOf` 一致；创建 Revert 事务时矩阵可延后，但 Promote/Postcheck/Commit
  仍必须补齐 `tool-ab-v1` 矩阵并以 `sceneB` 绑定被恢复的候选字节。

任一条件不满足都拒绝提升。失败报告固定 `verificationLevel=failed`，不得保留
`verified` / `rehearsed`。

## Postcheck attestation（`$DSH_HOME/auto-upgrade/attestations/<txn>/…`）

Postcheck 不是只存在于 CLI 返回值。它必须落一份机器 attestation，并由事务
`attestations[]` 以 `path + sha256` 引用。至少校验：

- `schemaVersion=1`、`type=postcheck`、`scene` 与本次用途一致（Commit 用
  `live-candidate`，回滚后用 `live-base`）；升级 candidate 的 `probeSuite.id=tool-ab-v1`、
  `probeSuite.version=5`，live-base 为 3（`probeSuite.id=boot-web-v1`）；
- `txnId` / `profile` 与当前事务一致；
- `result.status=passed`，且 `gateOk` 是真正的 JSON boolean `true`（字符串/数字不算）；
- 带 token 的启动 URL 必须得到 HTTP 200 且 marker=true；401 只允许用于无 token 降级探针；
- candidate 的 raw evidence 必须含 `hostProbe.schemaVersion=1`、`kind=host-rpc`、
  `ok=true`、`status=passed` 和 entries 数组；inventory 只证明挂载，不证明工具可调用；
  v5 还必须含原始 `gate.toolProbe` 矩阵，且 `probeSuite.planHash` 与矩阵重新计算结果一致；
  没有矩阵的 boot-only 证据不得用于升级方向的 Commit。
- `artifactIdentity.liveOwnership` 与当前 live 重算值一致，并等于该场景要求的 transaction
  ownership（候选场景用 `candidateOwnershipFingerprint`，回滚场景用
  `baseOwnershipFingerprint`）；
- `hostDescriptor.executable` 与 `version` 非空；
- `rawEvidencePath` 位于本 Home 的 attestations 下，且 `rawEvidenceHash` 匹配；
- raw JSON 必须可解析为 `kind=postcheck-raw`，txn/profile/scene、live identity、host、
  `gate.ok=true`、HTTP status 与 marker 都与主 attestation 一致；
- 事务引用的 attestation hash 与文件一致。任一不匹配、缺失或未知都禁止 Commit。

`Confirm -Postcheck` 与 promoted 状态独立 `-Postcheck` 都会写同一类证据；失败结果仍落盘，
随后按策略回滚。Commit 成功后事务才进入 `committed`，成功 Postcheck 本身不自动 Commit。

### 回滚后的 `live-base` 证据

Restore、Switch Rollback 与候选 Postcheck 失败后的自动回滚，在两次目录 rename 完成后再运行
同一 `boot-web-v1` 探针，但写 `scene=live-base`，并以 `baseOwnershipFingerprint` 校验
attestation 身份。探针启动前保存、结束后恢复真实 profile 路径
（`$DSH_HOME/profiles/<profile>`，不是 core 的 packageRoot）下的 `settings.yaml` /
`compatibility.json`，避免临时宿主把运行期写入留在回滚现场；package/patch 层被改写仍由
ownership 校验拒绝。
终态重试发现 `live-base` 缺失、失败或与当前 live 不符时，会重新探针；已有当前 passed
证据则不重复启动宿主。

CLI 的回滚结果至少带：

```json
{
  "phase": "rolled-back",
  "rollback": {
    "physicalMs": 12,
    "healthMs": 1830,
    "totalMs": 1842,
    "healthStatus": "passed|failed|unknown|not-run",
    "attestation": { "status": "passed", "sha256": "..." }
  }
}
```

`healthStatus=failed/unknown` 时 CLI `ok=false`、exit 2，事务仍是物理 `rolled-back`，active
owner 已清空，根入口进入 ATTENTION 并写明“生产健康未知”。不得自动再次提升候选，也不得把
`live-base` 的失败证据用于 Commit。`totalMs` 包含探针与有界清理，不自动满足 AC-4 的 10 秒目标。

## CLI JSON 与退出码

- 显式 `-DshHome` 不存在或不是目录：五个入口均输出单行 JSON（`status=invalid-home`），exit 1，
  不创建目录、不回显原始路径。
- exit 0：成功或幂等 no-op；exit 2：预期门禁/前置/健康失败；exit 3：锁忙、参数冲突或需要
  人工所有权裁决；exit 1：未知状态、损坏记录、意外 I/O 或 OutputPath 失败。
- Switch/Restore 的 DryRun 与真实动作共享 lifecycle owner 判定；不得预览成可执行后再拒绝。
- 缺 Postcheck 的 Commit 拒绝结果中，`next` 指向独立 `-Postcheck`，不是 Restore。

## 快照发布

快照先在 `.staging-*` 同级目录写入 `files/` 与 `manifest.json`，成功后一次目录 rename 发布。
失败只清理本次 staging；遗留的半成品在 retention 中计入 `malformedSkipped` 并保留供检查。


## 根目录入口文件（`$DSH_HOME/AUTO-UPGRADE-START-HERE.md`）

不依赖 DSH 能否启动，必须回答四问：

1. **现在到哪一步了**（phase + 时间 + 目标）
2. **生产面动没动**（未动 / 已切换 / 卡在 rename 的哪一步）
3. **一条恢复命令**（`Restore-AutoUpgrade.ps1` 的完整调用）
4. **证据在哪**（journal 末 N 行、候选目录、快照目录）

再给一段「交给第三方 Agent 时把哪几个文件一起给它」。

## 令牌与隐私

- 路径一律写成 `$DSH_HOME/...`，不写真实用户名。
- 键名命中 token / api-key / secret / password / passphrase / cookie / authorization /
  private key / access key / secret access key / credential（含 camelCase、snake_case）时，
  结构化值整体替换为 `[REDACTED]`；文本、quoted JSON、query 与 assignment 同样处理。
- `tokenCount` 等非凭据计数键不能被过度遮蔽；`publicKey` 不是私钥。
- 报告里不出现凭据、cookie、账号、机器名。
- 门禁证据只落 `ConvertTo-GateEvidence` 的白名单字段；原始 stdout/stderr 不落盘，
  因为启动行可能含 token，错误日志可能含本机路径。需要排查时只在交互输出中给有界尾行，
  且先脱敏。
