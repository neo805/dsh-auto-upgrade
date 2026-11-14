import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { apply, inject, name } from "../lib/host-probe.js";

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitFor(path) {
  for (let index = 0; index < 100; index += 1) {
    if (existsSync(path)) return JSON.parse(readFileSync(path, "utf8"));
    await sleep(20);
  }
  throw new Error(`timed out waiting for ${path}`);
}

test("host probe is a tool-only Cordis plugin", () => {
  assert.equal(name, "auto-upgrade-host-probe");
  assert.deepEqual(inject, ["tools"]);
});

test("host probe executes the requested tools and writes a sanitized report", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "au-host-probe-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const requestPath = join(root, "request.json");
  const outPath = join(root, "report.json");
  const request = {
    schemaVersion: 1,
    scene: "A",
    hostIdentity: "host-a",
    candidateHash: "candidate-a",
    outPath,
    probes: [{ id: "p1", tool: "markitdown", arguments: { path: "fixture.txt" } }],
  };
  writeFileSync(requestPath, JSON.stringify(request));
  const calls = [];
  const ctx = {
    tools: {
      definitions: () => [{ name: "markitdown" }, { name: "other" }],
      execute: async (input) => {
        calls.push(input);
        return {
          results: [{ callId: input.calls[0].id, result: { content: [{ type: "text", text: "hello" }], isError: false } }],
        };
      },
    },
  };
  const prior = process.env.DSH_AU_HOST_PROBE_REQUEST;
  process.env.DSH_AU_HOST_PROBE_REQUEST = requestPath;
  t.after(() => {
    if (prior === undefined) delete process.env.DSH_AU_HOST_PROBE_REQUEST;
    else process.env.DSH_AU_HOST_PROBE_REQUEST = prior;
  });
  apply(ctx);
  const report = await waitFor(outPath);
  assert.equal(report.scene, "A");
  assert.equal(report.hostIdentity, "host-a");
  assert.equal(report.candidateHash, "candidate-a");
  assert.deepEqual(report.tools, ["markitdown", "other"]);
  assert.equal(report.probes.length, 1);
  assert.equal(report.probes[0].ok, true);
  assert.equal(report.probes[0].tool, "markitdown");
  assert.deepEqual(report.probes[0].result, [{ type: "text", text: "string" }]);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].calls[0].type, "tool-call");
  assert.equal(calls[0].calls[0].name, "markitdown");
  assert.equal(calls[0].calls[0].arguments, JSON.stringify({ path: "fixture.txt" }));
  assert.equal(JSON.stringify(report).includes("token"), false);
});

test("host probe executes tools in a scoped agent and disposes it", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "au-host-probe-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const requestPath = join(root, "request.json");
  const outPath = join(root, "report.json");
  writeFileSync(
    requestPath,
    JSON.stringify({
      schemaVersion: 1,
      scene: "A",
      hostIdentity: "host-agent",
      candidateHash: "candidate-agent",
      outPath,
      probes: [{ id: "p1", tool: "markitdown", arguments: { input: "fixture.txt" } }],
    }),
  );
  let disposed = false;
  let seenAgent = null;
  const agent = {
    ctx: {
      tools: {
        definitions: () => [{ name: "markitdown" }],
        execute: async () => assert.fail("agent definitions must be used by the root executor"),
      },
    },
  };
  const ctx = {
    get: (name) => {
      if (name === "agents") {
        return {
          create: async () => ({
            agent,
            dispose: async () => {
              disposed = true;
            },
          }),
        };
      }
      if (name === "agentDefaultModel") {
        return { currentSelection: () => ({ provider: "probe", model: "probe" }) };
      }
      return undefined;
    },
    tools: {
      definitions: () => [],
      execute: async (input) => {
        seenAgent = input.agent;
        return {
          results: [{ callId: input.calls[0].id, result: { content: [{ type: "text", text: "hello" }], isError: false } }],
        };
      },
    },
  };
  const prior = process.env.DSH_AU_HOST_PROBE_REQUEST;
  process.env.DSH_AU_HOST_PROBE_REQUEST = requestPath;
  t.after(() => {
    if (prior === undefined) delete process.env.DSH_AU_HOST_PROBE_REQUEST;
    else process.env.DSH_AU_HOST_PROBE_REQUEST = prior;
  });
  apply(ctx);
  const report = await waitFor(outPath);
  assert.equal(report.probes[0].ok, true);
  assert.equal(seenAgent, agent);
  assert.equal(disposed, true);
});

test("host probe records a missing tool without calling the executor", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "au-host-probe-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const requestPath = join(root, "request.json");
  const outPath = join(root, "report.json");
  writeFileSync(
    requestPath,
    JSON.stringify({
      schemaVersion: 1,
      scene: "B",
      hostIdentity: "host-b",
      candidateHash: "candidate-b",
      outPath,
      waitMs: 150,
      probes: [{ id: "p2", tool: "absent", arguments: {} }],
    }),
  );
  let called = false;
  const ctx = {
    tools: {
      definitions: () => [{ name: "present" }],
      execute: async () => {
        called = true;
      },
    },
  };
  const prior = process.env.DSH_AU_HOST_PROBE_REQUEST;
  process.env.DSH_AU_HOST_PROBE_REQUEST = requestPath;
  t.after(() => {
    if (prior === undefined) delete process.env.DSH_AU_HOST_PROBE_REQUEST;
    else process.env.DSH_AU_HOST_PROBE_REQUEST = prior;
  });
  apply(ctx);
  const report = await waitFor(outPath);
  assert.equal(report.probes[0].ok, false);
  assert.match(report.probes[0].error, /does not exist/);
  assert.equal(called, false);
});

test("host probe stays inert without a request", () => {
  const prior = process.env.DSH_AU_HOST_PROBE_REQUEST;
  delete process.env.DSH_AU_HOST_PROBE_REQUEST;
  try {
    apply({ tools: { definitions: () => [], execute: async () => assert.fail("must not execute") } });
  } finally {
    if (prior !== undefined) process.env.DSH_AU_HOST_PROBE_REQUEST = prior;
  }
});
