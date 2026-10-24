# dsh-auto-upgrade

English | [中文](README.zh.md)

**Version:** `0.1.1-rc.2` · [Changelog](CHANGELOG.md) · [Requirements](docs/REQUIREMENTS.html) · [Plan](docs/DEVELOPMENT-PLAN.md)

Scan, judge and stage upgrades for **DeepSeek Harness** and its plugins, then switch
with two renames and a rollback that does not need the network. A bundle loads it, a
skill judges, scripts execute.

> **M0 (read-only scan) is accepted and shipped.** M1 adds candidate verification and a
> reversible switch. Scanning never installs or switches anything; the switch only runs
> when a human asks for it.
>
> **First real upgrades on Web (2026-10-24):** `clearai-dsh` 0.5.5 → 0.5.6 and
> `@changfenhuang/dsh-genui` 0.13.0 → 0.14.0, one at a time, each verify → switch →
> commit with the host restarted and healthy in between. That run found and fixed the
> two candidate-build defects listed in the changelog.

## Why

Upgrading DSH is not a button, it is a judgment call. A single 0.2.0 → 0.2.1 hop once
rejected 10 of 23 bundles at the version gate, and the four hardest cases had nothing in
common: a vanished export, a removed service, a false gate alarm inside an isolate
realm, and a dangerous default that only showed up at runtime. None of that is
expressible as if/else, and the decision table goes stale every release.

So the split is deliberate:

| Layer | What it does | Why there |
|---|---|---|
| **Bundle** | one `insert` row | it ships, enables and disables like any plugin, and can be removed completely |
| **Skill** | judging: compatibility, safety, overlap, local forks, A/B | knowledge that must be rewritten every release |
| **Scripts** | scan, snapshot, gate, promote, roll back | deterministic, offline, zero tokens |

## Invariants

- **Zero `@deepseek-ai/*` imports.** The registrar uses `ctx.skills.registerProvider`
  and a literal rank of 600. There is no peer range for the version gate to reject.
- **No UI, ever.** Everything is configured by asking the agent in a session.
- **No git dependency.** Git is optional: without it, `git`-sourced plugins degrade to
  `git-unavailable` and the scan still succeeds. Fork declarations are plain Markdown.
- **No production change in a scan.** The only writes are under
  `$DSH_HOME/auto-upgrade/` plus one entry file.
- **Executors live outside the package.** On mount, the registrar copies `scripts/` to
  `$DSH_HOME/auto-upgrade/scripts/` (version-stamped, best-effort), so the skills always
  have a stable path and a self-upgrade cannot delete the thing doing the upgrading.

## Install

```powershell
dsh plugin --profile web add <path-to>/dsh-auto-upgrade-0.1.1-rc.2.tgz
```

Then restart the host once so the bundle mounts. The two skills appear in the skill
catalog as `dsh-auto-upgrade` (model + user) and `dsh-auto-upgrade-apply` (user only,
`modelInvocable: false` — a model must never reach a production switch on its own).

## Run a scan

```powershell
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeScan.ps1 -Profiles web
```

Outputs one JSON line, plus:

- `$DSH_HOME/auto-upgrade/reports/<ts>-scan.{md,json}`
- `$DSH_HOME/auto-upgrade/baseline/<profile>-<ts>.json`
- `$DSH_HOME/auto-upgrade/snapshots/<profile>.<ts>-<hash>/`
- `$DSH_HOME/AUTO-UPGRADE-START-HERE.md` — the four answers you need when a workflow
  is interrupted: what phase, whether production was touched, one recovery command,
  where the evidence is.

Flags: `-Online` (opt-in npm dist-tag lookups; default off, the scan stays offline),
`-NoSnapshot`, `-DshHome <path>`, `-OutputPath <file>`.

## Stage, switch, roll back

```powershell
# 1) build a candidate in an isolated home and gate it (production untouched)
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeVerify.ps1 -Profile web `
  -Plugin dsh-lit-search -Spec 0.1.4

# 2) preview, then promote when the host is stopped
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm

# 3) keep it, or go back
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Commit
pwsh -File $DSH_HOME\auto-upgrade\scripts\Restore-AutoUpgrade.ps1 -TxnId <id>
```

The switch is `rename(live → quarantine)` then `rename(candidate → live)`, preceded by
a durable recovery-intent record. Failure compensates; nothing is deleted, so a
half-finished promotion always leaves evidence under `quarantine/<txnId>/`.

## What the gates actually check

- `dsh --profile <p> --dump-default-config` — bundle layer only, so a broken user
  layer cannot block it. Exit code plus `patch: entry … not found` warnings.
- Every `engines.dsh` and every `@deepseek-ai/dsh-*` peer, resolved against the version
  the host actually ships. A peer that is not on disk is reported as *not resolvable*
  (client-side packages are bundled into the web client, so absence is not proof of
  removal) — it does not become a false failure.
- A missing declaration is `unknown`, not a defect: it is recorded, not queued.

## Tests

```powershell
node --test "test/*.test.mjs"     # registrar contract, bundle/package invariants
pwsh -File test/ps/Run-All.ps1    # core, artifacts, gates, transaction, rehearsal
```

Tests: 9 node tests (registrar contract, bundle/package invariants) and 136 PowerShell
assertions (canonical JSON, semver, journal, lock, snapshots, gates, transactions, and
an end-to-end verify → switch → restore rehearsal), both dependency-free.

## Layout

```
lib/index.js            ~60-line skill registrar (no imports beyond node:)
skills/                 judging runbook + human-only apply gate + references
scripts/                scan, verify, switch, restore + core/gates/transaction modules
forks/                  local-modification declarations (git-tracked, no tooling required)
docs/                   requirements, development plan, collaboration norms
```

## License

MIT.
