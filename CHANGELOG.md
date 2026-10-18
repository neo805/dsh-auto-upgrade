# Changelog

All notable changes to this project are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/); versioning follows
`X.X.X-rc.X` with the rules in [COLLABORATION.md](COLLABORATION.md).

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
- Tests: 9 node assertions (registrar + package invariants) and 73 PowerShell assertions
  (core + artifacts), both dependency-free.
- Documentation: requirements v0.2 (HTML), development plan, collaboration norms,
  bilingual README.

### Known limits

- Apply, promote, rollback and candidate verification are not implemented yet (M1).
- `-Online` lookups are opt-in and only cover npm dist-tags.
- Skill visibility requires one host restart after install.
