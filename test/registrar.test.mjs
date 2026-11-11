import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile, cp, mkdir, chmod, symlink, lstat } from "node:fs/promises";
import { existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import * as mod from "../lib/index.js";

const pkgRoot = fileURLToPath(new URL("..", import.meta.url));

function findModuleSpecifiers(source) {
  return [...source.matchAll(/(?:\bfrom\s*|\bimport\s*\(\s*|\bimport\s*)["']([^"']+)["']/g)].map((m) => m[1]);
}

async function withTempDshHome(fn) {
  const tmp = await mkdtemp(join(tmpdir(), "au-deploy-"));
  const previous = process.env.DSH_HOME;
  process.env.DSH_HOME = tmp;
  try {
    return await fn(tmp);
  } finally {
    if (previous === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = previous;
    await rm(tmp, { recursive: true, force: true });
  }
}

test("plugin surface: name, inject, apply", () => {
  assert.equal(mod.name, "auto-upgrade");
  assert.deepEqual(mod.inject, ["skills"]);
  assert.equal(typeof mod.apply, "function");
});

test("apply registers exactly one provider without touching the real home", async () => {
  await withTempDshHome(async () => {
    let registered = 0;
    let factory;
    const ctx = {
      skills: {
        registerProvider(fn) {
          registered += 1;
          factory = fn;
        },
      },
    };
    mod.apply(ctx);
    assert.equal(registered, 1);
    assert.equal(typeof factory, "function");
    const provider = factory();
    assert.equal(provider.name, "auto-upgrade");
  });
});

test("provider lists two skills with the intended invocation flags", async () => {
  const provider = mod.provider;
  const list = await provider.list();
  assert.equal(list.length, 2);
  const byName = Object.fromEntries(list.map((c) => [c.name, c]));
  assert.deepEqual(Object.keys(byName).sort(), ["dsh-auto-upgrade", "dsh-auto-upgrade-apply"]);
  assert.equal(byName["dsh-auto-upgrade"].invocation.modelInvocable, true);
  assert.equal(byName["dsh-auto-upgrade-apply"].invocation.modelInvocable, false);
  for (const c of list) {
    assert.equal(c.invocation.userInvocable, true);
    assert.equal(c.provider, "auto-upgrade");
    assert.equal(c.source, "bundled");
    assert.equal(c.rank, 600);
    assert.equal(c.resourceBase.kind, "directory");
    assert.ok(existsSync(c.resourceBase.path), `resourceBase missing: ${c.resourceBase.path}`);
  }
});

test("get() returns the requested SKILL.md body", async () => {
  const provider = mod.provider;
  const [first] = await provider.list();
  const got = await provider.get({ name: first.name });
  assert.equal(got.name, first.name);
  assert.match(got.content, /^---/);
  assert.ok(got.content.length > 200, "skill body looks empty");
});

test("get() rejects an unknown candidate instead of returning another skill", async () => {
  await assert.rejects(
    () => mod.provider.get({ name: "not-a-real-skill" }),
    /unknown skill candidate 'not-a-real-skill'/,
  );
});

test("module specifier detector covers bare, named and dynamic imports", () => {
  const sample = [
    'import "@deepseek-ai/dsh-skill";',
    'import { x } from "some-package";',
    'export { y } from "another-package";',
    'const lazy = import("node:fs");',
  ].join("\n");
  const specifiers = findModuleSpecifiers(sample);
  assert.deepEqual(specifiers, [
    "@deepseek-ai/dsh-skill",
    "some-package",
    "another-package",
    "node:fs",
  ]);
});

test("registrar imports nothing from @deepseek-ai (version-gate immunity)", async () => {
  const source = await readFile(`${pkgRoot}/lib/index.js`, "utf8");
  // Comments are allowed to explain the trap; actual module specifiers are not.
  const specifiers = findModuleSpecifiers(source);
  assert.deepEqual(specifiers.filter((s) => s.startsWith("@deepseek-ai/")), []);
  assert.deepEqual(specifiers.filter((s) => !s.startsWith("node:")), [], "only node: builtins may be imported");
});

test("no runtime dependencies", async () => {
  const pkg = JSON.parse(await readFile(`${pkgRoot}/package.json`, "utf8"));
  assert.equal(pkg.dependencies ?? undefined, undefined);
  assert.equal(pkg.peerDependencies ?? undefined, undefined);
  assert.equal(pkg.engines.dsh, ">=0.2.0-rc.1 <0.3.0-0");
  assert.ok(pkg.files.includes("lib/"));
  assert.ok(pkg.files.includes("skills/"));
  assert.ok(pkg.files.includes("scripts/"));
});

test("apply deploys the executor scripts outside the package", async () => {
  await withTempDshHome(async (tmp) => {
    mod.apply({ skills: { registerProvider() {} } });
    assert.ok(existsSync(join(tmp, "auto-upgrade", "scripts", "Invoke-AutoUpgradeScan.ps1")));
    assert.ok(existsSync(join(tmp, "auto-upgrade", "scripts", "lib", "AutoUpgrade.Core.psm1")));
    const stamp = (await readFile(join(tmp, "auto-upgrade", ".scripts-version"), "utf8")).trim();
    const pkg = JSON.parse(await readFile(`${pkgRoot}/package.json`, "utf8"));
    assert.match(stamp, new RegExp(`^${pkg.version.replaceAll(".", "\\.")} [0-9a-f]{64}$`));
  });
});

test("same version but changed scripts are redeployed", async () => {
  await withTempDshHome(async (tmp) => {
    mod.apply({ skills: { registerProvider() {} } });
    const deployed = join(tmp, "auto-upgrade", "scripts", "Invoke-AutoUpgradeScan.ps1");
    await rm(deployed);
    const stampPath = join(tmp, "auto-upgrade", ".scripts-version");
    const pkg = JSON.parse(await readFile(`${pkgRoot}/package.json`, "utf8"));
    await writeFile(stampPath, `${pkg.version} stale\n`, "utf8");
    mod.apply({ skills: { registerProvider() {} } });
    assert.ok(existsSync(deployed), "missing deployed script must be restored");
    const stamp = (await readFile(stampPath, "utf8")).trim();
    assert.notEqual(stamp, `${pkg.version} stale`);
    assert.match(stamp, new RegExp(`^${pkg.version.replaceAll(".", "\\.")} [0-9a-f]{64}$`));
  });
});

test("a correct stamp never hides a missing, modified or stale executor tree", async () => {
  await withTempDshHome(async (tmp) => {
    mod.apply({ skills: { registerProvider() {} } });
    const target = join(tmp, "auto-upgrade", "scripts");
    const scan = join(target, "Invoke-AutoUpgradeScan.ps1");
    const sourceScan = await readFile(join(pkgRoot, "scripts", "Invoke-AutoUpgradeScan.ps1"), "utf8");

    await rm(scan);
    mod.apply({ skills: { registerProvider() {} } });
    assert.ok(existsSync(scan), "missing file must be restored even when the stamp matches");

    await writeFile(scan, "tampered executor\n", "utf8");
    mod.apply({ skills: { registerProvider() {} } });
    assert.equal(await readFile(scan, "utf8"), sourceScan, "modified file must be restored byte for byte");

    const retired = join(target, "Retired-Executor.ps1");
    const sourceRetired = join(pkgRoot, "scripts", "Retired-Executor.ps1");
    await writeFile(retired, "stale file that no longer exists in the source tree\n", "utf8");
    assert.equal(existsSync(sourceRetired), false);
    mod.apply({ skills: { registerProvider() {} } });
    assert.equal(existsSync(retired), false, "files absent from the source tree must not survive");
  });
});

test("deployment failure is best-effort and never blocks skill registration", async () => {
  await withTempDshHome(async (tmp) => {
    await writeFile(join(tmp, "auto-upgrade"), "not a directory", "utf8");
    let registered = 0;
    mod.apply({ skills: { registerProvider() { registered += 1; } } });
    assert.equal(registered, 1);
    assert.equal(existsSync(join(tmp, "auto-upgrade", ".scripts-version")), false, "a failed deployment must not write a success stamp");
  });
});

test("an invalid source tree never replaces the known-good executor", async () => {
  for (const sourceMode of ["missing", "empty", "partial"]) {
    await withTempDshHome(async (tmp) => {
      mod.apply({ skills: { registerProvider() {} } });
      const target = join(tmp, "auto-upgrade", "scripts");
      const scan = join(target, "Invoke-AutoUpgradeScan.ps1");
      const originalScan = await readFile(scan, "utf8");
      const stampPath = join(tmp, "auto-upgrade", ".scripts-version");
      const originalStamp = await readFile(stampPath, "utf8");

      const pkg = await mkdtemp(join(tmpdir(), "au-bad-package-"));
      try {
        await cp(join(pkgRoot, "lib"), join(pkg, "lib"), { recursive: true });
        await cp(join(pkgRoot, "package.json"), join(pkg, "package.json"));
        await cp(join(pkgRoot, "skills"), join(pkg, "skills"), { recursive: true });
        if (sourceMode !== "missing") {
          await cp(join(pkgRoot, "scripts"), join(pkg, "scripts"), { recursive: true });
        }
        if (sourceMode === "empty") {
          await rm(join(pkg, "scripts"), { recursive: true, force: true });
          await mkdir(join(pkg, "scripts"));
        }
        if (sourceMode === "partial") {
          await rm(join(pkg, "scripts", "Invoke-AutoUpgradeScan.ps1"));
        }

        const broken = await import(`${pathToFileURL(join(pkg, "lib", "index.js")).href}?case=${sourceMode}`);
        let registered = 0;
        broken.apply({ skills: { registerProvider() { registered += 1; } } });
        assert.equal(registered, 1, `${sourceMode}: provider registration still succeeds`);
        assert.equal(await readFile(scan, "utf8"), originalScan, `${sourceMode}: existing executor bytes are preserved`);
        assert.equal(await readFile(stampPath, "utf8"), originalStamp, `${sourceMode}: success stamp is unchanged`);
      } finally {
        await rm(pkg, { recursive: true, force: true });
      }
    });
  }
});

test("a stamp write failure restores the known-good tree and stamp", async () => {
  await withTempDshHome(async (tmp) => {
    mod.apply({ skills: { registerProvider() {} } });
    const target = join(tmp, "auto-upgrade", "scripts");
    const scan = join(target, "Invoke-AutoUpgradeScan.ps1");
    const stamp = join(tmp, "auto-upgrade", ".scripts-version");
    const originalStamp = await readFile(stamp, "utf8");
    const oldTree = "known-good-tree-sentinel\n";
    await writeFile(scan, oldTree, "utf8");
    await chmod(stamp, 0o444);
    let result;
    try {
      result = mod.deployScripts();
    } finally {
      await chmod(stamp, 0o666);
    }

    assert.equal(result.ready, false, "a stamp write failure is not ready");
    assert.equal(result.published, false, "a stamp write failure is not a publication");
    assert.ok(result.error, "the failure carries a diagnostic");
    assert.match(result.sourceHash, /^[0-9a-f]{64}$/, "failure identifies the source tree it refused to publish");
    assert.equal(await readFile(scan, "utf8"), oldTree, "the previous executor tree is restored");
    assert.equal(await readFile(stamp, "utf8"), originalStamp, "the previous stamp is preserved");
  });
});

test("deployment returns structured readiness for a complete executor", async () => {
  await withTempDshHome(async (tmp) => {
    const result = mod.deployScripts();
    assert.equal(result.ready, true, "a verified executor is ready");
    assert.equal(result.error, null, "ready deployment has no error");
    assert.equal(result.path, join(tmp, "auto-upgrade", "scripts"));
    assert.match(result.sourceHash, /^[0-9a-f]{64}$/);
    assert.equal(result.targetHash, result.sourceHash, "target identity matches the verified source");
    const skill = await mod.provider.get(mod.SKILLS[0].candidate);
    assert.doesNotMatch(skill.content, /EXECUTOR_NOT_READY/, "ready runbook has no stale-executor warning");
  });
});

test("deployment failure is visible to the model without blocking provider registration", async () => {
  await withTempDshHome(async (tmp) => {
    await writeFile(join(tmp, "auto-upgrade"), "not a directory", "utf8");
    let registered = 0;
    mod.apply({ skills: { registerProvider() { registered += 1; } } });
    assert.equal(registered, 1, "best-effort provider registration is preserved");
    const result = mod.deployScripts();
    assert.equal(result.ready, false, "failed deployment is not ready");
    assert.equal(result.published, false, "failed deployment is not a publication");
    assert.ok(result.error, "failure carries a diagnostic");
    const skill = await mod.provider.get(mod.SKILLS[0].candidate);
    assert.match(skill.content, /EXECUTOR_NOT_READY/, "model is told the executor is not ready");
    assert.match(skill.content, /model-required/, "model is routed to non-standard recovery");
    assert.equal(existsSync(join(tmp, "auto-upgrade", ".scripts-version")), false, "failure never writes a success stamp");
  });
});

test("an invalid source makes readiness fail closed while preserving the known-good tree", async () => {
  for (const sourceMode of ["missing", "empty", "partial"]) {
    await withTempDshHome(async (tmp) => {
      mod.apply({ skills: { registerProvider() {} } });
      const target = join(tmp, "auto-upgrade", "scripts");
      const scan = join(target, "Invoke-AutoUpgradeScan.ps1");
      const originalScan = await readFile(scan, "utf8");
      const stampPath = join(tmp, "auto-upgrade", ".scripts-version");
      const originalStamp = await readFile(stampPath, "utf8");

      const pkg = await mkdtemp(join(tmpdir(), "au-bad-package-ready-"));
      try {
        await cp(join(pkgRoot, "lib"), join(pkg, "lib"), { recursive: true });
        await cp(join(pkgRoot, "package.json"), join(pkg, "package.json"));
        await cp(join(pkgRoot, "skills"), join(pkg, "skills"), { recursive: true });
        if (sourceMode !== "missing") {
          await cp(join(pkgRoot, "scripts"), join(pkg, "scripts"), { recursive: true });
        }
        if (sourceMode === "empty") {
          await rm(join(pkg, "scripts"), { recursive: true, force: true });
          await mkdir(join(pkg, "scripts"));
        }
        if (sourceMode === "partial") {
          await rm(join(pkg, "scripts", "Invoke-AutoUpgradeScan.ps1"));
        }

        const broken = await import(`${pathToFileURL(join(pkg, "lib", "index.js")).href}?ready=${sourceMode}`);
        broken.apply({ skills: { registerProvider() {} } });
        const result = broken.deployScripts();
        assert.equal(result.ready, false, `${sourceMode}: invalid source is not ready`);
        assert.equal(result.published, false, `${sourceMode}: invalid source is not published`);
        assert.equal(await readFile(scan, "utf8"), originalScan, `${sourceMode}: old executor is preserved`);
        assert.equal(await readFile(stampPath, "utf8"), originalStamp, `${sourceMode}: old stamp is preserved`);
        const skill = await broken.provider.get(broken.SKILLS[0].candidate);
        assert.match(skill.content, /EXECUTOR_NOT_READY/, `${sourceMode}: model sees not-ready guidance`);
      } finally {
        await rm(pkg, { recursive: true, force: true });
      }
    });
  }
});

test("a source-tree junction fails closed and preserves the known-good executor", { skip: process.platform !== "win32" }, async () => {
  await withTempDshHome(async (tmp) => {
    mod.apply({ skills: { registerProvider() {} } });
    const target = join(tmp, "auto-upgrade", "scripts");
    const scan = join(target, "Invoke-AutoUpgradeScan.ps1");
    const stampPath = join(tmp, "auto-upgrade", ".scripts-version");
    const originalScan = await readFile(scan, "utf8");
    const originalStamp = await readFile(stampPath, "utf8");
    const pkg = await mkdtemp(join(tmpdir(), "au-junction-source-"));
    const external = await mkdtemp(join(tmpdir(), "au-junction-source-external-"));
    try {
      await cp(join(pkgRoot, "lib"), join(pkg, "lib"), { recursive: true });
      await cp(join(pkgRoot, "package.json"), join(pkg, "package.json"));
      await cp(join(pkgRoot, "skills"), join(pkg, "skills"), { recursive: true });
      await cp(join(pkgRoot, "scripts"), join(pkg, "scripts"), { recursive: true });
      await writeFile(join(external, "sentinel.txt"), "outside-source", "utf8");
      await symlink(external, join(pkg, "scripts", "lib", "linked"), "junction");
      const broken = await import(`${pathToFileURL(join(pkg, "lib", "index.js")).href}?source-junction`);
      const result = broken.deployScripts();
      assert.equal(result.ready, false, "a source reparse point is never ignored as an empty tree entry");
      assert.equal(result.published, false, "a linked source cannot publish a new executor");
      assert.match(result.error, /reparse|junction|symbolic|link/i, "readiness explains the unsafe source shape");
      assert.equal(await readFile(scan, "utf8"), originalScan, "known-good executor bytes are preserved");
      assert.equal(await readFile(stampPath, "utf8"), originalStamp, "known-good stamp is preserved");
      assert.equal(await readFile(join(external, "sentinel.txt"), "utf8"), "outside-source", "source inspection never writes externally");
    } finally {
      await rm(pkg, { recursive: true, force: true });
      await rm(external, { recursive: true, force: true });
    }
  });
});

test("an extra target-tree junction is never carried into a ready executor", { skip: process.platform !== "win32" }, async () => {
  await withTempDshHome(async (tmp) => {
    mod.apply({ skills: { registerProvider() {} } });
    const target = join(tmp, "auto-upgrade", "scripts");
    const external = await mkdtemp(join(tmpdir(), "au-junction-target-external-"));
    const link = join(target, "lib", "linked");
    try {
      await writeFile(join(external, "sentinel.txt"), "outside-target", "utf8");
      await symlink(external, link, "junction");
      const result = mod.deployScripts();
      assert.equal(await readFile(join(external, "sentinel.txt"), "utf8"), "outside-target", "deployment never writes through a target link");
      if (result.ready) {
        const linked = existsSync(link) && (await lstat(link)).isSymbolicLink();
        assert.equal(linked, false, "ready requires the foreign link to be removed, not ignored");
      } else {
        assert.equal(result.published, false, "fail-closed deployment does not report publication");
        assert.match(result.error, /reparse|junction|symbolic|link/i, "failure identifies the unsafe target shape");
      }
    } finally {
      await rm(external, { recursive: true, force: true });
    }
  });
});

test("backup cleanup failure does not negate a published executor", async () => {
  await withTempDshHome(async (tmp) => {
    mod.apply({ skills: { registerProvider() {} } });
    const pkg = await mkdtemp(join(tmpdir(), "au-cleanup-package-"));
    try {
      await cp(join(pkgRoot, "lib"), join(pkg, "lib"), { recursive: true });
      await cp(join(pkgRoot, "package.json"), join(pkg, "package.json"));
      await cp(join(pkgRoot, "skills"), join(pkg, "skills"), { recursive: true });
      await cp(join(pkgRoot, "scripts"), join(pkg, "scripts"), { recursive: true });

      const registrarPath = join(pkg, "lib", "index.js");
      const originalRegistrar = await readFile(registrarPath, "utf8");
      const cleanupAnchor = "rmSync(backup, { recursive: true, force: true });";
      assert.ok(originalRegistrar.includes(cleanupAnchor), "backup cleanup injection anchor exists");
      const injectedRegistrar = originalRegistrar.replace(
        cleanupAnchor,
        "throw new Error('injected backup cleanup failure');",
      );
      await writeFile(registrarPath, injectedRegistrar, "utf8");

      // Change an otherwise valid source file so deployment must publish a new tree and reach
      // backup cleanup. The tree and stamp are already durable when the injected failure fires.
      const scanName = "Invoke-AutoUpgradeScan.ps1";
      const sourceScanPath = join(pkg, "scripts", scanName);
      const sourceScan = await readFile(sourceScanPath, "utf8");
      const variantScan = sourceScan + "\n# backup-cleanup readiness fixture\n";
      await writeFile(sourceScanPath, variantScan, "utf8");

      const broken = await import(`${pathToFileURL(registrarPath).href}?case=backup-cleanup`);
      const result = broken.deployScripts();
      assert.equal(result.ready, true, "cleanup failure does not undo publication readiness");
      assert.equal(result.published, true, "the new tree and stamp were published");
      assert.equal(result.targetHash, result.sourceHash, "published target identity remains verified");
      assert.equal(result.error, null, "cleanup failure is not a publication error");
      assert.ok(result.cleanupError && /injected backup cleanup failure/.test(result.cleanupError), "cleanup failure remains visible separately");
      assert.equal(await readFile(join(tmp, "auto-upgrade", "scripts", scanName), "utf8"), variantScan, "new executor remains deployed");
      const stamp = await readFile(join(tmp, "auto-upgrade", ".scripts-version"), "utf8");
      assert.ok(stamp.includes(result.sourceHash), "published stamp names the new source identity");
      const skill = await broken.provider.get(broken.SKILLS[0].candidate);
      assert.doesNotMatch(skill.content, /EXECUTOR_NOT_READY/, "a verified published executor is not described as stale");
    } finally {
      await rm(pkg, { recursive: true, force: true });
    }
  });
});
