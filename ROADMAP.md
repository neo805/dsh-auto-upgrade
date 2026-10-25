# ROADMAP / 已知残留

This file records accepted residue and deferred work. An item stays here until it is fixed
or explicitly retired; it must not be silently dropped from a release report.

## Deferred product work

- **Tool-level A/B probe matrix (M2).** `0.1.x` verifies a candidate with shape checks,
  `--dump-default-config`, an isolated boot and evidence finalisation. It does not yet compare
  tool/slot/config behaviour against the live profile. Reports must say “dump+boot”, not
  “A/B passed”.
- **Dual-end orchestration (M3).** Web is the tested end. Desktop receives the bundle, but no
  real Desktop transaction is claimed until the producer runs one.
- **Self-update chain and duty session (M4).** N→N+1 handshake, scheduled session and
  automation bootstrap remain planned.
- **Install-new / natural-language configuration (M5).** Not implemented.

## Accepted technical residue

- **Host descriptor is not unified.** Host version reads the resolved package on disk; gates
  execute the selected `dsh` command; candidate installs resolve node/pnpm separately. A
  custom `-DshCommand` or unusual portable layout can therefore mix installations. The report
  shows the resolved host version but does not yet fingerprint the exact gate executable.
- **Local dependency closure is incomplete.** The candidate copies a shared allow-list of
  profile manifests but does not chase relative `file:`/workspace source trees. Unsupported
  layouts fail visibly; they are not silently rewritten.
- **Online scan remains sequential.** Each unique npm package can consume its 8 s request
  timeout; there is no overall online budget or bounded concurrency. Offline is the default.
- **Journal append is O(file size).** `Add-JournalEntry` reads the file to derive `seq`.
  Current journals are small; a tail-read/cache is deferred until measurements justify it.
- **Boot stdout is re-read per poll.** The gate polls the redirected file every 250 ms and
  keeps a bounded tail. Long boot logs could make this quadratic; not a measured bottleneck.
- **Snapshot restores are not automated.** Snapshots are hash manifests plus small-file
  copies. Rollback relies on directory renames/quarantine, not snapshot replay.
- **Windows only.** Path/volume and process-tree handling are implemented and tested on
  Windows + PowerShell 7.

## Compatibility

- `engines.dsh`: `>=0.2.0-rc.1 <0.3.0-0`.
- No runtime npm dependencies and no `@deepseek-ai/*` import in the registrar.
