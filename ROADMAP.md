# ROADMAP / 当前路线与已知残留

> 当前路线：N8「完成链校正 → Desktop 续测 → 证据与局部效率」已全部交付
> （`0.1.5-agent.4`，N8.0–N8.8 已提交）；下一阶段候选见下方 N9。
> 需求以 `docs/REQUIREMENTS.html` 为准，详细技术路线与验收见 `docs/DEVELOPMENT-PLAN.md`；
> 版本与发布纪律见 `COLLABORATION.md`。采用 `X.X.X-agent.X`。
> N1–N7 是已交付历史，不再作为当前未完成事项重复排期。
> 已知残留只有在修复或明确退役后才能移除，不得从发布报告中静默消失。

## 当前里程碑状态

| 里程碑 | 当前状态 | 下一缺口 |
|---|---|---|
| **M0** | **已完成**：需求、冻结单、架构边界、测试脚手架 | 仅维护现行文档，不回写历史验收 |
| **M1** | **主链已交付**：扫描、候选冻结、Review、原子 rename、受控执行与三段报告 | N9 安全正确性与局部优化 |
| **M2** | **Web 主链与真实验收已交付；默认完成链进行中，仍未默认 staged** | AC-6 的全禁用基线/≤5 分批需显式 `-StagedActivation`；默认路径不得冒充闭环 |
| **M3** | **Web 已验证；Desktop rehearsal/prepare/durable resume 已交付，双端实机仍进行中** | 双端真实完整事务尚未在 Desktop 执行；跨端结论仍保守串行 |
| **M4** | **未开始** | N9-B 自更新 handshake、scheduled session、automation bootstrap |
| **M5** | **未开始** | N9-C install-new、自然语言 policy 草案与人工确认 |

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

## 后续候选

- **N9-A 安全正确性：** 配置截断、Gate 创建即入 JobObject、daemon/PID 身份、依赖交互归因、
  restore 结构化失败分类。
- **N9-B M4：** N→N+1 自更新 handshake 与默认关闭的 automation bootstrap；值守会话策略待 M4
  核心实现后再裁定。
- **N9-C M5：** install-new 离线闭包与自然语言 policy 草案，不直接写生产策略。
- **N9-D 局部优化：** readiness 哈希、在线扫描有界并发、CLI JSON、retention parser 与直接 reparse fixture。

上述顺序是建议而非已批准需求；M4 的需求实现与项目版本号、agent 序号无关。
Desktop 当前按“用户点击应用更新/重启、项目只管理插件恢复”施工；是否自动操作 Electron 安装器
保留裁定未决，优先级、重要性与紧急程度均低。值守会话等 M4 实现后再议，当前不创建定时任务。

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
已提升到 N8，不在下方重复计为独立延期项；本清单只保留 N8 之外的残留。

- **R15 partial: ordinary rollback still uses a mutable expected exit code.** The CloseFailed path no
  longer wraps record/journal I/O as a domain exit 2, but the normal rollback executor still carries
  `expectedFailureCode=2`; a SaveRecord/journal I/O failure in that path can still be misreported.
  Replace it with structured exception metadata in a later convergence; do not classify by error text.
- **No single Decision type or full ActionSpec table.** rc.10 shares the read-only helpers for
  planner, close intent, owner and apply authorization, and re-reads disk before each side effect.
  A closed data table for all nine actions remains an architecture task, not a claim of this release.
- **Early child processes can escape the job object.** The launcher is assigned to a Windows
  Job Object after `Process.Start()`, so a child spawned in that short window is not covered.
  The current regression proves cleanup after assignment; a suspended-process assignment is
  deferred because it requires a native process-creation path.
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
- **Postcheck evidence is not the final activation receipt.** `tool-ab-v1` 已接入硬门，但
  最终 live enabled/failed 集合尚未成为 Transaction Commit 的必要证据（N8.1），v1 也缺少
  可重算 outcome（N8.6）。Desktop/Electron health 仍需独立验收；`live-base` rollback probe
  同样不能代替最终激活回执。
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
- **Online scan remains sequential.** Each unique npm package can consume its 8 s request timeout;
  there is no overall online budget or bounded concurrency.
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
