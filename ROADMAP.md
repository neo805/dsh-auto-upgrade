# ROADMAP / 已知残留

This file records accepted residue and deferred work. An item stays here until it is fixed
or explicitly retired; it must not be silently dropped from a release report.

## Deferred product work

- **Tool-level A/B probe matrix (M1, outstanding; implementation paused).** Producer decision
  (2026-10-25): tool-level A/B belongs to **M1**, as the requirements state; M2 is the body
  single-end route, not A/B. `0.1.x` verifies a candidate with shape checks,
  `--dump-default-config`, an isolated boot and evidence finalisation, but does not yet compare
  tool/slot/config behaviour against the live profile. Implementation is intentionally paused
  in rc.6. Until it lands, reports must say “dump+boot”, not “A/B passed”.
- **Dual-end orchestration (M3).** Web is the tested end. Desktop receives the bundle, but no
  real Desktop transaction is claimed until the producer runs one.
- **Self-update chain and duty session (M4).** N→N+1 handshake, scheduled session and
  automation bootstrap remain planned.
- **Install-new / natural-language configuration (M5).** Not implemented.

## Accepted technical residue

- **Early child processes can escape the job object.** The launcher is assigned to a Windows
  Job Object after `Process.Start()`, so a child spawned in that short window is not covered.
  The current regression proves cleanup after assignment; a suspended-process assignment is
  deferred because it requires a native process-creation path.
- **Gate output files grow until the child exits.** stdout/stderr are drained into temp files
  with bounded reads but no bounded writer. A hostile or runaway child can consume disk during
  the timeout window. A ring/truncated writer is deferred until the process-capture layer is
  redesigned.
- **Boot deadlines are wall-clock budgets.** Millisecond deadline/reporting uses `Get-Date`
  and the HTTP probe rounds up to whole seconds; sub-second budgets are best-effort. Switching
  to `Stopwatch` plus a millisecond cancellation token is deferred.
- **Postcheck is boot-level health.** `boot-web-v1` proves a temporary live-profile CLI Web
  host starts and answers; it does not prove the normal host restarted, tool-level function,
  A/B equivalence or Desktop/Electron health.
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
- **Snapshot hash/copy is not atomic against a concurrently running host.** The manifest is
  built from live bytes before small files are copied. Snapshots are evidence, not an automatic
  restore source; rework this before snapshot replay is introduced.
- **Online scan semantics remain unresolved.** A failed registry lookup can still look like
  "no update", plugin comparison uses `latest` only, and dump-gate/decision/pending branches
  are not one decision matrix. Offline remains the default; fix before scheduled online
  automation.
- **Candidate completeness is allowlist-based.** Verify copies the shared manifest list,
  not every possible profile file. Unknown live-only files are neither copied nor rejected
  as a class; a profile outside the supported layout still needs an explicit inventory check.
- **Legacy rc.4/rc.5 transactions have no ownership fingerprints.** They are never used for
  automatic live-touching Confirm/Commit/Rollback. An in-flight or failed rc.4/rc.5 transaction
  should be finished or restored before installing rc.6; otherwise named Restore reports
  explicit manual recovery.
- **Host descriptor is not unified.** Postcheck attestations now record the actual gate
  executable and resolved host version, but candidate installs still resolve node/pnpm
  separately. A custom `-DshCommand` or unusual portable layout can mix installations; a
  single installation descriptor across scan, install, gate and postcheck remains deferred.
- **Local dependency closure is incomplete.** The candidate copies a shared allow-list of
  profile manifests but does not chase relative `file:`/workspace source trees. Unsupported
  layouts fail visibly; they are not silently rewritten.
- **Online scan remains sequential.** Each unique npm package can consume its 8 s request
  timeout; there is no overall online budget or bounded concurrency. Offline is the default.
- **Journal append is O(file size).** `Add-JournalEntry` reads the file to derive `seq`.
  Current journals are small; a tail-read/cache is deferred until measurements justify it.
- **Snapshot restores are not automated.** Snapshots are hash manifests plus small-file
  copies. Rollback relies on directory renames/quarantine, not snapshot replay.
- **Windows only.** Path/volume and process-tree handling are implemented and tested on
  Windows + PowerShell 7.

## Compatibility

- `engines.dsh`: `>=0.2.0-rc.1 <0.3.0-0`.
- Transaction schema: v5 (v4 identity fields plus `kind`, `revertOf`, `revertSource`,
  `attestations[]`). v4 records remain readable: missing `kind` means upgrade and no
  attestations means Postcheck `notRun`; a v4 promoted record can attach new health evidence,
  but no record may bypass the Commit gate.
- Candidate verification report schema: v3 (pending → final publication bound to
  txnId/profile; revert reports add `mode=revert` / `sourceTxnId`).
- No runtime npm dependencies and no `@deepseek-ai/*` import in the registrar.
