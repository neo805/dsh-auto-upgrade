import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import * as mod from "../lib/index.js";

const pkgRoot = fileURLToPath(new URL("..", import.meta.url));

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

test("registrar imports nothing from @deepseek-ai (version-gate immunity)", async () => {
  const source = await readFile(`${pkgRoot}/lib/index.js`, "utf8");
  // Comments are allowed to explain the trap; actual module specifiers are not.
  const specifiers = [...source.matchAll(/(?:from\s+|import\s*\(\s*)["']([^"']+)["']/g)].map((m) => m[1]);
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
