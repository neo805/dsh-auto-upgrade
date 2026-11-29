# ROADMAP / 当前路线与已知残留

> 当前路线：N9 已交付；N10「真实升级阻断项收口 → 全量回归 → Web 优先的 DSH 0.2.2-rc.5 实战」**已施工完成并通过全量回归**，实战仍需本机人工触发。
> 当前版本为 `0.1.5-agent.12`（N10 收尾 + rc.5 实战首轮修复）；下一批准发布再按协作规范递增。
> N10.8 首次 Web rc.5 实战已执行并中止：`dsh-effort-router` 运行时契约拒载、boot 失败无归因、部署脚本副本陈旧、`failed` 终态像活事务。N10.9 已针对这四类缺陷施工（归因/隔离/部署/收敛），待全量回归与 Web 复测。
> 真实 Desktop/生产升级/真实 scheduler 尚未执行；N9.7 的 M4 能力当前是模块与入口契约，尚未嵌入 Switch/Supervisor 生产调用链。
> 需求以 `docs/REQUIREMENTS.html` 为准，详细技术路线与验收见 `docs/DEVELOPMENT-PLAN.md`；
> 施工代理交接与当前红灯清单见 `docs/N10-HANDOFF.md`；实战步骤见 `docs/N10-PRODUCTION-EXERCISE.md`。
> 版本与发布纪律见 `docs/COLLABORATION.md`。采用 `X.X.X-agent.X`。
> N1–N7 是已交付历史，不再作为当前未完成事项重复排期。
> 已知残留只有在修复或明确退役后才能移除，不得从发布报告中静默消失。

## 当前里程碑状态

| 里程碑 | 当前状态 | 下一缺口 |
|---|---|---|
| **M0** | **已完成**：需求、冻结单、架构边界、测试脚手架 | 仅维护现行文档，不回写历史验收 |
| **M1** | **主链已交付**：扫描、候选冻结、Review、原子 rename、受控执行与三段报告 | N9 安全正确性与局部优化 |
| **M2** | **默认完成链已闭环** | 默认 Core runbook 走 Supervisor live activation；旧 `-StagedActivation` 已在 N10.6 从 Switch 物理删除；真实生产切换仍需人工执行 |
| **M3** | **端到端 DTO 已闭环** | Prepare→Resume 使用 schema v2 DTO，接受 committed/committed-degraded；真实 Electron/完整事务仍需显式实机验收 |
| **M4** | **核心契约已交付，生产接线未完成** | handshake、policy.yml、窗口幂等和 automation bootstrap 已有模块/入口；尚未嵌入 Switch/Supervisor 调用链，真实 scheduler 未运行 |
| **M5** | **显式新装已交付** | InstallNew 复用 Verify/AddBundle，只接受明确包名；真实安装未执行 |

## N8 已交付

| Todo | 交付目标 | 先行测试 |
|---|---|---|
| **N8.0** | agent 版本规则与现行文档事实源 | `test/ps/ReleaseDiscipline.Tests.ps1` |
| **N8.1** | core live-activation 证据、统一终态、Host 身份绑定 | `test/ps/CoreActivation.Next.Tests.ps1` |
| **N8.2** | HostProbe 隔离失败 fail-closed | `test/host-probe.next-stage.test.mjs` |
| **N8.3** | Desktop rehearsal 源隔离、严格激活与准备语义 | `test/ps/DesktopSafety.Next.Tests.ps1` |
| **N8.4** | Desktop durable resume、kill/resume 与失败分层 | `test/ps/DesktopResume.Next.Tests.ps1` |
| **N8.5** | CloseFailed ATTENTION 持久化、attestation 防覆盖 | `test/ps/EvidenceDurability.Next.Tests.ps1` |
| **N8.6** | tool-ab-v2 原始 outcome 与独立重算 | `test/ps/ToolOutcomeEvidence.Next.Tests.ps1` |
| **N8.7** | journal、SemVer、capture 的有计数支撑优化 | `test/ps/Efficiency.Next.Tests.ps1` |
| **N8.8** | 测试进程硬 timeout 与交付收口 | `test/ps/Runner.Next.Tests.ps1` |

## N9 已施工并全量回归通过（`PASS: 87 test file(s)`）

| 范围 | 目标 | 先行测试 |
|---|---|---|
| N9.1 | rollback 第二边界、结构化失败、degraded 证据、baseline 恢复真实性 | TransactionRecovery / ActivationEvidence / LiveActivationRollback / AdapterRollbackFailure |
| N9.2 | Supervisor owner identity、fencing、幂等恢复 | SupervisorOwnership |
| N9.3 | suspended JobObject、daemon 身份、配置完整流 | Gates / Sandbox |
| N9.4 | M2 默认 Supervisor live 路径，旧 staged overlay 退役 | DefaultPathContract |
| N9.5 | Desktop Preparation DTO 与 approved identity transition | DesktopPreparationContract |
| N9.6 | policy.yml 全量 schema、纯草案与人工确认 | PolicySchema / PolicyDraft |
| N9.7 | M4 N→N+1 handshake、fake scheduler、窗口幂等与重建失败 | SelfUpdateHandshake / AutomationBootstrap |
| N9.8 | M5 显式新装，复用 Verify/AddBundle | InstallNew |
| N9.9 | Scan 总在线预算与八个 executor 新文件发布 | ScanOnlineBudget / contract |

详细技术路线和验收目标见 `docs/DEVELOPMENT-PLAN.md`。M4 的需求实现与项目版本号、agent 序号无关。
项目需求者已于 2026-11-17 批准四项 N9 决断：Desktop 自身不豁免全禁用；真实值守默认仅 DryRun、
仅用户明确 Confirm 才创建；automation 重建失败是 self-update Switch 前硬门，切换后失败进入 attention
并保留人工命令；旧 staged flag 在 N9 给迁移错误，下一受控版本再物理删除。以上均为施工约束。

## N10 当前施工清单（测试先行，未完成）

| Todo | 验收目标 | 先行测试 |
|---|---|---|
| N10.1 | plugin/core 新写证据统一 v2/v6；liveRpc=false 零 attestation | N10PluginEvidenceClosure / ActivationEvidence |
| N10.2 | 同 ID 活 owner 与过期 lease 不并发；rollback 结果真实；Resume 不累积 owned host | N10SupervisorSafety / N10WebHostRecovery |
| N10.3 | Desktop Prepare/Resume 含 dsh-auto-upgrade 全禁用和分批恢复 | DesktopPrepare / DesktopPreparationContract |
| N10.4 | Scan 三态、undeclared pending、真实 pickedTag、毫秒 deadline | Scan / N10RegistryDeadline / Efficiency |
| N10.5 | handshake capture 超限 fail-closed，结构化错误正确归因 | SelfUpdateHandshake |
| N10.6 | 物理删除退役 StagedActivation，保留现役 live activation | N10ArchitectureContract / DefaultPathContract |
| N10.7 | 全量测试、pack、Web 验收；AC-4 性能采样明确留 N14 | 固定验证阶梯 |
| N10.8 | 用户触发 Web 第三方插件和 Core rc.5 实战；Desktop 另行批准 | 逐 txn 实机证据 |

技术路线和逐项验收见 `docs/DEVELOPMENT-PLAN.md`；竞品采纳/延后裁决见 `docs/COMPETITOR-REVIEW-2026-11.md`。
N10 完成后可实战升级 Web 第三方插件与 Core；本插件自更新仍须等 N11 的 Switch 硬门与真实 scheduler adapter，不能把 N9 模块契约当成已接线。

## N11+ 候选

- **N11 M4 生产接线：** candidate 内 N+1 handshake/automation，Host-generated id、CAS、可重放人工命令、loopback scheduler adapter 和真实 canary。
- **N12 Web 插件渐进激活：** 只有需求者明确要求第三方插件也走 baseline→≤5→final 时立项；不得复用 core/Desktop 证据冒充。
- **N13 能力与供应链证据、bounded approval：** capability diff、integrity/provenance/scripts/audit、candidate+inventory+policy+TTL 单次审批分别定义契约。
- **N14 InstallNew/性能：** Confirm 参数完整转发；AC-4 冷/热各 20 次，physical/health/total 分开报告。

## 后续测量候选

readiness 哈希/证据复用、registry 有界并发、CLI JSON、retention parser、直接 reparse fixture 与固定路径部署
rename 窗口，均需另行测量和红灯测试，不属于 N9 承诺范围。

## Deferred research follow-ups

These items came from the parallel DSH-host and community-plugin reviews. They remain outside N8;
each needs its own contract and red tests before implementation.

- **Offline packaging gate (A1).** Validate declared bundle/patch composition, host and client entry
  halves, and required package files before a candidate is considered complete. Do not depend on the
  discontinued `dshplugins.co` service or mistake package presence for a working mounted bundle.
- **Optional trust-check evidence (A2).** A clear scan is only one evidence item; an unavailable or
  failed scanner is never a green trust result. Define provenance, degradation and retention first.
- **Third-party probe isolation (A3).** A candidate can ignore the supplied `DSH_HOME` and write the
  real user Home. A separate sandbox/confinement design is required before arbitrary third-party
  startup can claim stronger isolation than the current controlled gate fixtures.
- **Supply-chain evidence.** pnpm/registry integrity, provenance and audit results need bounded,
  reproducible evidence semantics; absence of a result must not be reported as absence of risk.
- **Host dependency-gate semantics.** The community review found an engines-only host path while this
  project deliberately checks engines plus peers. Record the upstream behavior as research, not as a
  reason to silently weaken the project gate; any alignment needs a separate compatibility decision.

## Accepted technical residue

Closed in `0.1.2-rc.10` (see the changelog and `docs/TECHNICAL-DESIGN.md` §10): the optional
`closed-unverified` terminal outcome with legacy inference from the durable `close-failed` step;
owner-aware terminal retry and pure foreign-owner no-op; Preview-or-Apply for both Postchecks; the
legal restore-original retained candidate; reparse-point rejection in executor tree comparison;
snapshot-retention shape validation; TEMP-before-USERPROFILE redaction in both slash forms; explicit
blank-Home rejection; and DSH 0.2.2 target/non-target skip, startup severity and registry fallback.
CloseFailed ATTENTION 持久化、attestation 命名、journal 物化、capture 重扫与 SemVer 重解析
已提升到 N8，不在下方重复计为独立延期项；本清单保留尚未关闭的残留，N9 已关闭项用
**Closed in N9** 标注并仅作审计记录。

- **Closed in N9.1 — R15: ordinary rollback had a mutable expected exit code.** The normal rollback
  executor now treats unexpected persistence failure as exit 1 and carries
  `PERSISTENCE_FAILED` from structured exception metadata, not error text. Domain rejection remains 2.
- **No single Decision type or full ActionSpec table.** rc.10 shares the read-only helpers for
  planner, close intent, owner and apply authorization, and re-reads disk before each side effect.
  A closed data table for all nine actions remains an architecture task, not a claim of this release.
- **Closed in N9.3 — early child processes escaped the Windows Job Object.** Managed processes now
  use suspended create → assign → resume; `AssignedBeforeResume` and `IsProcessInJob` cover the
  former gap. The existing cleanup regression remains as defense in depth.
- **Closed in N9.1 — rollback lacked a second-rename foreign-content check.** Before the second
  rename, rollback re-reads and verifies the quarantine's base manifest/ownership; foreign content
  is preserved and refused.
- **Closed in N9.2 — Supervisor lease/CAS was not execution exclusion.** Live owners are identified
  by PID+start time, successors are refused before handler execution, and stale fencing is checked
  before the adapter action. Exactly-once still relies on the adapter idempotency contract.
- **Closed in N9.3 — gate config capture treated a bounded tail as the full input.** The gate keeps
  a full 16 MiB structured stream separate from the diagnostic tail and fails closed with
  `CONFIG_CAPTURE_TRUNCATED` beyond the budget.
- **Closed in N9.3 — daemon health was PID-only and any-alive.** Each required bundle now needs one
  live instance whose PID, start time and executable match; a missing bundle fails the whole check.
- **Closed in N9.5 — Desktop Prepare→Resume DTO was broken.** Prepare emits schema v2 with
  backup.path/preparedBackupHash/source/expected identity/terminal; Resume consumes it directly,
  accepts committed and committed-degraded, and checks approved identity transitions.
- **Sub-second boot budgets remain best-effort.** URL discovery, settle and cleanup use a
  monotonic Stopwatch and bounded capture, but `Invoke-WebRequest` still rounds its timeout to
  whole seconds and the process-tree kill waits up to one second. A run may therefore overshoot
  the nominal gate budget by a small bounded amount; deadlining and cleanup are no longer
  unbounded.
- **Gate children inherit the parent environment.** Only `DSH_HOME` and the telemetry flag are
  overridden. An environment allowlist is deferred because a legitimate host may depend on
  user-level settings; gate tests explicitly control the fixture variables they use.
- **Executor deployment has a fixed-path rename window.** Deployment moves the old
  `$DSH_HOME/auto-upgrade/scripts/` directory aside and then moves the staged tree into the
  fixed path. Between those two renames the executor path does not exist, and concurrent host
  processes have no cross-process deployment lock. Stamp publication is now atomic and a failed
  stamp restores the previous tree/stamp, but the rename window itself remains. A failed or
  invalid deployment is reported as `EXECUTOR_NOT_READY` (with `model-required` guidance), is
  retried on the next mount, preserves the last known-good tree and never blocks skill
  registration. A complete fix still needs either immutable versioned directories plus a thin
  stable launcher or a crash-safe cross-process protocol. This is deliberately deferred to a
  separate design round; removing the target hash check is not an acceptable shortcut.
- **Executor deployment hashes synchronously on the mount path.** `apply()` verifies both the
  source and deployed tree byte-for-byte on every mount; the stamp cannot replace the target
  comparison because a correct stamp must not hide missing or modified files. Cold/warm mount
  latency has not been measured, so asynchronous deployment or caching is deferred until there
  is a measurement and a clear readiness contract.
- **Recovery orchestration is duplicated across Switch and Restore.** Both entry points apply a
  recovery plan, perform owner-aware terminal repair and write the entry. Their final public
  behavior is covered by tests, but a shared helper is deferred until the R9 recovery matrix has
  settled further; merging them must not bypass the second planner check after disk inspection.
- **The recovery planner fingerprints before terminal/no-op branches.** Terminal retries can
  read manifest/ownership data they do not need, and an unrelated read failure can block a
  no-op. Lazy per-action identity reads are deferred until the phase × filesystem decision
  matrix is made the single source of routing.
- **Failed executor backup cleanup is reported once, not retried.** After tree + stamp publication,
  a failed deletion of the `.previous-*` tree leaves it on disk and returns `cleanupError`. The next
  mount sees the current tree and matching stamp as ready and performs no further cleanup. Keep the
  residue for inspection until a bounded cleanup design exists; do not turn this into a NOT_READY
  publication or delete an unverified backup automatically.
- **Closed in N9.1 — degraded live evidence had no consistent terminal.** Transaction Commit still
  requires final live enabled/failed evidence, and tool outcome remains independently recomputable.
  The writer now records committed-degraded when failedBundles is non-empty; the validator accepts
  both valid terminals and rejects committed+failedBundles or degraded+empty. Desktop/Electron health
  still needs independent acceptance; the `live-base` rollback probe is not a final activation receipt.
- **M4 contracts are not wired into Switch/Supervisor.** The handshake, automation bootstrap and
  window claim live behind modules and thin entrypoints; no production transition yet invokes them.
  Do not describe this as a working self-updating duty loop until integration and a real scheduler
  acceptance exist.
- **Readiness is a finite projection, not continuous monitoring.** `Get-AutoUpgradeReadiness`
  evaluates one action against the on-disk site at one moment; the executors re-read at the
  declared side-effect boundaries, but the mechanism does not solve full ABA, concurrent foreign
  writers or a host installation replaced between evaluation and execution. It also does not
  make CloseFailed/live-base repair automatic: those remain explicit decisions.
- **Readiness still accepts an omitted Home and resolves it by environment/default.** rc.10 rejects an
  explicitly blank or whitespace `DshHome` as INVALID_CONTEXT before any read; an omitted Home keeps
  the normal CLI resolver. A later change that makes readiness itself resolve the default would need
  to preserve this distinction.
- **Readiness can validate the same Postcheck evidence twice.** The facts projection validates
  promoted evidence and the COMMIT branch validates it again, including raw/main hashes and a
  fresh ownership read. Restore/Switch terminal-noop similarly validates existing live-base evidence
  before its finalizer and once more inside it. A call-count measurement supports action-lazy
  evaluation, passing the first terminal result into the finalizer, and reuse within one readiness
  call; cross-call or cross-side-effect caching remains unsafe and is not planned as a shortcut.
- **Postcheck evidence is sampled, not continuous.** The suite-v3 attestation binds the owning
  host installation and live ownership before Commit or after rollback, but it cannot detect a
  full `candidate → foreign → candidate` ABA change that starts and finishes between finite
  identity reads. A complete fix needs continuous filesystem write monitoring or host-internal
  evidence; adding more start/end hashes alone does not solve ABA.
- **The live-base probe preserves only the two runtime-only manifests.** `settings.yaml` and
  `compatibility.json` are saved and restored around the rollback health boot so the temporary
  host does not leave those writes in production. Restoration itself is best-effort: if those
  writes fail, there is no separate runtime-restore alert, though package/patch-layer changes still
  fail the ownership check. Other files a plugin writes during the probe are outside this cleanup
  contract.
- **Candidate content is hashed more than once per successful Verify.** Identity freeze,
  finalization, DryRun and Confirm each recompute a whole-tree hash at separate safety boundaries.
  The cheap manifest/ownership duplication was removed in rc.5, but full candidate-content
  hashing still needs a representative latency/call-count measurement before caching or reuse.
- **Single-purpose identity wrappers derive both fingerprint vectors.** `Get-ProfileIdentitySnapshot`
  intentionally reads the allowlist once for consistent dual vectors, but the ownership-only wrapper also
  hashes the two runtime-only manifests and computes an unused manifest vector. Keep the dual snapshot
  unchanged; if call-count measurements show value, let only single-purpose wrappers share a narrower
  record reader and prove the published hash vectors unchanged.
- **Rollback health reports timing; it does not hard-guarantee AC-4's 10-second target.** The
  restored-base boot probe and bounded process cleanup can exceed the nominal target. rc.5 records
  `physicalMs`, `healthMs` and `totalMs` rather than presenting a rename-only measurement as total
  rollback time.
- **Snapshot staging crash residue is counted, not garbage-collected.** Publication is atomic and
  same-run staging failures are removed, but a process kill can leave a `.staging-*` directory.
  Retention counts a manifest-less leftover as malformed evidence and preserves it for inspection;
  no automatic deletion is performed.
- **M1 lifecycle scope is one outer Home.** A single non-terminal transaction is enforced
  per outer `$DSH_HOME`; per-profile epochs or multi-transaction orchestration are not
  implemented.
- **Revert source proof is ownership/content based.** T2 revalidates live against T1's
  candidate ownership and freezes T1's original content, but does not retroactively prove
  all historical base bytes or arbitrary post-commit code drift outside ownership manifests.
- **Transaction inventory is read more than once per entry update.** Owner lookup and a
  missing-state fallback can enumerate `tx/*.json` twice. Records are small and the command
  lock prevents races, so a single-pass inventory refactor is deferred until record counts or
  measured latency justify it.
- **Snapshot hashing and copying are not atomic against a concurrently running host.** The
  manifest is built from live bytes before small files are copied; rc.5 makes *publication* atomic
  but does not freeze the source files across hash/copy. Snapshots are evidence, not an automatic
  restore source; rework this before snapshot replay is introduced.
- **Online scan still compares plugins with `latest` only.** rc.10 makes the channel explicit
  (`selectionPolicy=npm-latest`, `pickedTag=latest`) and adds registry fallback/reason codes, but
  changing plugin channel semantics is a product decision. Offline remains the default.
- **Online scan remains sequential and has no overall budget.** Each unique npm package can consume
  registry fallback timeouts. N9.9 adds a total monotonic deadline with stable pending evidence;
  bounded concurrency remains a separate measured candidate.
- **Candidate completeness is allowlist-based.** Verify copies the shared manifest list,
  not every possible profile file. Unknown live-only files are neither copied nor rejected
  as a class; a profile outside the supported layout still needs an explicit inventory check.
- **Legacy `0.1.1-rc.4`/`rc.5` transactions have no ownership fingerprints.** They are never used
  for automatic live-touching Confirm/Commit/Rollback. An in-flight or failed legacy transaction
  should be finished or restored before installing a later release; otherwise named Restore
  reports explicit manual recovery.
- **Package-manager routing is not unified with the Host descriptor.** Postcheck attestation 已绑定
  owning Host 的 executable/version/package identity，并共享 `.ps1` shim 规范化；N8.1/N8.2 将关闭
  portable 缺 shim 与 scoped-agent 创建失败的 ambient 回退。Candidate install 的 node/pnpm 仍走独立
  portable/PATH 路径，是否统一 package-manager 路由留待后续，不与本轮 fail-closed 修复混做。
- **Local dependency closure is incomplete.** The candidate copies a shared allow-list of
  profile manifests but does not chase relative `file:`/workspace source trees. Unsupported
  layouts fail visibly; they are not silently rewritten.
- **Single journal append still scans for max seq.** N8.7 只负责把整文件物化改成流式
  `ReadLines`，保持 torn/sparse/seq-less 语义；流式实现仍是 O(J) 扫描。通用 tail-read 或 cache
  需要另有大文件测量，不在 N8 自动引入。
- **Successful CLI file output serializes twice.** `Write-AutoUpgradeCliJson` converts the same
  safe object once for `OutputPath` and again for stdout. Reuse the first JSON string and reserve
  reserialization for the `outputError` branch; stdout/file equivalence and output-error tests must
  remain authoritative.
- **Retention repeats its timestamped-document parser.** Snapshot, report and baseline cleanup each
  implement required-field, timestamp and malformed handling separately. A narrow shared reader can
  reduce rule drift, but file enumeration and per-category grouping must remain intact.
- **CLI and test scaffolding retain deliberate duplication pending a measured cleanup.** Narrow
  home/host/Postcheck-result helpers, the Switch/Restore outcome wrapper, Node's repeated three-mode
  registrar fixtures and optional parallel/timed PowerShell test orchestration are later quality
  candidates. Keep the default serial suite, real CLI process isolation and independent recovery
  planner checks as the compatibility baseline; do not turn these into a broad framework rewrite.
- **Single-sided report files are deliberately retained.** Retention bounds only complete
  JSON/Markdown pairs; an orphan half is left untouched rather than guessed at or deleted.
  Such residue is expected to be rare and must still be reviewed manually if it accumulates.
- **A failed transaction may need the explicit `-CloseFailed` exit.** When live cannot be
  proven to be the base, no automatic rollback is safe. After human inspection,
  `Restore-AutoUpgrade.ps1 -CloseFailed` records `aborted` without touching live; it refuses
  when live is missing or a candidate remains.
- **An unwritable journal cannot be bypassed.** Retention reports `ok=false` plus an
  `unjournaled` count after deletions when the journal cannot be appended; there is no second
  durable audit sink. This must be treated as a human-visible degradation.
- **Snapshot restores are not automated.** Snapshots are hash manifests plus small-file
  copies. Rollback relies on directory renames/quarantine, not snapshot replay.
- **Candidate reparse points lack a direct fixture.** Content fingerprinting records link
  targets without following them, but the focused suite does not yet create a Windows junction
  or symlink with external content.
- **Windows only.** Path/volume and process-tree handling are implemented and tested on
  Windows + PowerShell 7.

## Compatibility

- `engines.dsh`: `>=0.2.0-rc.1 <0.3.0-0`.
- Transaction schema: v5 (v4 identity fields plus `kind`, `revertOf`, `revertSource`,
  `attestations[]`). v4 records remain readable: missing `kind` means upgrade and no
  attestations means Postcheck `notRun`; a v4 promoted record can attach new health evidence,
  but no record may bypass the Commit gate. Recovery itself accepts only v4/v5; future,
  missing or non-numeric schemas and unknown phases return `manual` before any fingerprint or
  rename. `-CloseFailed` refuses the same unsupported records.
- Candidate content identity is `candidate-content-v2`: one global ordinal path sort and JSON
  canonicalization. Transactions created by rc.3 and later declare
  `fingerprintVersion=manifest-v1+ownership-v1+candidate-content-v2`. A non-terminal
  `candidate-content-v1` record cannot be finalized or promoted; it fails closed with a
  re-run-Verify instruction rather than a false content-tamper result. Install rc.3 only when
  there is no active transaction, then re-run Verify for any legacy candidate that must proceed.
- Snapshot ids use `<profile>.<UTC yyyyMMddHHmmssfff>-<contentHash8>`; an identical instant and
  content receives a deterministic `-NN` suffix rather than overwriting the earlier directory.
  Files and `manifest.json` are published from `.staging-*` by one directory move. Scan/Verify/
  Revert report and baseline ids also use UTC milliseconds plus a deterministic `-NN` suffix on
  collision. Retention prefers parsed UTC timestamps embedded in the evidence
  (`createdAt` / `generatedAt`); malformed, manifest-less or unparsable evidence is preserved,
  counted in `malformedSkipped`, and never treated as the oldest deletable item. Legacy names
  remain readable. `Test-SnapshotIntegrity` requires an object manifest with an array `files`
  collection; entries need an in-root leaf path and SHA-256 hash, and `stored` when present must be
  a real Boolean. Malformed manifests return `ok=false` instead of throwing or passing unchecked.
- Dump/boot capture accepts at most 1,048,576 UTF-16 characters per logical output line, checked
  both for every completed line and for the trailing carry. This is a character limit, not a
  UTF-8 byte limit.
- Candidate verification report schema: v3 (pending → final publication bound to
  txnId/profile; revert reports must carry `mode=revert`, `sourceTxnId` and `revertOf` matching
  the transaction's `revertOf` and `revertSource.sourceTxnId`).
- Postcheck attestations: schema v1, suite `boot-web-v1` v4 for `live-candidate` (requires a
  passed host `pluginInventory/list` probe) and v3 for `live-base` post-rollback health. A startup URL containing `token=`
  requires HTTP 200 plus `__DSH_BOOT__`; only a token-less probe may use the 401-alive fallback.
  Suite-v1/v2 evidence predating the current host-installation binding must be regenerated. Authorization
  flags (`gatePassed`, `finalized`, `evidenceComplete`, `readyToPromote`, `result.gateOk`, raw
  `gate.ok`/`gate.marker`) must be real JSON booleans; string or numeric spellings are rejected
  both at the writer boundary and during Commit validation. The canonical plan hash,
  `artifactIdentity.livePath` and ownership expected for the selected scene (candidate for
  `live-candidate`, base for `live-base`) are part of the validated binding.
- Promotion re-proves the resources at both rename boundaries: before the first rename live must
  still be the verified base and the candidate its verified manifest/ownership/content; before the
  second the candidate must still match, quarantine must be the verified base, and live must be
  absent. Compensation restores quarantine only when that base identity is proven; otherwise the
  record stays `failed` for manual recovery and is never reported `rolled-back`.
- Terminal health/metadata repair is owned by the newest terminal transaction when
  `state.activeTransaction` is empty. A corrupt inventory, any non-terminal transaction, a stale
  state owner, or equal newest terminal timestamps return `OWNER_CONFLICT` before any probe or
  evidence write. A failed action reports `changed=true` when the transaction record hash changed,
  even if the entry write later failed.
- Postcheck evidence binds the actual Gate executable: the writer rejects a Gate/descriptor
  mismatch before creating files, and the validator compares the raw gate executable with the
  attested descriptor. `.ps1` commands normalize to their sibling `.cmd/.exe/.bat` in both Core
  and Gates. Attestation retention treats the parsed record `txnId` as ownership authority, not
  the transaction filename.
- Recovery CLI: a `failed` transaction without a provable base requires the explicit
  `Restore-AutoUpgrade.ps1 -CloseFailed` decision; it refuses when live is missing or a
  candidate remains. Successful close returns `status=closed-unverified` /
  `liveHealth=unknown` and writes ATTENTION state/entry; it never claims live health. Restore and
  Switch Rollback accept `-DshCommand`; optional
  `HealthTimeoutMs / HealthProbeTimeoutSeconds / HealthSettleSeconds / HealthCleanupBudgetMs`
  are exposed by Restore. The CLI reports `rollback.physicalMs`, `healthMs`, `totalMs` and
  `healthStatus` (`passed`, `failed`, `unknown` or `not-run`).
- CLI contract: an invalid explicit `-DshHome` returns one privacy-safe JSON line and exit 1.
  Expected gate/precondition failures exit 2, lock/argument conflicts exit 3, and unreadable
  state or unexpected I/O exits 1. DryRun applies the same lifecycle ownership decision as the
  corresponding mutation and reports `canExecute`; Restore preview exits 2 for manual/committed
  plans, and `-DryRun -CloseFailed` is an argument conflict.
- First Commit readiness and `Complete-Transaction` share one preflight: activated live/candidate/
  quarantine shape, candidate-live and base-quarantine ownership, then current live-candidate
  evidence. Committed retry remains independent. When ownership-v1 matches both base and candidate,
  the live scene follows the record phase (`rolled-back/aborted` = base, promoted = candidate).
- Executor deployment reports `cleanupError` separately after tree/stamp publication. A failed
  deletion of the previous backup tree does not undo `ready`, `published`, `targetHash`, or the
  provider's current runbook; staging, target and stamp verification still fail closed.
- `Get-ProfileIdentitySnapshot` reads the manifest allowlist once and derives both
  `manifest-v1` and `ownership-v1`. The published fingerprints and their documented file order
  remain unchanged; Promote requires both the base manifest and base ownership to match live.
- npm partial comparators (`>=1.2`, `>1.2`, `<=1.2`, `<1.2`, major-only forms) use npm release
  boundaries while retaining this project's explicit prerelease participation. They are not a
  byte-for-byte match to node-semver's default prerelease exclusion. Whitespace is legal only
  between one complete operator and its operand; split comparators such as `> = 1.2.3` throw and
  compatibility classifies them as `invalid-range`.
- No runtime npm dependencies and no `@deepseek-ai/*` import in the registrar.

