import test from "node:test";
import assert from "node:assert/strict";
import { readFile, readdir, stat } from "node:fs/promises";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const pkgRoot = fileURLToPath(new URL("..", import.meta.url));
const execFileAsync = promisify(execFile);

test("bundle patch inserts exactly one row, pointing at this package", async () => {
  const patch = await readFile(`${pkgRoot}/cordis.patch.yml`, "utf8");
  const inserts = patch.match(/^\s*-\s*insert:/gm) ?? [];
  assert.equal(inserts.length, 1, "patch must contain exactly one insert block");
  assert.match(patch, /id:\s*auto-upgrade-skill/);
  assert.match(patch, /name:\s*dsh-auto-upgrade/);
});

test("every skill directory ships a SKILL.md with matching frontmatter name", async () => {
  const dir = `${pkgRoot}/skills`;
  const entries = await readdir(dir);
  assert.deepEqual(entries.sort(), ["dsh-auto-upgrade", "dsh-auto-upgrade-apply"]);
  for (const name of entries) {
    const file = `${dir}/${name}/SKILL.md`;
    const info = await stat(file);
    assert.ok(info.size > 100, `${file} is too small`);
    const text = await readFile(file, "utf8");
    assert.match(text, /^---\r?\n/);
    assert.match(text, new RegExp(`name:\\s*${name}`), `${file} frontmatter name mismatch`);
    assert.match(text, /description:/, `${file} lacks a description`);
  }
});

test("mutation boundary: only verify installs, and only into the candidate", async () => {
  const dir = `${pkgRoot}/scripts`;
  for (const file of [
    "Invoke-AutoUpgradeScan.ps1",
    "Invoke-AutoUpgradeSwitch.ps1",
    "Restore-AutoUpgrade.ps1",
    "Invoke-AutoUpgradeContract.ps1",
    "Invoke-AutoUpgradeAutomation.ps1",
    "Invoke-AutoUpgradeInstallNew.ps1",
  ]) {
    const text = await readFile(`${dir}/${file}`, "utf8");
    assert.doesNotMatch(text, /--ignore-scripts/, `${file} must not run a package install`);
    assert.doesNotMatch(text, /\b(?:pnpm|npm)\s+(?:install|add|i)\b/i, `${file} must not run a package install`);
  }
  const verify = await readFile(`${dir}/Invoke-AutoUpgradeVerify.ps1`, "utf8");
  assert.match(verify, /\$candidateProfile/, "verify must keep the install rooted at the candidate profile");
  assert.match(verify, /'install',\s*'--ignore-scripts',\s*'--prefer-offline'/, "verify owns the candidate install");
});

test("N9 executor manifest publishes the contract, automation, policy and bounded registry surface", async () => {
  const index = await readFile(`${pkgRoot}/lib/index.js`, "utf8");
  for (const required of [
    "Invoke-AutoUpgradeContract.ps1",
    "Invoke-AutoUpgradeAutomation.ps1",
    "Invoke-AutoUpgradeInstallNew.ps1",
    "lib/AutoUpgrade.Registry.psm1",
    "lib/AutoUpgrade.Policy.psm1",
    "lib/AutoUpgrade.SelfUpdate.psm1",
    "lib/AutoUpgrade.Automation.psm1",
    "lib/AutoUpgrade.InstallNew.psm1",
  ]) {
    assert.ok(index.includes(`"${required}"`), `REQUIRED_SCRIPT_FILES is missing ${required}`);
  }
});

test("packed artifact contains the runtime surface and no test/debug files", async () => {
  const npmCli = join(dirname(process.execPath), "node_modules", "npm", "bin", "npm-cli.js");
  const command = process.platform === "win32" ? process.execPath : "npm";
  const args = process.platform === "win32"
    ? [npmCli, "pack", "--dry-run", "--json", "--ignore-scripts"]
    : ["pack", "--dry-run", "--json", "--ignore-scripts"];
  const { stdout } = await execFileAsync(command, args, {
    cwd: pkgRoot,
    maxBuffer: 4 * 1024 * 1024,
  });
  const [pack] = JSON.parse(stdout);
  const files = new Set(pack.files.map((entry) => entry.path.replaceAll("\\", "/")));
  for (const required of [
    "package.json",
    "cordis.patch.yml",
    "lib/index.js",
    "skills/dsh-auto-upgrade/SKILL.md",
    "skills/dsh-auto-upgrade-apply/SKILL.md",
    "scripts/Invoke-AutoUpgradeScan.ps1",
    "scripts/Invoke-AutoUpgradeRevert.ps1",
    "scripts/Invoke-AutoUpgradeHostToolProbe.ps1",
    "scripts/Invoke-AutoUpgradeSupervisor.ps1",
    "scripts/Invoke-AutoUpgradeToolProbe.ps1",
    "scripts/Invoke-AutoUpgradeDesktopRehearse.ps1",
    "scripts/Invoke-AutoUpgradeDesktopPrepare.ps1",
    "scripts/Invoke-AutoUpgradeDesktopResume.ps1",
    "scripts/Invoke-AutoUpgradeContract.ps1",
    "scripts/Invoke-AutoUpgradeAutomation.ps1",
    "scripts/Invoke-AutoUpgradeInstallNew.ps1",
    "scripts/lib/AutoUpgrade.Registry.psm1",
    "scripts/lib/AutoUpgrade.Policy.psm1",
    "scripts/lib/AutoUpgrade.SelfUpdate.psm1",
    "scripts/lib/AutoUpgrade.Automation.psm1",
    "scripts/lib/AutoUpgrade.InstallNew.psm1",
    "lib/host-probe.js",
    "scripts/lib/AutoUpgrade.Core.psm1",
    "scripts/lib/AutoUpgrade.DependencyDrift.psm1",
    "scripts/lib/AutoUpgrade.Evidence.psm1",
    "scripts/lib/AutoUpgrade.Health.psm1",
    "scripts/lib/AutoUpgrade.HostProbe.psm1",
    "scripts/lib/AutoUpgrade.HostToolProbe.psm1",
    "scripts/lib/AutoUpgrade.Isolation.psm1",
    "scripts/lib/AutoUpgrade.LiveActivation.psm1",
    "scripts/lib/AutoUpgrade.LoaderResolution.psm1",
    "scripts/lib/AutoUpgrade.ProfileActivation.psm1",
    "scripts/lib/AutoUpgrade.WebHostAdapter.psm1",
    "scripts/lib/AutoUpgrade.Readiness.psm1",
    "scripts/lib/AutoUpgrade.Sandbox.psm1",
    "scripts/lib/AutoUpgrade.Supervisor.psm1",
    "scripts/lib/AutoUpgrade.ToolProbe.psm1",
    "README.md",
    "README.zh.md",
    "CHANGELOG.md",
    "ROADMAP.md",
    "LICENSE",
  ]) {
    assert.ok(files.has(required), `tarball is missing ${required}`);
  }
  for (const file of files) {
    assert.doesNotMatch(file, /^(?:test|\.review|node_modules)\//, `unexpected packed path ${file}`);
    assert.doesNotMatch(file, /\.tgz$/i, `stale tarball packed: ${file}`);
  }
  // N9 added eight reviewed executor files; N10.9 adds exactly one more:
  // scripts/Install-AutoUpgradeRuntime.ps1, the reviewed materializer for the deployed copy.
  // N10.10 adds scripts/New-AutoUpgradeToolProbePlan.ps1 (the reviewed tool A/B plan
  // generator) and skills/dsh-auto-upgrade/references/tool-ab-matrix.md (its operator guide).
  // Any further package change needs explicit review, so this number only moves with one.
  assert.equal(pack.entryCount, 60, "package surface changed without review"); // N10.11 launcher; N10.12 ledger; N10.14 adds lib/AutoUpgrade.SelfPromote.psm1 + Start-AutoUpgradeSelfPromote.ps1

});
