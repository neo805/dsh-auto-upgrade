/**
 * dsh-auto-upgrade — bundled skill provider.
 *
 * Shape mirrors the official `@deepseek-ai/dsh-skill-badge` provider, with two
 * deliberate differences:
 *
 * 1. It imports nothing from `@deepseek-ai/*`. The badge bundle pins
 *    `peerDependencies: { "@deepseek-ai/dsh-skill": "<exact dsh version>" }` to get
 *    `BUNDLED_SKILL_RANK`; that is precisely how a helper plugin gets rejected by the
 *    version gate on upgrade day. The rank is a documented number (600), so we inline
 *    it and keep zero imports — there is no peer range for the gate to reject.
 *
 * 2. It exposes two skills instead of one: the judging runbook (model + user
 *    invocable) and the apply gate (user only). Destructive production changes must
 *    not be reachable by the model on its own.
 *
 * The skill bodies live at `skills/<name>/SKILL.md` and are read at `get()` time, so
 * editing them does not require touching this file.
 */
import { createHash } from "node:crypto";
import {
  cpSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const PROVIDER_NAME = "auto-upgrade";

// dsh-skill-filesystem README §rank: a `bundledSkillDir` root scans at rank 600.
// Inlined on purpose — see the module header.
const BUNDLED_SKILL_RANK = 600;

const SKILLS = [
  {
    dir: "dsh-auto-upgrade",
    modelInvocable: true,
    description:
      "Use when checking whether DeepSeek Harness (DSH) itself or any installed DSH plugin has an update, and when deciding whether an update is safe to apply. Runs a read-only scan over the installed profiles, classifies every dependency by source (npm / git / local tgz / vendor fork), compares its declared engine and peer ranges against the running DSH, and produces a report with per-target decisions, evidence, snapshot and rollback locations, and the items that still need a human call. It never changes a profile: every apply, promote or rollback goes through the separate user-only skill dsh-auto-upgrade-apply.",
  },
  {
    dir: "dsh-auto-upgrade-apply",
    modelInvocable: false,
    description:
      "User-invoked only. Executes an already-staged dsh-auto-upgrade transaction against a live profile: promote the candidate by rename, run the post-check, or roll the previous state back by reverse rename. Deliberately not model-invocable — a model must never reach a destructive production switch on its own.",
  },
].map((skill) => {
  const base = new URL(`../skills/${skill.dir}/`, import.meta.url);
  const resourceBase = { kind: "directory", path: fileURLToPath(base) };
  return {
    candidate: {
      name: skill.dir,
      description: skill.description,
      invocation: { modelInvocable: skill.modelInvocable, userInvocable: true },
      provider: PROVIDER_NAME,
      source: "bundled",
      resourceBase,
      rank: BUNDLED_SKILL_RANK,
      locator: new URL("SKILL.md", base),
    },
  };
});

// Deployment readiness is process state, not a second source of truth about the tree:
// deployScripts() sets it from the same hashes it just verified, and provider.get() only
// reports it. A failed deployment must remain visible to the model without blocking mount.
let executorState = {
  ready: false,
  published: false,
  path: null,
  sourceHash: null,
  targetHash: null,
  error: "executor deployment has not run in this process",
  cleanupError: null,
};

const EXECUTOR_WARNING = [
  "",
  "> **EXECUTOR_NOT_READY**",
  "> The deployed executors under `$DSH_HOME/auto-upgrade/scripts/` are not verified as",
  "> this bundle's current source. Do not run them as if they were current. Treat the site",
  "> as **model-required**: inspect `auto-upgrade/journal.jsonl`, the transaction record and",
  "> the on-disk scripts first, then repair or reinstall before any standard action.",
  "",
].join("\n");

const provider = {
  name: PROVIDER_NAME,
  list: () => Promise.resolve(SKILLS.map(({ candidate }) => candidate)),
  async get(candidate) {
    const wanted = candidate?.name;
    const found = SKILLS.find(({ candidate: c }) => c.name === wanted);
    if (!found) {
      throw new Error(`auto-upgrade: unknown skill candidate '${wanted ?? "<missing>"}'`);
    }
    const body = await readFile(found.candidate.locator, "utf8");
    return {
      ...found.candidate,
      content: executorState.ready ? body : body + EXECUTOR_WARNING,
    };
  },
};

/** Cordis plugin name. */
const name = "auto-upgrade";
/** Only the skills registry is required; nothing else is touched. */
const inject = ["skills"];

const SCRIPT_SOURCE = fileURLToPath(new URL("../scripts/", import.meta.url));
const REQUIRED_SCRIPT_FILES = [
  "Invoke-AutoUpgradeScan.ps1",
  "Invoke-AutoUpgradeVerify.ps1",
  "Invoke-AutoUpgradeSwitch.ps1",
  "Invoke-AutoUpgradeRevert.ps1",
  "Invoke-AutoUpgradeSupervisor.ps1",
  "Invoke-AutoUpgradeToolProbe.ps1",
  "Invoke-AutoUpgradeHostToolProbe.ps1",
  "Invoke-AutoUpgradeDesktopRehearse.ps1",
  "Invoke-AutoUpgradeDesktopPrepare.ps1",
  "Invoke-AutoUpgradeDesktopResume.ps1",
  "Invoke-AutoUpgradeContract.ps1",
  "Invoke-AutoUpgradeAutomation.ps1",
  "Invoke-AutoUpgradeInstallNew.ps1",
  "Restore-AutoUpgrade.ps1",
  "lib/AutoUpgrade.Core.psm1",
  "lib/AutoUpgrade.DependencyDrift.psm1",
  "lib/AutoUpgrade.Artifacts.psm1",
  "lib/AutoUpgrade.Gates.psm1",
  "lib/AutoUpgrade.Transaction.psm1",
  "lib/AutoUpgrade.Evidence.psm1",
  "lib/AutoUpgrade.Health.psm1",
  "lib/AutoUpgrade.Readiness.psm1",
  "lib/AutoUpgrade.Sandbox.psm1",
  "lib/AutoUpgrade.HostProbe.psm1",
  "lib/AutoUpgrade.HostToolProbe.psm1",
  "lib/AutoUpgrade.Isolation.psm1",
  "lib/AutoUpgrade.LiveActivation.psm1",
  "lib/AutoUpgrade.LoaderResolution.psm1",
  "lib/AutoUpgrade.Policy.psm1",
  "lib/AutoUpgrade.Registry.psm1",
  "lib/AutoUpgrade.SelfUpdate.psm1",
  "lib/AutoUpgrade.Automation.psm1",
  "lib/AutoUpgrade.InstallNew.psm1",
  "lib/AutoUpgrade.ProfileActivation.psm1",
  "lib/AutoUpgrade.Supervisor.psm1",
  "lib/AutoUpgrade.ToolProbe.psm1",
  "lib/AutoUpgrade.WebHostAdapter.psm1",
];
const PLUGIN_VERSION = JSON.parse(readFileSync(fileURLToPath(new URL("../package.json", import.meta.url)), "utf8")).version;

function collectFileTree(root) {
  const files = new Map();
  if (!existsSync(root)) return files;
  const visit = (dir) => {
    const entries = readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
    for (const entry of entries) {
      const full = join(dir, entry.name);
      const relativeName = relative(root, full).replaceAll("\\", "/");
      // A junction or symlink is not a copyable executor file. Inspecting or copying
      // through it would either hide an incomplete tree or write outside the target.
      if (entry.isSymbolicLink() || lstatSync(full).isSymbolicLink()) {
        throw new Error(`executor tree contains a reparse point: ${relativeName}`);
      }
      if (entry.isDirectory()) {
        visit(full);
      } else if (entry.isFile()) {
        files.set(relativeName, createHash("sha256").update(readFileSync(full)).digest("hex"));
      } else {
        throw new Error(`executor tree contains an unsupported entry: ${relativeName}`);
      }
    }
  };
  visit(root);
  return files;
}

function hashFileMap(files) {
  const hash = createHash("sha256");
  for (const name of [...files.keys()].sort()) {
    hash.update(name);
    hash.update("\0");
    hash.update(files.get(name));
    hash.update("\0");
  }
  return hash.digest("hex");
}

function sameFileTree(left, right) {
  if (left.size !== right.size) return false;
  for (const [name, digest] of left) {
    if (right.get(name) !== digest) return false;
  }
  return true;
}

function resolveDshHome() {
  const fromEnv = process.env.DSH_HOME;
  return fromEnv && fromEnv.trim() !== "" ? fromEnv : join(homedir(), ".dsh");
}

/**
 * Copy the executor scripts to `$DSH_HOME/auto-upgrade/scripts/`.
 *
 * The skills tell the agent to run that path, and the executors must live outside the
 * package so a self-upgrade of the bundle cannot delete the thing doing the upgrading.
 * Best-effort by design: a read-only home must not stop the plugin from mounting.
 *
 * Readiness is explicit rather than inferred from a throw: callers get ready/published/
 * sourceHash/targetHash/error, and provider.get() turns a non-ready state into guidance.
 * The old tree and stamp are preserved on every failure path.
 */
function deployScripts() {
  const home = resolveDshHome();
  const target = join(home, "auto-upgrade", "scripts");
  const stamp = join(home, "auto-upgrade", ".scripts-version");
  let sourceHash = null;
  const fail = (error, failedSourceHash = sourceHash) => {
    executorState = {
      ready: false,
      published: false,
      path: target,
      sourceHash: failedSourceHash,
      targetHash: null,
      error: String(error?.message ?? error),
      cleanupError: null,
    };
    return { ...executorState };
  };
  try {
    const sourceFiles = collectFileTree(SCRIPT_SOURCE);
    if (sourceFiles.size === 0) {
      return fail(new Error("executor source tree is missing or empty"));
    }
    sourceHash = hashFileMap(sourceFiles);
    const missing = REQUIRED_SCRIPT_FILES.filter((name) => !sourceFiles.has(name));
    if (missing.length > 0) {
      return fail(new Error(`executor source tree is incomplete: ${missing.join(", ")}`), sourceHash);
    }
    const deploymentStamp = `${PLUGIN_VERSION} ${sourceHash}`;
    const stampMatches = existsSync(stamp) && readFileSync(stamp, "utf8").trim() === deploymentStamp;
    const targetFiles = collectFileTree(target);
    const targetMatches = sameFileTree(sourceFiles, targetFiles);

    const ready = (published, cleanupError = null) => {
      executorState = {
        ready: true,
        published,
        path: target,
        sourceHash,
        targetHash: sourceHash,
        error: null,
        cleanupError,
      };
      return { ...executorState };
    };

    const unique = `${process.pid}-${Date.now()}`;
    const stampStaging = `${stamp}.staging-${unique}`;
    const publishStamp = () => {
      try {
        writeFileSync(stampStaging, deploymentStamp + "\n", "utf8");
        renameSync(stampStaging, stamp);
      } finally {
        if (existsSync(stampStaging)) rmSync(stampStaging, { force: true });
      }
    };

    if (stampMatches && targetMatches) return ready(false);
    if (targetMatches) {
      publishStamp();
      return ready(false);
    }

    const staging = `${target}.staging-${unique}`;
    const backup = `${target}.previous-${unique}`;
    mkdirSync(staging, { recursive: true });
    try {
      for (const name of sourceFiles.keys()) {
        const destination = join(staging, name);
        mkdirSync(dirname(destination), { recursive: true });
        cpSync(join(SCRIPT_SOURCE, name), destination);
      }
      if (!sameFileTree(sourceFiles, collectFileTree(staging))) {
        throw new Error("deployed staging tree does not match the source tree");
      }

      let movedPrevious = false;
      if (existsSync(target)) {
        renameSync(target, backup);
        movedPrevious = true;
      }
      try {
        renameSync(staging, target);
      } catch (error) {
        if (movedPrevious && !existsSync(target)) renameSync(backup, target);
        throw error;
      }
      try {
        // The previous tree and stamp remain the recovery point until the new stamp is
        // atomically visible. A stamp failure must not leave a new tree paired with old
        // metadata (or delete the only known-good tree).
        publishStamp();
      } catch (error) {
        let rollbackError = null;
        try {
          if (existsSync(target)) renameSync(target, staging);
          if (movedPrevious && !existsSync(target)) renameSync(backup, target);
        } catch (rollbackFailure) {
          rollbackError = rollbackFailure;
        }
        if (rollbackError) {
          throw new Error(`stamp publication failed: ${error.message}; executor rollback also failed: ${rollbackError.message}`);
        }
        throw error;
      }
      // Tree and stamp are now the published, verified executor. Deleting the previous
      // recovery tree is housekeeping: a failure there must not relabel the published tree
      // as NOT_READY or pair a ready executor with stale warning guidance.
      let cleanupError = null;
      if (movedPrevious) {
        try {
          rmSync(backup, { recursive: true, force: true });
        } catch (error) {
          cleanupError = String(error?.message ?? error);
        }
      }
      return ready(true, cleanupError);
    } finally {
      if (existsSync(staging)) rmSync(staging, { recursive: true, force: true });
    }
  } catch (error) {
    return fail(error, sourceHash);
  }
}

/** Register the bundled provider on `ctx.skills` and deploy the executors. */
function apply(ctx) {
  ctx.skills.registerProvider(() => provider);
  deployScripts();
}

export { apply, inject, name, provider, PROVIDER_NAME, BUNDLED_SKILL_RANK, SKILLS, deployScripts };

