# Changelog

All notable changes to this project are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/); versioning follows
`X.X.X-rc.X` with the rules in [COLLABORATION.md](COLLABORATION.md).

## [0.1.1-rc.2] - 2026-10-24

First real-upgrade rehearsal on DSH Web: `clearai-dsh` 0.5.5 → 0.5.6, then
`@changfenhuang/dsh-genui` 0.13.0 → 0.14.0, one at a time. Both completed
verify → switch → commit, and the host booted healthy after each.

### Fixed

- **Candidate build no longer goes through `dsh plugin add`.** That command enforces the
  host compatibility gate and refused the *whole* install because an unrelated dependency
  (`billion-context-dsh`) is incompatible with 0.2.1 — so no candidate could ever be
  built for this profile. Verify now rewrites the candidate manifest and runs
  `pnpm install --ignore-scripts --prefer-offline` in the candidate profile, then lets
  the gates judge the result.
- **Gates resolve an executable shim.** `Get-Command dsh` returns `dsh.ps1` on this
  machine; handing a `.ps1` to `Start-Process` fails with "not a valid Win32 application".
  `Resolve-DshCommand` now prefers the sibling `dsh.cmd` / `dsh.exe`.
- `pnpm` is invoked through the runtime `pnpm.mjs` with node (hardening; the earlier npm
  `.ps1` shim turned out to be a red herring for the real failure above).
- **Executor scripts are deployed on mount.** The skills point at
  `$DSH_HOME/auto-upgrade/scripts/`, but nothing created that path — so on a fresh
  install the runbook's first command did not exist. `apply()` now copies the bundled
  `scripts/` there, version-stamped and best-effort, which also keeps the executors
  outside the package so a self-upgrade cannot delete the thing doing the upgrading.

### Verified

- Two sequential upgrades on Web, each committed only after the restarted host answered
  200 with the boot marker; `skills/list` still reports both auto-upgrade skills; the
  `clearai` preset creates a session; the scan reports the new versions.
- Self-upgrade of the bundle to `0.1.1-rc.2` on Web, after which the Web agent loaded the
  skill and ran the **deployed** executor (journal seq 65–66, new scan report).

## [0.1.1-rc.1] - 2026-10-18

Milestone M1: **candidate verification and a reversible switch**. No Web host was
touched for this release; the end-to-end path is exercised by an offline rehearsal.

### Added

- `AutoUpgrade.Transaction.psm1`: `created → staged → verified → promoting → promoted
  → committed` with a durable recovery-intent record written *before* the first rename,
  a same-volume guard, and compensation that puts the original back when the second
  rename fails. Nothing is deleted: displaced directories move under
  `quarantine/<txnId>/`, so an interrupted promotion leaves evidence, not a hole.
- `AutoUpgrade.Gates.psm1`: the bundle-layer dump gate (`--dump-default-config`, exit
  code + `patch: entry … not found` warnings) and the isolated boot gate (port 0, parse
  the printed URL, probe HTTP, treat 401 as alive, kill the whole process tree, timeouts).
- `Invoke-AutoUpgradeVerify.ps1`: snapshot, isolated candidate home, install the
  requested spec there, run both gates, write a verify report. Production untouched.
- `Invoke-AutoUpgradeSwitch.ps1`: `-DryRun` preview, `-Confirm` promotion, optional
  `-Postcheck` with automatic rollback, `-Rollback`, `-Commit`.
- `Restore-AutoUpgrade.ps1`: roll back a promoted transaction or abort a staged one;
  idempotent, finds the latest transaction when no id is given.
- Tests: 136 PowerShell assertions (core, artifacts, gates, transaction, rehearsal)
  and 9 node tests; the rehearsal drives verify → switch → restore against a throwaway
  home with a stub `dsh`.

### Changed

- `Get-ShortHash` accepts lengths 6–64 (transaction ids use 6 hex characters).

### Known limits

- **Web real-machine verification deferred** at the producer's request until a real
  plugin upgrade arises; M1 is verified by the offline rehearsal and the gate tests.
- The A/B layer is currently composition-level (gates + evidence). Tool-level probe
  diffs need a session and move to M2.

## [0.1.0-rc.1] - 2026-10-18

First milestone (M0): **read-only scan**. Nothing is installed, switched or edited.

### Added

- Bundle layer with a single `insert` row (`auto-upgrade-skill`) and a ~60-line skill
  registrar that imports nothing from `@deepseek-ai/*` and registers rank 600.
- Two skills: `dsh-auto-upgrade` (model + user invocable, judging runbook) and
  `dsh-auto-upgrade-apply` (user only, `modelInvocable: false`).
- `Invoke-AutoUpgradeScan.ps1`: per-profile dependency classification
  (npm / file / link / git / unknown), engine and `@deepseek-ai/dsh-*` peer resolution
  against the shipped host versions, bundle-layer gate (`--dump-default-config`),
  snapshot, baseline, Markdown + JSON report, root entry file, journal, single-instance lock.
- `AutoUpgrade.Core.psm1`: canonical JSON, short hashes, semver parse/compare/ranges,
  spec classification, append-only journal with torn-line tolerance, lock, atomic write.
- `AutoUpgrade.Artifacts.psm1`: allowlisted profile snapshots (live config only, never
  `*.bak-*`), integrity verification, report renderer, entry-file writer.
- Tests: 9 node tests (registrar + package invariants) and 73 PowerShell assertions
  (core + artifacts), both dependency-free.
- Documentation: requirements v0.2 (HTML), development plan, collaboration norms,
  bilingual README.

### Known limits

- Apply, promote, rollback and candidate verification are not implemented yet (M1).
- `-Online` lookups are opt-in and only cover npm dist-tags.
- Skill visibility requires one host restart after install.
