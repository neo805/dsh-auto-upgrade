import test from "node:test";
import assert from "node:assert/strict";
import { readFile, readdir, stat } from "node:fs/promises";
import { fileURLToPath } from "node:url";

const pkgRoot = fileURLToPath(new URL("..", import.meta.url));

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

test("read-only M0 scope: scripts never call install commands", async () => {
  const dir = `${pkgRoot}/scripts`;
  const entries = await readdir(dir);
  const ps1 = entries.filter((e) => e.endsWith(".ps1"));
  assert.ok(ps1.length >= 1, "expected at least one scan script");
  for (const file of ps1) {
    const text = await readFile(`${dir}/${file}`, "utf8");
    assert.equal(
      /\b(pnpm|npm)\s+(i|install|add)\b/.test(text),
      false,
      `${file} must not install anything in the read-only milestone`,
    );
  }
});
