import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { apply } from '../lib/host-probe.js';

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor(file, timeoutMs = 750) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      return JSON.parse(await fs.readFile(file, 'utf8'));
    } catch {}
    await sleep(10);
  }
  throw new Error(`timed out waiting for ${file}`);
}

async function startProbe(t, { tools, probes, waitMs = 5, probeTimeoutMs = 50, get }) {
  const temp = await fs.mkdtemp(path.join(os.tmpdir(), 'dsh-au-next-probe-'));
  const request = path.join(temp, 'request.json');
  const out = path.join(temp, 'report.json');
  await fs.writeFile(request, JSON.stringify({
    schemaVersion: 1,
    scene: 'A',
    hostIdentity: 'next-stage-test',
    candidateHash: 'candidate-hash',
    outPath: out,
    waitMs,
    probeTimeoutMs,
    probes,
  }));
  const previous = process.env.DSH_AU_HOST_PROBE_REQUEST;
  process.env.DSH_AU_HOST_PROBE_REQUEST = request;
  t.after(async () => {
    if (previous === undefined) delete process.env.DSH_AU_HOST_PROBE_REQUEST;
    else process.env.DSH_AU_HOST_PROBE_REQUEST = previous;
    await fs.rm(temp, { recursive: true, force: true });
  });
  apply({ tools, ...(get ? { get } : {}) });
  return out;
}

test('direct schemas + single execute preserve object arguments and direct error.message', async (t) => {
  const calls = [];
  const out = await startProbe(t, {
    probes: [
      { id: 'direct-ok', tool: 'alpha', arguments: { fixture: 'safe.txt' } },
      { id: 'direct-error', tool: 'beta', arguments: { fixture: 'other.txt', nested: { n: 1 } } },
    ],
    tools: {
      schemas: () => [{ name: 'alpha' }, { name: 'beta' }],
      execute: async (input) => {
        calls.push(input);
        if (input.name === 'beta') {
          return { isError: true, error: { message: 'direct failure message' }, content: [] };
        }
        return { isError: false, value: { accepted: true }, content: [{ type: 'text', text: 'ok' }] };
      },
    },
  });
  const report = await waitFor(out);
  assert.deepEqual({
    callCount: calls.length,
    callIdsPresent: calls.map((call) => typeof call.callId === 'string' && call.callId.length > 0),
    legacyBatches: calls.map((call) => 'calls' in call),
    argumentTypes: calls.map((call) => typeof call.arguments),
    abortSignals: calls.map((call) => call.signal instanceof AbortSignal),
    arguments: calls.map((call) => call.arguments),
    tools: report.tools,
    outcomes: report.probes.map((probe) => ({ ok: probe.ok, error: probe.error })),
  }, {
    callCount: 2,
    callIdsPresent: [true, true],
    legacyBatches: [false, false],
    argumentTypes: ['object', 'object'],
    abortSignals: [true, true],
    arguments: [
      { fixture: 'safe.txt' },
      { fixture: 'other.txt', nested: { n: 1 } },
    ],
    tools: ['alpha', 'beta'],
    outcomes: [
      { ok: true, error: null },
      { ok: false, error: 'direct failure message' },
    ],
  });
});

test('legacy definitions + batch execute remains a supported compatibility path', async (t) => {
  const calls = [];
  const out = await startProbe(t, {
    probes: [{ id: 'legacy', tool: 'alpha', arguments: { fixture: 'legacy.txt' } }],
    tools: {
      definitions: () => [{ function: { name: 'alpha' } }],
      execute: async (input) => {
        calls.push(input);
        return {
          results: [{
            callId: input.calls[0].id,
            result: { isError: false, content: [{ type: 'text', text: 'legacy ok' }] },
          }],
        };
      },
    },
  });
  const report = await waitFor(out);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].calls.length, 1);
  assert.equal(calls[0].calls[0].type, 'tool-call');
  assert.equal(typeof calls[0].calls[0].arguments, 'string');
  assert.deepEqual(JSON.parse(calls[0].calls[0].arguments), { fixture: 'legacy.txt' });
  assert.equal(report.probes[0].ok, true);
  assert.equal(report.probes[0].error, null);
});

test('unknown tool capability fails closed without executing or echoing wanted tools', async (t) => {
  let executions = 0;
  const out = await startProbe(t, {
    probes: [{ id: 'unknown', tool: 'must-not-be-echoed', arguments: {} }],
    tools: {
      execute: async () => {
        executions += 1;
        return { isError: false, content: [] };
      },
    },
  });
  const report = await waitFor(out);
  assert.deepEqual({
    executions,
    tools: report.tools,
    invalid: Boolean(report.error || report.probes.every((probe) => !probe.ok && probe.error)),
  }, { executions: 0, tools: [], invalid: true }, 'unknown capability must not synthesize an inventory from request.tool');
});

test('an actually empty inventory fails closed without executing or echoing wanted tools', async (t) => {
  let executions = 0;
  const out = await startProbe(t, {
    probes: [{ id: 'empty', tool: 'must-not-be-echoed', arguments: {} }],
    tools: {
      schemas: () => [],
      execute: async () => {
        executions += 1;
        return { isError: false, content: [] };
      },
    },
  });
  const report = await waitFor(out);
  assert.deepEqual({
    executions,
    tools: report.tools,
    invalid: Boolean(report.error || report.probes.every((probe) => !probe.ok && probe.error)),
  }, { executions: 0, tools: [], invalid: true }, 'empty inventory must not be synthesized from request.tool');
});

test('definitions takes precedence over schemas and legacy failure never retries direct', async (t) => {
  let directCalls = 0;
  let legacyCalls = 0;
  const out = await startProbe(t, {
    probes: [{ id: 'no-retry', tool: 'alpha', arguments: {} }],
    tools: {
      schemas: () => [{ name: 'alpha' }],
      definitions: () => [{ function: { name: 'alpha' } }],
      execute: async (input) => {
        if (Array.isArray(input.calls)) {
          legacyCalls += 1;
          throw new Error('legacy transport failed');
        }
        directCalls += 1;
        return { isError: false, content: [{ type: 'text', text: 'wrong protocol' }] };
      },
    },
  });
  const report = await waitFor(out);
  assert.equal(legacyCalls, 1);
  assert.equal(directCalls, 0, 'npm hosts expose both inventories but only support legacy batch execute');
  assert.equal(report.probes[0].ok, false);
  assert.match(String(report.probes[0].error), /legacy transport failed/);
});

test('legacy error reports redact JSON secrets, Bearer tails, and all path forms', async (t) => {
  const sentinels = [
    'json-secret-value',
    'bearer-secret-value',
    'C:/Users/secret-user/private.txt',
    '/home/secret-user/private.txt',
    '\\\\server\\share\\secret-user\\private.txt',
  ];
  const authorizationHeader = ['Authorization:', 'Bear' + 'er', 'bearer-secret-value'].join(' ');
  const payload = [
    '{"token":"json-secret-value","password":"another-secret-value"}',
    authorizationHeader,
    ...sentinels.slice(2),
  ].join(' ');
  const out = await startProbe(t, {
    probes: [{ id: 'redaction', tool: 'alpha', arguments: {} }],
    tools: {
      definitions: () => [{ function: { name: 'alpha' } }],
      execute: async (input) => ({
        results: [{
          callId: input.calls[0].id,
          result: { isError: true, content: [{ type: 'text', text: payload }] },
        }],
      }),
    },
  });
  const report = await waitFor(out);
  const serialized = JSON.stringify(report);
  assert.equal(report.probes[0].ok, false);
  const leaked = [...sentinels, 'another-secret-value'].filter((sentinel) => serialized.includes(sentinel));
  assert.deepEqual(leaked, [], 'all secret and path forms must be redacted from the persisted report');
});

test('an abort-ignoring execute is bounded by a hard deadline', { timeout: 1000 }, async (t) => {
  const out = await startProbe(t, {
    waitMs: 1,
    probeTimeoutMs: 25,
    probes: [{ id: 'hung', tool: 'alpha', arguments: {} }],
    tools: {
      schemas: () => [{ name: 'alpha' }],
      execute: async () => new Promise(() => {}),
    },
  });
  const report = await waitFor(out, 300);
  assert.equal(report.probes[0].ok, false);
  assert.match(String(report.probes[0].error), /timeout|timed out|abort/i);
});

test('scoped agent creation failure fails closed without root inventory or probe execution', async (t) => {
  const rootCalls = [];
  const out = await startProbe(t, {
    get: () => {
      throw new Error('fixture agent registry unavailable');
    },
    probes: [{ id: 'isolated', tool: 'alpha', arguments: {} }],
    tools: {
      definitions: () => {
        rootCalls.push('definitions');
        return [{ function: { name: 'alpha' } }];
      },
      schemas: () => {
        rootCalls.push('schemas');
        return [{ name: 'alpha' }];
      },
      execute: async (input) => {
        rootCalls.push('execute');
        return {
          results: [{
            callId: input.calls[0].id,
            result: { isError: false, content: [{ type: 'text', text: 'root execution must not happen' }] },
          }],
        };
      },
    },
  });
  const report = await waitFor(out);
  assert.equal(report.schemaVersion, 1);
  assert.equal(report.transport, 'invalid');
  assert.match(String(report.error), /probe agent/i);
  assert.match(String(report.error), /isolation unavailable/i);
  assert.deepEqual(rootCalls, [], 'agent failure must not fall back to root definitions/schemas or execute');
  assert.deepEqual(report.probes, []);
});
