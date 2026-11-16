# dsh-auto-upgrade

English | [中文](README.zh.md)

**Version:** `0.1.5-agent.4` (Readiness-coverage fix: the roster rehearsal also resolves every preset/loader name against the target core exports and creates a real model session, so a roster that would break session composition can no longer be declared ready; the Desktop core upgrade stays a user-clicked app update. Lineage: `0.1.4-rc.1` was the build the model-delivered Web sessions accepted, `0.1.4-rc.2` its docs-final pack, `0.1.4-rc.3` the live-path completion pack; it supersedes the packed `0.1.3-rc.5`, which is not reusable). The N1–N5 chain now runs as one tested system rather than fixtures proving primitives: `tool-ab-v1` evidence is a hard gate for Verify/Promote/Postcheck/Commit and its v5 attestation hashes the full matrix; core identity is re-resolved from the actual package root after every switch, so upgrades commit the promoted artifact and reverts the restored base; the supervisor persists immutable intent, fences late owners and requires approval on every worker entry; the live supervisor accepts only a promoted core transaction, proves host stops, redacts credentials and paths, and keeps the final host alive with durable `candidateVersion` / `finalHost` evidence; batch activation failure rolls back, re-probes, isolates single culprits and turns infrastructure exceptions into ATTENTION. Web real-machine acceptance is complete, including the isolated real-host live acceptance (`WebLive.Acceptance.ps1 -RealWeb`, committed with durable final-host evidence). Desktop prepare is implemented: the plugin rehearses the Desktop roster in isolation against the target core and writes `desktop-upgrade-pending.json` plus a root reminder; the producer clicks the app update. Durable post-restart resume is N8.4, not yet a completed executor. The first real Desktop acceptance exposed the remaining gap: the core upgrade completed and the roster converged, but a frozen `preset-cordis` override copied from `0.2.1-rc.2` still named `@deepseek-ai/dsh-tool-subagent-control/list-agents`, which `0.2.2-rc.3` no longer exports, so every new session failed to start while all plugin fibers reported active. This pack closes it: static loader resolution (blocking for preset-scoped references), a real `session/create` smoke test, and a resume protocol that pins the rehearsed plugin versions. Its successor `0.1.5-rc.3` closes the second real finding: candidate boots shared the production daemon state, so the `billion-context` 0.1.215 rehearsal rotated the live 0.1.214 proxy for ~36 s; every pre-commit candidate now boots in a private XDG/TEMP sandbox, and the gate fails with `EXTERNAL_STATE_TOUCHED` when production daemon state changes during the candidate boot. DSH baseline `0.2.2-rc.2`, tested through `0.2.2-rc.3`; test-shadow `web` has the real core switch and the real `@changfenhuang/dsh-genui` upgrade) · [Changelog](CHANGELOG.md) · [Requirements](docs/REQUIREMENTS.html) · [Plan](docs/DEVELOPMENT-PLAN.md) · [Roadmap](ROADMAP.md)

> **Environment note:** on this machine `web` is the developer's shadow target for
> exercising auto-upgrade; DSH Desktop is the actual production profile. Tests and
> switches performed against `web` do not touch Desktop's Electron-managed runtime.

A DSH (DeepSeek Harness) bundle that scans your installed profiles for updates, stages
the update in an isolated home, gates it, and then switches by two directory renames —
with a rollback that needs no network and no reinstall.

> **Work in progress.** This is `0.1.x`: the read-only scan, the plugin and DSH-core
> candidate pipelines, the reversible switch, and a real DSH 0.2.2-rc.2 switch in the
> shadow profile work today. The v0.3 policy, durable supervisor, live-activation
> orchestration and failure-layering modules are implemented and unit-tested. A real
> host-side tool probe can create a scoped agent and execute `markitdown`; the
> normal-host activation adapter and isolated real-Web live acceptance work.
> Promoted-candidate A/B is wired into the evidence gates. N8.1 still has to bind final live
> activation to the Transaction/job terminal state; N8.3/N8.4 cover Desktop isolation and durable
> resume. The current package is `0.1.5-agent.4`; the agent suffix is now the only active project-version channel.
> The table below is the honest state, not the aspiration.

## What works today

| Area | State |
|---|---|
| Read-only scan: per-profile dependency inventory, source classification (npm / file / link / git), engine + peer gate, snapshot, report, root entry file | ✅ |
| Candidate build in an isolated home (own `node_modules`), shape check before and after gates, full-stream YAML-shape dump gate, authenticated isolated boot probe, monotonic whole-gate deadline, bounded streaming capture | ✅ |
| DSH-core candidate verification for a global-npm `packageRoot`: exact-version install into an isolated prefix, Node requirement read from the candidate's own `engines.node`, nested-closure/reparse checks, full profile clone, candidate shim, and a hard failure if **any** deployed bundle is skipped | ✅ test-shadow `web` switched to 0.2.2-rc.2 |
| Candidate-content fingerprint over the whole staged profile (including `node_modules`), plus transaction/evidence identity and current-home path binding | ✅ |
| Switch (two renames), rollback (reverse rename), commit; base/candidate/quarantine identity is re-proven immediately before each rename, and compensation restores only a proven base | ✅ |
| Transaction manifest: one non-terminal transaction per outer Home; every live-touching action checks ownership before any write/rename | ✅ |
| Post-switch check: `-Postcheck` boots the live host, requires a `pluginInventory/list` RPC answer, and writes a machine attestation bound to a durable attempt, one owning-host descriptor and suite v4; failed or post-probe-drifted evidence stops at ATTENTION, and Commit requires matching passed evidence | ✅ |
| Per-action readiness: `Get-AutoUpgradeReadiness` returns a closed `ready / deny / model-required` envelope for the nine standard actions, and refuses unknown actions, unsupported schemas, missing facts or evaluation errors | ✅ |
| Post-rollback check: Restore, Switch Rollback and automatic rollback probe the restored base as `scene=live-base`, report physical/health/total timing, and use ATTENTION instead of claiming health when the base probe fails | ✅ |
| Committed revert: a new `kind=revert` transaction with a new txnId; the old committed history is immutable and failure restores the current version | ✅ |
| DSH-core switch/revert through the same two-rename transaction: only the `packageRoot` moves, the global shim stays put, the promoted host is compared with the promotion identity, and a process guard refuses to swap a `packageRoot` a live host is executing | ✅ test-shadow `web` switched to 0.2.2-rc.3 |
| Multi-profile core impact: every shared profile except the target, Desktop and configured skips is copied and dependency-mounted; each gets a bundle-layer dump plus a merged `--dump-config` gate, and profiles declaring `dsh-web-app` also boot. Headless-only profiles are reported as config-only, any failure blocks promotion, and the report records the exclusion reasons | ✅ code-enforced; skips explicit |
| Candidate bundle isolation: `-IsolateBundles` disables every isolatable plugin bundle while keeping the base/web-app runtime enabled, enables batches of at most five, splits failures to exact bundles, and persists only the crashing bundle entries as `disabled: true` | ✅ candidate Verify |
| Switch staged activation: `-StagedActivation` repeats the all-disabled → batched-enable → final sequence after the two renames for core transactions, stores probe evidence under `shadow/<txn>/staged/`, and rolls back on failure | ✅ opt-in; N8.1 binds the default completion chain to final live evidence |
| Durable supervisor: `AutoUpgrade.Supervisor.psm1` and `Invoke-AutoUpgradeSupervisor.ps1` persist one `queue/<txnId>/job.json` with immutable intent, revision, lease/fencing, heartbeat, idempotent terminal replay and explicit ATTENTION reconciliation | ✅ module/CLI tested; the `live` handler consumes a promoted core transaction, while scan/verify handlers are still unwired |
| Live activation and failure layering: `AutoUpgrade.LiveActivation.psm1` stops the managed host, commits the enabled set, starts and probes it; baseline rolls back core, batch isolates failed plugins, final degrades to a verified subset, and a foreign host is never killed | ✅ injected callbacks and a real isolated-Web adapter; N8.1 unifies its evidence with Transaction Commit |
| Tool-level A/B matrix: `AutoUpgrade.ToolProbe.psm1` compares the same plan/scenes, classifies regression / official absorption / pre-existing / warning / invalid evidence, and a passing report is written as `tool-ab-v1` suite v5 whose `planHash` covers the matrix; it is a hard gate for Verify, Promote, Postcheck and Commit | ✅ module + fixture CLI tested; real A/B executed against the promoted core candidate |
| Fail-closed CLI: one action per Switch call; DryRun shares the mutation ownership decision; invalid Home paths return one JSON line; expected domain failures exit 2 and unexpected I/O exits 1 | ✅ |
| Executor deployment: source/target tree hashes, mirror sync and controlled replacement under `$DSH_HOME/auto-upgrade/scripts/`; structured readiness and an `EXECUTOR_NOT_READY / model-required` warning when deployment fails; invalid sources or a failed stamp publication preserve/restore the last known-good executor tree and stamp | ✅ |
| Bounded evidence retention: 5 snapshots per profile, 30 complete report pairs (scan / verify / revert) and 30 scan baselines; snapshot publication is staged, UTC chronology, malformed evidence preserved and counted, single-sided reports left untouched, attestation ownership follows the parsed transaction `txnId`, and active/corrupt transactions suspend cleanup | ✅ |
| Functional probe matrix (tool-level A/B diff against the live profile) | ✅ real host transport, bound into promoted-candidate Postcheck and Commit |
| Dual-end orchestration: verify on Web first, then prepare Desktop | ⏳ rehearsal/prepare delivered; N8.4 durable resume remains |
| Self-update chain + scheduled duty session (automation task) | ⏳ planned (M4) |
| Installing a plugin that is not installed yet; natural-language config | ⏳ planned (M5) |

Earlier releases were tested end to end on Web with two real upgrades
(`clearai-dsh` 0.5.5 → 0.5.6 and `@changfenhuang/dsh-genui` 0.13.0 → 0.14.0). This release
completed a real test-shadow `web` switch to DSH `0.2.2-rc.3` from `0.2.2-rc.2` and then
upgraded `@changfenhuang/dsh-genui` 0.14.0 → 0.16.0 on that new core, each with a genuine
`tool-ab-v1` matrix, Postcheck inventory evidence and Commit. `dsh-tool-ocr` 0.1.3 was refused
by the boot gate instead of being forced: it imports `installSettingsSection` from
`@deepseek-ai/dsh-settings`, an export the 0.2.2 core no longer provides, so the live profile
stays on 0.1.1 and the failed candidate was aborted. Both upgrades were driven from
model-delivered DSH Web sessions whose reports are reviewed by the producer before any
Desktop step; machine evidence stays under `$DSH_HOME/auto-upgrade/`.
`dsh-auto-upgrade-0.1.5-agent.4.tgz` is the daemon-isolation pack: pre-commit candidate hosts use a private XDG/TEMP sandbox, the gate fingerprints production daemon state around every boot and trips `EXTERNAL_STATE_TOUCHED`, root dependency major-downgrades block promotion, and a newly installed plugin is activated in the candidate bundle list. `dsh-auto-upgrade-0.1.5-rc.2.tgz` is the readiness-coverage pack: it adds the two Desktop executors, the roster rehearsal protocol, static loader resolution, the session smoke and their tests; `dsh-auto-upgrade-0.1.5-rc.1.tgz` was the first Desktop prepare/resume tarball and is superseded. `dsh-auto-upgrade-0.1.4-rc.3.tgz` was the live-path completion tarball: it added
process-tree ownership fix and the journal-derived profile path, both found by the
isolated real-host live acceptance. `0.1.4-rc.2` is the docs-final pack of the
Web-accepted `0.1.4-rc.1` code, and `0.1.3-rc.5` was the last planning-era pack.
Installation and Web BootGate evidence for rc.5 are
recorded in the handoff report rather than embedded here, so the documents inside
the tarball cannot refer to an older build.
The T0–T7 tree is covered by **3,666 PowerShell assertions across 60 files plus 36 Node
tests**, adding complete profile-state candidate copies, core-path/evidence binding, incremental
boot-log evidence, host-RPC Postcheck evidence, undeployed-bundle scan classification, executor
process filtering and runbook contracts to the R15 durable `closed-unverified` retry,
owner-aware terminal recovery, Preview-or-Apply Postchecks, DSH 0.2.2 bundle-skip/startup
evidence, registry fallback with explicit selection policies, reparse rejection, retention shape
validation and TEMP redaction. It retains the R14/R13 recovery, evidence, redaction and retention
coverage, plus the earlier candidate/live-base drift, recovery, timeout and deployment tests.
The Desktop side is not covered by a real transaction yet.

## Requirements

- Windows 10/11 with PowerShell 7.
- A DSH install whose profile you want to maintain (developed and tested against
  `0.2.1-rc.2`, `0.2.2-rc.2` and `0.2.2-rc.3`; test-shadow `web` is now on `0.2.2-rc.3`;
  `engines.dsh` is `>=0.2.0-rc.1 <0.3.0-0`).
- `pnpm` on `PATH` — the plugin candidate build installs into an isolated profile.
- For a DSH-core candidate: a Node version satisfying the candidate's own `engines.node`, and
  `npm` available next to the resolved node.
- Network (or a warm pnpm/npm cache) when the target version is not cached.

## Quick start

```powershell
# 1) install the bundle into a profile, then restart the host once
dsh plugin --profile web add <path-to>\dsh-auto-upgrade-0.1.5-agent.4.tgz

# 2) the two skills appear in the catalog; scanning is read-only
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeScan.ps1 -Profiles web

# 3) stage the update in an isolated home and gate it (production untouched)
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -Profile web -Plugin clearai-dsh -Spec 0.6.0

# 4) stop the host, preview, switch and write the Postcheck attestation
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck
# if Confirm omitted -Postcheck, run the standalone probe on the promoted record:
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Postcheck
# then start the host normally and confirm it serves

# 5) Commit requires a passed attestation; or go back
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Commit
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1 -TxnId <id>

# 6) after Commit, create an independent reverse transaction and run it through the same gates
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeRevert.ps1 -TxnId <committed-id> -Confirm
```

A deterministic tool-A/B report can be produced from relative fixtures
(`<FixtureRoot>/<scene>/<fixture>.json`, each with `tools` and `results`). The CLI rejects
traversal/absolute fixture names and exits `2` on a veto when `-FailOnVeto` is set:

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeToolProbe.ps1 `
  -PlanPath .\tool-plan.json -FixtureRoot .\tool-fixtures -OutPath .\tool-report.json -FailOnVeto
```

The real host path is `lib/host-probe.js`: it creates a scoped agent, executes tools and
disposes the agent. It has passed a two-isolated-`web` `markitdown` A/B in the test shadow;
fixture mode remains the deterministic fallback. Neither path is wired into Postcheck yet.

A DSH-core candidate is the same pipeline with `-TargetType Core`, but only a proven
global-npm `packageRoot` closure is accepted. Until the production profile's bundles are
compatible, exercise it against an **isolated** prefix/home:

```powershell
$prefix = "$env:TEMP\au-core-runtime"
$home   = "$env:TEMP\au-core-home"
# install 0.2.1-rc.2 into $prefix and create a throw-away profile with the bundles to test first
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 -DshHome $home `
  -DshCommand "$prefix\dsh.cmd" -Profile <canary-profile> -TargetType Core `
  -Plugin '@deepseek-ai/dsh' -Spec 0.2.2-rc.2
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -DshHome $home `
  -DshCommand "$prefix\dsh.cmd" -TxnId <core-txn> -Confirm -Postcheck
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -DshHome $home `
  -DshCommand "$prefix\dsh.cmd" -TxnId <core-txn> -Commit
```

The core verifier refuses a candidate that skips **any** deployed bundle. On this machine the
shadow `web` profile therefore disabled `dsh-lit-search`, `dsh-secret-scrub` and
`dsh-agent-teams-concourse` before the 0.2.2-rc.2 switch; those packages remain installed as
dependencies and the scan now reports them as `not-deployed`, not as runtime conflicts.
Disabling `dsh-secret-scrub` is a deliberate shadow-environment tradeoff, not a general
recommendation.

The switch does **not** stop the host for you: a running DSH keeps its files open, so
stop it first. `-Postcheck` starts a short-lived host on the new live profile, probes it,
then kills that process tree and writes a machine attestation bound to the transaction and
live identity; start the normal host afterwards (on this machine:
`$DSH_HOME\DSH-Hidden-Launcher.vbs`). A postcheck failure rolls back automatically, and
Commit is refused unless matching passed evidence exists. A failure inside the switch
compensates back to the previous state; nothing is ever deleted. After a rollback, Restore and
`-Rollback` also run a `live-base` probe against the restored profile; an unresponsive or broken
base leaves the entry in `ATTENTION` rather than claiming production is healthy. The temporary
probe preserves `settings.yaml` / `compatibility.json` so it does not leave runtime boot writes
in the restored profile. Use `-DshCommand` on Restore when `dsh` is not resolved from `PATH`.

Committed revert uses `Invoke-AutoUpgradeRevert.ps1`: it creates a new `kind=revert`
transaction from the old committed record without rewriting that history, keeps the current
version in the new transaction's quarantine as the redo source, and then reuses DryRun,
Confirm, Postcheck and Commit. It remains a user-only apply action.

## How it is put together

| Layer | What it does | Why there |
|---|---|---|
| **Bundle** | one `insert` row, a lightweight skill registrar and executor deployment | ships, enables and disables like any plugin, and can be removed completely |
| **Skill** | judging: compatibility, safety, overlap, local forks; a user-only apply gate | knowledge that has to be rewritten every release |
| **Scripts** | scan, snapshot, gates, promote, roll back | deterministic, offline, zero tokens |

The registrar imports **nothing** from `@deepseek-ai/*`; the skills registry is reached
through `inject: ["skills"]` only. That is deliberate: a helper plugin must not be the
thing the version gate rejects on upgrade day.

## What the gates actually check

- `dsh --profile <p> --dump-default-config` — the bundle layer only, so a broken user
  patch layer cannot block it. Non-zero exit fails; exit 0 must also produce a non-empty
  top-level YAML sequence across the **full stream**, not just the retained tail.
  `patch: entry … not found` warnings are counted wherever they occur.
- Every `engines.dsh` and every `@deepseek-ai/dsh-*` peer, resolved against the version
  the host actually ships. A peer that is not on disk is reported as *not resolvable*
  (client-side packages are bundled into the web client, so absence is not proof of
  removal) — it does not become a false failure.
- An isolated boot on `--port 0`: use the printed full URL (including its one-time token)
  for the in-memory probe; with a token, require HTTP 200 plus `__DSH_BOOT__`. A token-less
  probe may still use the established `401`-alive fallback. Evidence stores no query token.
  `live-candidate` Postcheck is suite v4 and also requires a `pluginInventory/list` answer from
  the still-running host; `live-base` stays on v3. Suite-v1/v2 attestations must be regenerated
  with the current host and plan binding.
- Every Verify report and transaction records a canonical host identity digest. Promote,
  Postcheck and Commit refuse a different host, so a second host that silently skips the
  target cannot be authorized by an HTTP 200 alone. Core transactions additionally record
  the verified base and the post-promotion host separately.
- A transaction records `targetKind=profile|core`. Profile paths and fingerprints are
  unchanged; core paths point at the global-npm `packageRoot`, and its small manifest /
  ownership vectors avoid re-hashing the 124k-file closure on every identity check.
- The candidate shape is rechecked after dump/boot and before identity is frozen. A plugin or
  host that rewrites the exact target or removes a declared dependency during boot cannot
  become a promotable candidate.
  Logs are drained incrementally with bounded memory, and the whole gate has a deadline plus
  a bounded cleanup budget.
- A missing declaration is `unknown` with kind `no-declaration`: recorded, held, never
  queued. Malformed ranges, unresolved peers and an unknown host are also `unknown`, but
  carry their own kind and enter the pending list instead of hiding behind "no risk".
- `-NoBoot` is rehearsal-only: it produces `rehearsed` and can never be promoted. A real
  candidate must carry both dump and boot evidence and a finalised report.
- If a failed transaction cannot prove that live is the original base, ordinary Restore
  refuses to touch it. After human inspection, `Restore-AutoUpgrade.ps1 -CloseFailed` closes
  the transaction as `aborted` without modifying live. CLI `changed` covers every persisted
  change (record/attestation/entry), not only production renames.

## Safety and degradation

- A scan changes nothing outside `$DSH_HOME/auto-upgrade/` (plus one entry file).
- The switch moves the live profile into `quarantine/<txn>/original` instead of deleting
  it, and writes a durable recovery-intent record before the first rename. Rollback writes
  its own intent and stable `discarded` path, so a crash in either direction is replayable.
- DryRun cannot be combined with `-Rollback` or `-Commit`; exactly one action is accepted,
  and malformed combinations are rejected before the lock or any write.
- One outer `$DSH_HOME` permits one non-terminal transaction; an older record cannot Commit
  or Rollback after a newer owner exists.
- Commit validates a passed Postcheck attestation against the current txn, live identity,
  suite and file hash. Rollback separately requires a current `live-base` health decision before
  the entry can describe the restored production as healthy.
- Candidate and live must be on the same volume, so the swap stays atomic.
- The registrar deploys the executors outside the package, so a self-upgrade of the
  bundle cannot delete the thing doing the upgrading.
- No UI, ever: everything is configured by asking the agent in a session.

## Known limits

- A plugin update covers one plugin at a time. DSH-core upgrade is proven on the real `web`
  profile: the core was switched from `0.2.2-rc.2` to `0.2.2-rc.3`, then
  `@changfenhuang/dsh-genui` 0.14.0 → 0.16.0 was committed on the new core.
  `dsh-tool-ocr` 0.1.3 was refused by the boot gate (it imports an export the 0.2.2 core
  removed) and its candidate was aborted, so the live profile keeps 0.1.1. Batch
  enable/disable, failure isolation and subset degradation are implemented and covered by
  `FailurePolicy` / `LiveActivationClosure`; the default Switch path still uses the single-boot
  Postcheck. Desktop application updates and shared-Home mixed-version operation remain out of
  scope (M3).
- Core promotion intentionally accepts only a proven global-npm `packageRoot` closure. A
  portable-runtime/Desktop installation shape fails closed until its closure is verified.
  Commit uses the verified base host identity before promotion and the recorded promotion
  host identity after it; a revert has no promotion identity and is bound by its Postcheck.
- Postcheck is `boot-web-v1` host-RPC health plus `tool-ab-v1` suite v5 tool evidence: an
  upgrade Commit requires a frozen A/B matrix whose `sceneB` names the transaction candidate,
  so boot-only v3/v4 attestations cannot commit an upgrade. The matrix still does not prove
  normal-host full functionality or Desktop health; the same limit applies to `live-base`
  rollback health. Reports record physical/health/total timings but do not hard-guarantee
  AC-4's 10-second target when bounded process cleanup is included.
- Committed revert needs the old transaction's quarantine and an unchanged live identity;
  it does not replay snapshots.
- Functional regression detection is a deterministic tool-level A/B matrix bound to the
  transaction candidate. The host-side probe boots a real `dsh web`, creates a scoped agent,
  executes the planned tool and disposes the agent; one protocol is chosen before the first
  execution and never retried after failure. A matrix that cannot be proven is invalid
  evidence, not a pass.
- Windows only. Candidate builds need `pnpm` and, unless the store is warm, network.
- Verify always requires an explicit `Plugin` and `Spec`; moving dist-tags and the
  `SkipInstall` shortcut are never promotable without a verified exact target.
- Not published to npm yet: install from the tarball.

## Authorship & maintenance

- **Authors by version range**
  - `0.1.0` – `0.1.1-rc.3`: **DeepSeek-V4.1-Flash-1017** (AI model, through DeepSeek Harness).
  - `0.1.1-rc.4` – present: **moonshotai-kimi-k3.1-pro** (planning and review) and
    **deepseek-v4.1-flash-1017** (implementation and testing).
- **Producer / repository owner**: KEI.NEO (@neo805) — the human publisher responsible
  for this repository.
- **Maintenance scope**: a personal hobby (vibe-coding) project, published for sharing.
  **No maintenance or updates are promised in response to external demand.**
- **Contribution policy**: this repository has **Issues disabled and does not accept Pull
  Requests**. Forks are welcome under the MIT license.
- **Disclaimer**: the software is provided "as is", without warranty of any kind (see
  LICENSE). Evaluate it yourself before production use.

## Thanks & license

MIT. The candidate-transaction vocabulary (staged / quarantined / promoted / rolled
back) follows [@linxin666/dsh-doctor](https://github.com/zhu1090093659/dsh-web)
(BSD-3-Clause), re-implemented in PowerShell; the skill-registrar shape follows the
official `@deepseek-ai/dsh-skill-badge` (MIT); `dsh-plugin-guide`, `dsh-plugin-check` and
`awesome-dsh-plugin-feed` were used as references for the judging knowledge, the registry
check and the update feed.





