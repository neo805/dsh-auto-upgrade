## After verification

A transaction at `verified` is promoted by one command:

```
pwsh -NoProfile -File "$env:DSH_HOME/auto-upgrade/scripts/Start-AutoUpgradeSelfPromote.ps1" `
  -DshHome "$env:DSH_HOME" -TxnId <txnId> -Profile web -Port 3080 -Wait
```

It refuses (exit 3) when the listener on the port is not this profile's DSH Web host, then runs the
stop / switch-postcheck / commit / restart chain in a hidden-console worker. Do not write your own
promote script and do not taskkill by port PID.
# Tool A/B matrix (tool-ab-v2): the official path

A plugin upgrade cannot become `verified` until a tool-level A/B matrix exists. The matrix is
not a formality: Commit re-reads it and refuses a transaction whose report lacks a v2 matrix.
Historically nothing produced the plan, so every plugin upgrade stopped at `rehearsed` with a
report that named no next step. This reference is the missing path.

## What the gate actually requires

Scene A binds the live **install graph** (`install-graph-v1`: declared dependencies plus the
installed version of each, plus `dsh.profile.bundles`), not the profile's byte content. Runtime
state that the host rewrites on every request (`settings.yaml`, `.effort-router/state.json`,
`cordis.yml`) therefore does not invalidate a plan between steps.

`Invoke-AutoUpgradeVerify.ps1 -ToolProbePath <report>` binds the matrix to the transaction:

| Field | Must equal |
|---|---|
| `sceneA.candidateHash` | content fingerprint of the live profile **now** |
| `sceneB.candidateHash` | content fingerprint of the frozen candidate bytes |
| `probes[*]` | the same ids/tools/arguments that the plan declared |

The candidate fingerprint only exists after a first verify has produced the shadow candidate.
That is why the official path is a three-step chain over one candidate, not one command:

1. **Verify once** (no matrix) — the candidate is built, gated and frozen at `rehearsed`.
2. **Build the plan** from that transaction record, run the two hosts, get the report.
3. **Verify again with `-SkipInstall`** against the same candidate bytes and the matrix —
   the new transaction binds the report and reaches `verified`.

`-SkipInstall -CandidatePath` copies the candidate into a fresh transaction, so its extracted
fingerprint still equals the frozen one. If the bytes moved, both verify and the plan generator
refuse with an explicit message instead of binding stale evidence.

## Step 1 — rehearse the candidate

```powershell
pwsh -File "$env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1" `
  -DshHome $env:DSH_HOME -Profile web -TargetType Plugin `
  -Plugin dsh-excel-chat -Spec 0.45.0
```

Read `txnId` and `candidate.path` from the JSON result. `verificationLevel` is `rehearsed`;
`nextActions` now names the rest of this chain.

## Step 2 — author probes, build the plan

Probes are **operator-authored on purpose**: the request must exercise a read-only tool path
with a real fixture. Nothing can invent a meaningful tool call from a package name.

```json
[
  {
    "id": "excel-profile",
    "tool": "excel_profile",
    "request": { "operation": "profile", "path": "<fixture.xlsx>" }
  }
]
```

Rules:

- every probe carries `id`, `tool`, `request`; ids are unique;
- the tool must exist in **both** hosts, otherwise the matrix records a vetoed probe instead of
  evidence;
- the request must be **read-only**. The probe host executes the tool for real; a write would
  touch the live profile's files.

```powershell
pwsh -File "$env:DSH_HOME/auto-upgrade/scripts/New-AutoUpgradeToolProbePlan.ps1" `
  -DshHome $env:DSH_HOME -TxnId <txnId> -ProbesPath probes.json -OutPath plan.json
```

The generator computes both scenes from the record — scene A is the live profile with the live
home, scene B is `shadow/<txn>/home` with the shadow profile — so the hashes can never be
hand-typed. `-Check -PlanPath plan.json` validates a plan without writing anything (exit 3 when
it is stale or points at another profile).

## Step 3 — run the two hosts

```powershell
pwsh -File "$env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeHostToolProbe.ps1" `
  -PlanPath plan.json -OutPath tool-ab.json
```

This boots two isolated port-0 hosts (live profile, then candidate), runs the same probes in
both, and kills them. It does not stop the running Web host and does not modify the live
profile. A vetoed probe makes the report unusable as evidence (`-FailOnVeto` exits 2).

## Step 4 — bind the matrix and reach `verified`

```powershell
pwsh -File "$env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeVerify.ps1" `
  -DshHome $env:DSH_HOME -Profile web -TargetType Plugin `
  -Plugin dsh-excel-chat -Spec 0.45.0 `
  -SkipInstall -CandidatePath "<candidate.path from step 1>" `
  -ToolProbePath tool-ab.json
```

The result is `verificationLevel=verified`, `readyToPromote=true`. Step 4 aborts the rehearsed
transaction from step 1 automatically, because it is the same frozen candidate; you do not need
to copy the shadow tree or run `Restore` by hand. If anything differs (spec, plugin, bytes), the
old record is left untouched and the lifecycle guard still refuses the second Verify.

## Promotion still needs the host stopped

`Switch`/promote renames the live profile tree. A host that holds those files open keeps them
open; the rename cannot be completed from inside that host. So:

- the promote step must run from a terminal that is not the host serving your session, and it
  stops that host (your session ends);
- ask the user before stopping the host, then restart it with
  `scripts/Start-AutoUpgradeWebHost.ps1 -DshHome $env:DSH_HOME -Profile web`: it launches the host
  with `DETACHED_PROCESS | CREATE_NO_WINDOW` and no inherited console, so closing a terminal cannot
  kill the host (the old `cmd.exe /c` restart did exactly that);
- `nextActions` includes `stop-host-before-promote` only when a host is detected on the profile;
- the candidate transaction stays on disk either way, so promotion can happen later in a quiet
  window without redoing steps 1–4.

## Core targets have no matrix

Only plugin targets have a host tool surface. A core transaction is evidenced by its dump gate and
a real boot of the candidate core (plus the isolation overlay when a bundle refuses the new core), so
`Invoke-AutoUpgradeVerify.ps1 -TargetType Core` needs no `-ToolProbePath`, and `New-AutoUpgradeToolProbePlan`
refuses a core record with “core transaction has no tool A/B matrix”. If a report says `CORE_EVIDENCE_IS_BOOT`,
that is the whole story — do not go looking for a plan.

## The probes file

`New-AutoUpgradeToolProbePlan.ps1` fills the scenes from the record but never invents what to
call: the probe list is the operator's statement of "the behaviour that must not regress". It
must be read-only and it is sent to **both** scenes unchanged, so avoid absolute paths that only
exist in one home.

```json
{
  "schemaVersion": 1,
  "probes": [
    { "id": "read-manifest", "tool": "read", "request": { "file_path": "package.json" } }
  ]
}
```

Each probe needs a unique `id`, a non-empty `tool`, and a `request` (arguments) object. A bare
JSON array of probes is accepted too, but the wrapped form above is the documented shape. Pick a
tool that the target profile actually ships — a missing tool shows up as a transport failure on
both scenes, which is a broken probe, not an incompatible candidate.

## Existing ATTENTION entries do not block a new transaction

A stale `ATTENTION` line in the scan report means an *older* transaction failed to close
cleanly (`close-failed-unverified`), or more than one transaction is still non-terminal. It is a
housekeeping item, not a gate: verify and promote never consult it. Two rules keep it from
piling up:

- the chain above leaves the first transaction at `rehearsed`; once the second transaction is
  `verified`, close the first one with `pwsh -File "$env:DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1" -TxnId <old> -DryRun`
  and then without `-DryRun`. A never-promoted candidate is aborted and discarded; live is not touched;
- a `close-failed-unverified` entry is cleared the same way, or by reading its journal — it never
  means "the upgrade is blocked".

