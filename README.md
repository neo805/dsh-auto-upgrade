# dsh-auto-upgrade

English | [中文](README.zh.md)

**Version:** `0.1.2-rc.10` (DSH baseline `0.2.1-rc.2`; R15 terminal/evidence hardening: durable `closed-unverified` retries, owner-aware terminal recovery, Preview-or-Apply for both Postchecks, DSH 0.2.2 bundle-skip and startup evidence, registry fallback with explicit selection policies, and reparse/retention/TEMP boundaries; installation and real-machine evidence are recorded in the changelog) · [Changelog](CHANGELOG.md) · [Requirements](docs/REQUIREMENTS.html) · [Plan](docs/DEVELOPMENT-PLAN.md) · [Roadmap](ROADMAP.md)

A DSH (DeepSeek Harness) bundle that scans your installed profiles for updates, stages
the update in an isolated home, gates it, and then switches by two directory renames —
with a rollback that needs no network and no reinstall.

> **Work in progress.** This is `0.1.x`: the read-only scan, the candidate pipeline and
> the reversible switch work today; the remaining parts (M1's tool-level functional probe
> matrix, dual-end orchestration, scheduled self-upgrade) are planned but **not implemented
> yet**. The table below is the honest state, not the aspiration.

## What works today

| Area | State |
|---|---|
| Read-only scan: per-profile dependency inventory, source classification (npm / file / link / git), engine + peer gate, snapshot, report, root entry file | ✅ |
| Candidate build in an isolated home (own `node_modules`), shape check before and after gates, full-stream YAML-shape dump gate, authenticated isolated boot probe, monotonic whole-gate deadline, bounded streaming capture | ✅ |
| Candidate-content fingerprint over the whole staged profile (including `node_modules`), plus transaction/evidence identity and current-home path binding | ✅ |
| Switch (two renames), rollback (reverse rename), commit; base/candidate/quarantine identity is re-proven immediately before each rename, and compensation restores only a proven base | ✅ |
| Transaction manifest: one non-terminal transaction per outer Home; every live-touching action checks ownership before any write/rename | ✅ |
| Post-switch check: `-Postcheck` boots the live host and writes a machine attestation bound to a durable attempt, one owning-host descriptor and suite v3; failed or post-probe-drifted evidence stops at ATTENTION, and Commit requires matching passed evidence | ✅ |
| Per-action readiness: `Get-AutoUpgradeReadiness` returns a closed `ready / deny / model-required` envelope for the nine standard actions, and refuses unknown actions, unsupported schemas, missing facts or evaluation errors | ✅ |
| Post-rollback check: Restore, Switch Rollback and automatic rollback probe the restored base as `scene=live-base`, report physical/health/total timing, and use ATTENTION instead of claiming health when the base probe fails | ✅ |
| Committed revert: a new `kind=revert` transaction with a new txnId; the old committed history is immutable and failure restores the current version | ✅ |
| Fail-closed CLI: one action per Switch call; DryRun shares the mutation ownership decision; invalid Home paths return one JSON line; expected domain failures exit 2 and unexpected I/O exits 1 | ✅ |
| Executor deployment: source/target tree hashes, mirror sync and controlled replacement under `$DSH_HOME/auto-upgrade/scripts/`; structured readiness and an `EXECUTOR_NOT_READY / model-required` warning when deployment fails; invalid sources or a failed stamp publication preserve/restore the last known-good executor tree and stamp | ✅ |
| Bounded evidence retention: 5 snapshots per profile, 30 complete report pairs (scan / verify / revert) and 30 scan baselines; snapshot publication is staged, UTC chronology, malformed evidence preserved and counted, single-sided reports left untouched, attestation ownership follows the parsed transaction `txnId`, and active/corrupt transactions suspend cleanup | ✅ |
| Functional probe matrix (tool-level A/B diff against the live profile) | ⏳ M1 outstanding (implementation paused) |
| Dual-end orchestration: verify on Web first, then prepare Desktop | ⏳ planned (M3) |
| Self-update chain + scheduled duty session (automation task) | ⏳ planned (M4) |
| Installing a plugin that is not installed yet; natural-language config | ⏳ planned (M5) |

Earlier releases were tested end to end on Web with two real upgrades
(`clearai-dsh` 0.5.5 → 0.5.6 and `@changfenhuang/dsh-genui` 0.13.0 → 0.14.0).
`0.1.2-rc.10` is covered by **2,826 PowerShell assertions across 36 files plus 24 Node tests**,
including R15 durable `closed-unverified` retry, owner-aware terminal recovery, Preview-or-Apply
Postchecks, DSH 0.2.2 bundle-skip/startup evidence, registry fallback with explicit selection
policies, reparse rejection, retention shape validation and TEMP redaction. It retains the R14/R13
recovery, evidence, redaction and retention coverage, plus the earlier candidate/live-base drift,
recovery, timeout and deployment tests. The Desktop side is not covered by a real transaction yet.

## Requirements

- Windows 10/11 with PowerShell 7.
- A DSH install whose profile you want to maintain (developed and tested against
  `0.2.1-rc.2`; 0.2.2 bundle-skip and startup-log behavior is covered by fixtures;
  `engines.dsh` is `>=0.2.0-rc.1 <0.3.0-0`).
- `pnpm` on `PATH` — the candidate build installs into an isolated profile.
- Network (or a warm pnpm store) when the target version is not cached.

## Quick start

```powershell
# 1) install the bundle into a profile, then restart the host once
dsh plugin --profile web add <path-to>\dsh-auto-upgrade-0.1.2-rc.10.tgz

# 2) the two skills appear in the catalog; scanning is read-only
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeScan.ps1 -Profiles web

# 3) stage the update in an isolated home and gate it (production untouched)
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -Profile web -Plugin clearai-dsh -Spec 0.5.6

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
  Postcheck suite version 3 is current; suite-v1/v2 attestations must be regenerated with the
  current host and plan binding.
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

- `0.1.x` covers one plugin at a time; DSH-core upgrades and the Desktop half are not
  automated yet (M2/M3).
- Postcheck is `boot-web-v1` (suite version 3) health evidence, not tool-level A/B, normal-host full functionality
  or Desktop health. The same limit applies to `live-base` rollback health. rc.5 reports
  physical/health/total timings; it does not hard-guarantee AC-4's 10-second target when the
  bounded process cleanup is included.
- Committed revert needs the old transaction's quarantine and an unchanged live identity;
  it does not replay snapshots.
- Functional regression detection is composition-level today (gates + evidence); a
  tool-level A/B probe matrix is not implemented. This is outstanding **M1** scope, not M2;
  implementation is intentionally paused.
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
