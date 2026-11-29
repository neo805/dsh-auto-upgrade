# dsh-auto-upgrade

English | [中文](README.zh.md)

**Version:** `0.1.5-agent.12` · [Changelog](CHANGELOG.md) ·
[Requirements](docs/REQUIREMENTS.html) · [Plan](docs/DEVELOPMENT-PLAN.md) ·
[Roadmap](ROADMAP.md) · [Collaboration norms](docs/COLLABORATION.md)

`dsh-auto-upgrade` is a DSH (DeepSeek Harness) bundle that scans installed profiles for
updates, verifies a candidate in an isolated home, and switches with two directory
renames. Rollback is a reverse rename: no network and no reinstall.

> **Status.** The N9 safety and ownership closure is delivered: rollback revalidates the
> source boundary, degraded live activation is recorded truthfully, the supervisor is
> single-owner, daemons are identified by process start time and executable, large
> config dumps are no longer truncated, Desktop prepare/resume share one DTO, and
> policy/install-new/self-update contracts are covered by tests.
>
> **Boundaries.** The M4 self-update handshake and automation bootstrap are contract
> modules and entry points, not yet wired into the Switch/Supervisor production path.
> The Desktop app update remains a user-clicked Electron action; no real Desktop
> transaction, real scheduler task, or real production upgrade was performed in N9.

## What works today

| Area | State |
|---|---|
| Read-only scan: per-profile dependency inventory, source classification, engine and peer checks, snapshot, report, bounded online registry budget | ✅ |
| Plugin candidate: isolated home, exact Spec install, full profile clone, shape checks, dump and authenticated boot gates | ✅ |
| Core candidate: global-npm `packageRoot`, exact version in an isolated prefix, Node requirement from the candidate itself, closure and reparse checks, candidate shim | ✅ |
| Transaction: two-rename switch and rollback, durable recovery intent, identity rechecks before each boundary, compensation only to a proven base | ✅ |
| Supervisor: one non-terminal job per queue, owner process identity, lease/fencing, heartbeat, idempotent terminal replay | ✅ |
| Live activation: stop and prove the host is down, enable in bounded batches, isolate failures, keep the final host alive, write `live-activation-v1` evidence consumed by Commit | ✅ |
| Desktop: prepare with backup hash and versioned preparation DTO; durable resume after restart; Electron update still applied by the user | ✅ prepare/resume |
| Policy: one `policy.yml` schema for schedule, mode, scope, budget, rollout and retention; natural-language edits produce a pure draft + diff, never a direct write | ✅ |
| Explicit new install: requires a user-named package and Spec, refuses ambiguity, reuses Verify with `-AddBundle`, never calls npm/pnpm directly | ✅ |
| Self-update contract: N calls N+1 through a child process with `--contract-version`, validates the JSON handshake and never imports candidate modules | ✅ contract only |
| Automation bootstrap: DryRun by default; explicit Confirm with an injected scheduler port; task ownership and window claims are idempotent | ✅ contract only |
| Evidence and readiness: bounded retention, recomputable tool A/B outcomes, closed readiness envelopes, structured CLI failures | ✅ |

## Requirements

- Windows 10/11 with PowerShell 7.
- A DSH installation whose profile you want to maintain.
- `pnpm` on `PATH` for plugin candidate builds.
- For a core candidate: a Node version satisfying the candidate's own `engines.node`, and
  `npm` next to the resolved node.
- Network or a warm package cache when the target version is not cached.

The bundle declares `engines.dsh` as `>=0.2.0-rc.1 <0.3.0-0` and has no runtime
dependencies.

## Quick start

```powershell
# 1) install the bundle into a profile, then restart the host once
dsh plugin --profile web add <path-to>\dsh-auto-upgrade-<version>.tgz

# 2) materialise the runtime scripts once (and after every plugin upgrade)
pwsh -File $env:DSH_HOME/profiles/web/node_modules/dsh-auto-upgrade/scripts/Install-AutoUpgradeRuntime.ps1 `
  -DshHome $env:DSH_HOME -Force

# 3) scan is read-only
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeScan.ps1 -Profiles web

# 4) build and gate a plugin candidate in an isolated home
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1 `
  -Profile web -Plugin <plugin-name> -Spec <exact-version>
```

The runtime copy under `$env:DSH_HOME/auto-upgrade/scripts` is the only place the command
line is meant to run from; it carries a `.scripts-version` marker. A stale copy refuses to
run (`DEPLOYED_SCRIPTS_STALE`) instead of silently upgrading an old core with old gates, and
`Scan` reports the drift as a pending item. Refreshing it is what `Install-AutoUpgradeRuntime.ps1`
does — `dsh plugin add` alone does not create it.

For a **core** transaction, the default completion path is the Supervisor; a bare
`Switch -Commit` is not the core completion chain:

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck

pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSupervisor.ps1 `
  -QueueRoot $env:DSH_HOME/auto-upgrade -TxnId <id> -Kind live -Profile <profile> -Start -Confirm
```

Only `committed` or an explicitly isolated `committed-degraded` terminal counts as done;
`attention`, `rolled-back` and `failed` are reported as failures.

When the candidate core boots but one bundle refuses to load, the gate now attributes the
failure to the named entry (`refusalClass`, `failingEntries`, `BUNDLE_REFUSED_CONTRACT` for a
runtime-contract whitelist, `BUNDLE_REFUSED_DECLARATION` for `engines`/peer ranges). A core
`Verify` retries that candidate once with bundle isolation enabled — the refusing entries are
written to `disabled: true` and the upgrade continues — unless `-NoAutoIsolate` is passed.
The report's `nextActions` lists the decision in priority order, with the first action being
"isolate the incompatible bundles and continue", not "hold the core upgrade".

For a **plugin** transaction, after Verify and Postcheck the user-only apply action is:

```powershell
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm -Postcheck
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Commit
```

The switch does not stop the host for you. A running DSH keeps files open, so stop the
correct host first; use `Restore-AutoUpgrade.ps1` for recovery and
`Invoke-AutoUpgradeRevert.ps1` to create an independent reverse transaction after
Commit.

## How it is put together

| Layer | Responsibility |
|---|---|
| **bundle** | one `insert` row, skill registration and executor deployment; removable like any plugin |
| **skill** | judging: compatibility, safety, overlap, local forks; a separate user-only apply gate |
| **scripts** | deterministic scan, snapshot, gates, promote, rollback and evidence |

The registrar imports nothing from `@deepseek-ai/*`; it reaches the skills registry
through `inject: ["skills"]`. A helper must not become the package the version gate
rejects on upgrade day.

## Gates and safety

- The config gate reads the **full** stdout stream, requires a non-empty top-level YAML
  sequence, and fails closed if the capture budget is exceeded. A bounded diagnostic tail
  is never used as the gate input.
- Managed child processes are created suspended, assigned to the Job Object, and only
  then resumed; descendants cannot escape between `CreateProcess` and assignment.
- Candidate and live must be on the same volume. Base/candidate/quarantine ownership is
  re-proven immediately before each rename; compensation restores only a proven base.
- Commit requires a passed attestation bound to the current transaction, live identity,
  suite and file hashes. A degraded activation must write `committed-degraded` and a
  consistent failed-bundle set.
- Postcheck boots the live host, requires a `pluginInventory/list` answer, and records
  `tool-ab-v2` suite tool evidence; boot-only evidence cannot authorize an upgrade.
- The supervisor lease cannot authorize a second worker while the owner process is alive;
  a stale fencing token is rejected before any adapter side effect.
- Desktop prepare and resume share one preparation schema and backup hash. A live patch
  identity that was not explicitly approved fails with `LIVE_IDENTITY_DRIFT` before any
  mutation.
- Scan changes nothing outside `$DSH_HOME/auto-upgrade/` and its entry file. Evidence
  retention is bounded and never deletes active or corrupt transaction material.
- No UI, ever: configuration is done through the agent session.

## Known limits

- A plugin update handles one plugin at a time; a core update uses the same transaction
  pipeline.
- Core promotion accepts only a proven global-npm `packageRoot`. Portable-runtime and
  Desktop installation shapes fail closed until their closure can be verified.
- Postcheck is bounded host health plus tool A/B; it does not prove full functionality or
  Desktop health. Reports include physical/health/total timings but do not hard-guarantee
  the 10-second AC target after bounded cleanup.
- Revert depends on the old transaction's quarantine and an unchanged live identity; it
  does not replay snapshots.
- M4 self-update and automation are contract-only until wired into the production switch
  path. No real scheduler task is created without explicit user Confirm.
- The Desktop app update is always a user-clicked Electron action. N9 validated prepare,
  resume and fake-adapter contracts, not a real end-to-end Desktop transaction.
- Windows only. Candidate builds need `pnpm` and network unless the store is warm.
- Not published to npm: install from a tarball.

## Development

```powershell
node --test "test/*.test.mjs"
pwsh -File test/ps/Run-All.ps1
```

`Run-All.ps1` runs each PowerShell test in isolation with a timeout, separate stdout/stderr
captures and process-tree cleanup. Real Electron, real scheduler and production profile
switches are opt-in only.

Process, verification and release rules are in
[docs/COLLABORATION.md](docs/COLLABORATION.md). Product requirements and design live in
[docs/REQUIREMENTS.html](docs/REQUIREMENTS.html),
[docs/DEVELOPMENT-PLAN.md](docs/DEVELOPMENT-PLAN.md) and
[docs/TECHNICAL-DESIGN.md](docs/TECHNICAL-DESIGN.md).

## License and acknowledgements

MIT. The transaction vocabulary (staged / quarantined / promoted / rolled back) follows
[@linxin666/dsh-doctor](https://github.com/zhu1090093659/dsh-web) (BSD-3-Clause),
re-implemented in PowerShell. The skill-registrar shape follows the official
`@deepseek-ai/dsh-skill-badge` (MIT). `dsh-plugin-guide`, `dsh-plugin-check` and
`awesome-dsh-plugin-feed` informed the judging knowledge, registry check and update feed.

