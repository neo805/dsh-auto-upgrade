import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile } from "node:fs/promises";
import { existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import * as mod from "../lib/index.js";

const here = fileURLToPath(new URL(".", import.meta.url));
const pkgRoot = fileURLToPath(new URL("..", import.meta.url));

test("plugin surface: name, inject, apply", () => {
  assert.equal(mod.name, "auto-upgrade");
  assert.deepEqual(mod.inject, ["skills"]);
  assert.equal(typeof mod.apply, "function");
});

test("apply registers exactly one provider on ctx.skills", () => {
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

test("get() returns the SKILL.md body for the requested skill", async () => {
  const provider = mod.provider;
  const [first] = await provider.list();
  const got = await provider.get({ name: first.name });
  assert.equal(got.name, first.name);
  assert.match(got.content, /^---/);
  assert.ok(got.content.length > 200, "skill body looks empty");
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
  const tmp = await mkdtemp(join(tmpdir(), "au-deploy-"));
  const previous = process.env.DSH_HOME;
  process.env.DSH_HOME = tmp;
  try {
    mod.apply({ skills: { registerProvider() {} } });
    assert.ok(existsSync(join(tmp, "auto-upgrade", "scripts", "Invoke-AutoUpgradeScan.ps1")));
    assert.ok(existsSync(join(tmp, "auto-upgrade", "scripts", "lib", "AutoUpgrade.Core.psm1")));
    const stamp = (await readFile(join(tmp, "auto-upgrade", ".scripts-version"), "utf8")).trim();
    const pkg = JSON.parse(await readFile(join(pkgRoot, "package.json"), "utf8"));
    assert.equal(stamp, pkg.version);
  } finally {
    if (previous === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = previous;
  }
});
