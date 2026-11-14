# ROADMAP / 已知残留

This file records accepted residue and deferred work. An item stays here until it is fixed
or explicitly retired; it must not be silently dropped from a release report.

## Deferred product work

- **Tool-level A/B probe matrix (M1: host transport proven in the test shadow; wiring outstanding).**
  Tool-level A/B belongs to **M1**, as the requirements state; M2 is the body single-end route,
  not A/B. `0.1.3-rc.5` adds `AutoUpgrade.ToolProbe.psm1` with a same-plan `tools/list` +
  local-fixture `tools/call` matrix, regression / official-absorption / pre-existing / warning /
  invalid-evidence classification, and `tool-ab-v1` suite v5 evidence. The host-side
  `lib/host-probe.js` creates a scoped agent, passes it to `ctx.tools.execute`, and passed a real
  two-host test-shadow A/B of `markitdown`; it is still not wired into Postcheck and has not run
  against a promoted 0.2.2 candidate. Existing candidate evidence remains shape + dump + boot +
  `pluginInventory/list`; inventory visibility proves only that a bundle mounted. Remaining work:
  run the probe against the promoted candidate, write its report into Postcheck evidence, and
  keep every report clearly labelled “test-shadow host A/B” until then.
- **DSH-core production rollout (M2: real switch done; staged activation opt-in only).** The same
  transaction supports `targetKind=core`; a real `0.2.1-rc.2 → 0.2.2-rc.2` switch committed on
  test-shadow `web` after it disabled `dsh-lit-search`, `dsh-secret-scrub` and
  `dsh-agent-teams-concourse` and verified a 0-skip candidate. Postcheck passed and the normal
  host restarted with inventory 226/197; two plugin upgrades then committed on 0.2.2.
  T5-B now code-enforces enumeration of every profile sharing the same packageRoot, with
  `coreImpact.skipProfiles` as the auditable escape hatch; every impact profile is copied,
  dependency-mounted, dump-gated and boot-gated, and a real `web --dump-config` maps all 16
  isolatable bundles. T6 now performs candidate isolation: disable all isolatable bundles,
  enable batches of ≤5, attribute failures down to single bundles, and persist only failed
  bundles as `disabled: true`. `Switch -StagedActivation` now wires that sequence into the
  core Postcheck as an opt-in after the two renames, but the default path does not run it and
  it has not been exercised on a promoted 0.2.2 candidate. `0.1.3-rc.5` adds the durable
  supervisor, the live-activation primitive (stop → commit enabled set → start → probe),
  baseline/batch/final failure layering and foreign-host ATTENTION. `AutoUpgrade.ProfileActivation.psm1`
  writes/restores one managed live disable block, but is not yet called by the production Switch.
  Remaining work: wire the live adapter into the production Switch, run the tool A/B against a
  promoted candidate and write it into Postcheck evidence, make staged activation the default,
  and cover a proven shared-Home Desktop/CLI mixed-version policy plus a real Desktop transaction.
  Do not report “M2 fully complete”.
- **Dual-end orchestration (M3).** Web is the tested end. Desktop receives the bundle, but no
  real Desktop transaction is claimed until the producer runs one.
- **Self-update chain and duty session (M4).** N→N+1 handshake, scheduled session and
  automation bootstrap remain planned.
- **Install-new / natural-language configuration (M5).** Not implemented.

## Deferred research follow-ups

These items came from the parallel DSH-host and community-plugin reviews. They are deliberately
outside R15; each needs its own contract and red tests before implementation.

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
The ordinary scan/ATTENTION-clearing rule remains outside this round.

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
- **CloseFailed attention is not sticky across a later clean scan.** The close writes
  `ATTENTION` / `close-failed-unverified` because live was neither verified nor modified, but a
  subsequent scan with no active/corrupt transaction publishes a fresh `IDLE` state and entry.
  That scan can therefore hide the still-unverified live condition. Preserve the attention marker
  until an explicit verification/acknowledgement action, or define a dedicated clear command, in a
  later round; R14 intentionally fixes only the immediate CloseFailed outcome.
- **Failed executor backup cleanup is reported once, not retried.** After tree + stamp publication,
  a failed deletion of the `.previous-*` tree leaves it on disk and returns `cleanupError`. The next
  mount sees the current tree and matching stamp as ready and performs no further cleanup. Keep the
  residue for inspection until a bounded cleanup design exists; do not turn this into a NOT_READY
  publication or delete an unverified backup automatically.
- **Postcheck is boot-level health plus inventory.** `boot-web-v1` suite v4 proves a temporary
  live-profile CLI Web host starts, answers HTTP and returns `pluginInventory/list`; it does not
  prove the normal host restarted, tool-level function, A/B equivalence or Desktop/Electron
  health. The `live-base` rollback probe keeps suite v3 and has the same limit.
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
- **Attestation names can collide within one millisecond.** The writer API uses only txnId and
  its caller-supplied timestamp in the basename. Two writes with the same record and `Now` can
  replace the first raw/main pair and invalidate its transaction reference. Standard CLI probes
  take longer and hold the transaction lock, so this is a low-frequency writer-API residue;
  add collision-free names or fail-closed overwrite protection in a later evidence cleanup.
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
- **Host/tool routing is only partly unified.** Postcheck attestations resolve one owning host
  installation and bind its executable/version/package identity; R13 also shares `.ps1` shim
  normalization and cross-checks the Gate executable. Candidate installs still resolve node/pnpm
  through a separate portable/PATH path, so routing package-manager invocation through the same
  descriptor remains deferred until host-A/B integration coverage is added.
- **Local dependency closure is incomplete.** The candidate copies a shared allow-list of
  profile manifests but does not chase relative `file:`/workspace source trees. Unsupported
  layouts fail visibly; they are not silently rewritten.
- **Single journal append remains O(file size).** `Add-JournalEntry` reads the file once to
  derive `seq`. Retention now collects results and uses `Add-JournalEntries`, so a batch pays
  one read plus one append instead of rereading the journal per deletion. Before considering a tail-read
  or cache, replace `ReadAllLines` with streaming `ReadLines` so the full max-seq scan does not also hold
  an O(file) line array; preserve torn/sparse/seq-less semantics and measure memory on large journals.
  A general tail-read or cache remains deferred until measurements justify it.
- **Long capture lines cause repeated carry copying.** `Add-ManagedText` concatenates and splits
  the growing logical-line carry for every chunk. Near the 1 MiB character limit this creates
  avoidable allocation and near-quadratic copying, although memory and time remain bounded. A
  future change should scan only new chunks and preserve the existing limit/EOF/warning semantics;
  use an allocation or elapsed-time comparison rather than a fragile timing assertion.
- **SemVer comparison reparses within one range evaluation.** The input version and comparator
  targets are parsed repeatedly for comparator sets. Reuse parsed values only within one call after
  the malformed-comparator correctness fix; do not add a cross-call compatibility cache.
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
