/**
 * Host-side tool probe for `dsh-auto-upgrade`.
 *
 * This plugin is inert unless `DSH_AU_HOST_PROBE_REQUEST` names a JSON request.
 * It is mounted only by the upgrade transaction's temporary `--patch` overlay, so
 * the normal bundle surface stays exactly one skill registrar. The request asks
 * for one scene (A or B); the caller runs the same request against both candidate
 * package roots and joins the two reports with the deterministic A/B matrix.
 *
 * The plugin deliberately has no HTTP surface and emits no token, cookie, prompt
 * or absolute path. It calls the host tool service in-process.
 *
 * The tool service has two mutually exclusive wire protocols across DSH
 * releases. They are detected once, before any probe executes:
 *
 *   - `definitions()` present -> legacy batch. The batch API is authoritative
 *     even when `schemas()` is also present: npm 0.2.2-rc.2 ships both
 *     inventories but only implements batch execution.
 *   - no `definitions()`, `schemas()` present -> direct single-call API.
 *   - neither -> unknown capability, which is invalid evidence. No probe is
 *     executed and no inventory is synthesized from the requested tool names.
 *
 * A transport failure is terminal for that probe. The probe never retries with
 * the other protocol, because a failed execution may already have side effects.
 */
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const NAME = "auto-upgrade-host-probe";
const REQUEST_ENV = "DSH_AU_HOST_PROBE_REQUEST";
const DEFAULT_WAIT_MS = 30000;

const SECRET_KEY = String.raw`"(?:token|cookie|authorization|secret|password|api[_-]?key|access[_-]?token)"\s*:\s*`;
const SECRET_WORD = String.raw`token|cookie|authorization|secret|password|api[_-]?key|access[_-]?token`;

function optional(object, name) {
  return object && Object.prototype.hasOwnProperty.call(object, name) ? object[name] : undefined;
}

/**
 * Remove credentials and absolute paths from anything that can reach a report.
 * Order matters: JSON secret pairs first (their quoted value would otherwise be
 * mistaken for a plain token), then scheme headers, then bare key/value pairs,
 * then path shapes.
 */
function safeText(value) {
  let text = String(value ?? "");
  text = text.replace(
    new RegExp(`(${SECRET_KEY})"[^"]*"`, "gi"),
    '$1"<redacted>"',
  );
  text = text.replace(
    /\bAuthorization\s*:\s*(?:Bearer|Basic|Token)\s+[A-Za-z0-9._~+/=-]+/gi,
    "Authorization: <redacted>",
  );
  text = text.replace(/\bBearer\s+[A-Za-z0-9._~+/=-]+/gi, "Bearer <redacted>");
  text = text.replace(
    new RegExp(String.raw`\b(${SECRET_WORD})\s*[=:]\s*[^\s"',;]+`, "gi"),
    "$1=<redacted>",
  );
  text = text.replace(/\\\\[^\s"']+/g, "<path>");
  text = text.replace(/[A-Za-z]:[\\/][^\s"']+/g, "<path>");
  text = text.replace(
    /(^|[\s"'(=:])((?:\/(?:[A-Za-z0-9._-]+\/)+[A-Za-z0-9._-]+))/g,
    (_match, prefix) => `${prefix}<path>`,
  );
  return text.slice(0, 500);
}

function writeJsonAtomic(path, value) {
  const temporary = join(dirname(path), `.${Date.now()}-${process.pid}.tmp`);
  writeFileSync(temporary, `${JSON.stringify(value, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
  renameSync(temporary, path);
}

function loadRequest() {
  const path = process.env[REQUEST_ENV];
  if (!path || path.trim() === "") return null;
  if (!existsSync(path)) throw new Error("host probe request is missing");
  const request = JSON.parse(readFileSync(path, "utf8"));
  if (!request || request.schemaVersion !== 1) throw new Error("host probe request has an unsupported schemaVersion");
  if (!Array.isArray(request.probes) || request.probes.length === 0) throw new Error("host probe request has no probes");
  if (!request.outPath || !request.scene || !request.hostIdentity || !request.candidateHash) {
    throw new Error("host probe request is incomplete");
  }
  return request;
}

/** Choose one wire protocol before executing anything. */
function detectTransport(tools) {
  if (tools && typeof tools.definitions === "function") return "legacy";
  if (tools && typeof tools.schemas === "function") return "direct";
  return "unknown";
}

function inventoryCall(transport) {
  return transport === "legacy" ? "definitions" : "schemas";
}

function entryName(transport, entry) {
  if (transport === "legacy") {
    return String(entry?.function?.name ?? entry?.name ?? "");
  }
  return String(entry?.name ?? "");
}

function readInventory(transport, tools) {
  const method = inventoryCall(transport);
  if (!tools || typeof tools[method] !== "function") {
    throw new Error(`tool service does not expose ${method}()`);
  }
  const entries = tools[method]();
  if (!Array.isArray(entries)) throw new Error(`tool service ${method}() did not return an array`);
  return [...new Set(entries.map((entry) => entryName(transport, entry)).filter(Boolean))].sort();
}

function toolNames(transport, tools) {
  try {
    return readInventory(transport, tools);
  } catch {
    return [];
  }
}

function resultShape(result) {
  const content = Array.isArray(result?.content) ? result.content : [];
  return content.map((block) => ({
    type: String(block?.type ?? "unknown"),
    text: typeof block?.text === "string" ? "string" : typeof block?.text,
  }));
}

function firstText(result) {
  const content = Array.isArray(result?.content) ? result.content : [];
  const block = content.find((item) => item && typeof item.text === "string");
  return block ? block.text : "";
}

function errorText(result, fallback) {
  const nested = result?.error;
  if (nested && typeof nested === "object" && typeof nested.message === "string" && nested.message !== "") {
    return nested.message;
  }
  if (typeof nested === "string" && nested !== "") return nested;
  const text = firstText(result);
  return text !== "" ? text : fallback;
}

async function waitForTools(transport, tools, wanted, deadline) {
  let names = toolNames(transport, tools);
  while (Date.now() < deadline) {
    if (names.length > 0 && wanted.every((name) => names.includes(name))) return names;
    await new Promise((resolve) => setTimeout(resolve, 100));
    names = toolNames(transport, tools);
  }
  return names;
}

async function createProbeAgent(ctx) {
  if (typeof ctx.get !== "function") return null;
  const agents = ctx.get("agents");
  const defaults = ctx.get("agentDefaultModel");
  if (!agents || !defaults) return null;
  const selection = defaults.currentSelection();
  const handle = await agents.create({
    sessionId: `session-probe-${randomUUID()}`,
    meta: { cwd: process.cwd() },
    agentOptions: { provider: selection.provider, model: selection.model },
    setup() {},
  });
  return handle;
}

function bounded(promise, timeoutMs, label) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(new Error(`${label} timed out after ${timeoutMs}ms`));
    }, timeoutMs);
    Promise.resolve(promise).then(
      (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      (error) => {
        clearTimeout(timer);
        reject(error);
      },
    );
  });
}

async function executeLegacy(ctx, probe, call, timeoutMs, agent) {
  const batch = await bounded(
    ctx.tools.execute({
      calls: [call],
      signal: AbortSignal.timeout(timeoutMs),
      ...(agent === null ? {} : { agent }),
    }),
    timeoutMs,
    "legacy tool execution",
  );
  const results = Array.isArray(batch?.results) ? batch.results : [];
  const outcome = results.find((item) => String(item?.callId) === call.id) ?? results[0];
  if (!outcome || !Object.prototype.hasOwnProperty.call(outcome, "result")) {
    return { ok: false, error: "tool execution returned no result", result: null };
  }
  const result = outcome.result;
  const ok = Boolean(result) && !result.isError;
  return {
    ok,
    error: ok ? null : safeText(errorText(result, "tool reported an error")),
    result: resultShape(result),
  };
}

async function executeDirect(ctx, probe, timeoutMs, agent) {
  const result = await bounded(
    ctx.tools.execute({
      callId: String(probe.id ?? randomUUID()),
      name: String(probe.tool),
      arguments: probe.arguments && typeof probe.arguments === "object" ? probe.arguments : {},
      signal: AbortSignal.timeout(timeoutMs),
      ...(agent === null ? {} : { agent }),
    }),
    timeoutMs,
    "tool execution",
  );
  const ok = Boolean(result) && !result.isError;
  return {
    ok,
    error: ok ? null : safeText(errorText(result, "tool reported an error")),
    result: resultShape(result),
  };
}

async function executeProbe(ctx, probe, timeoutMs, agent, transport) {
  const started = Date.now();
  const id = String(probe.id);
  const tool = String(probe.tool);
  const call = {
    type: "tool-call",
    id,
    name: tool,
    arguments: JSON.stringify(probe.arguments ?? {}),
  };
  try {
    const outcome = transport === "legacy"
      ? await executeLegacy(ctx, probe, call, timeoutMs, agent)
      : await executeDirect(ctx, probe, timeoutMs, agent);
    return {
      id,
      tool,
      ok: outcome.ok,
      error: outcome.error,
      result: outcome.result,
      durationMs: Date.now() - started,
    };
  } catch (error) {
    return {
      id,
      tool,
      ok: false,
      error: safeText(error?.message ?? error),
      result: null,
      durationMs: Date.now() - started,
    };
  }
}

function invalidReport(request, error) {
  return {
    schemaVersion: 1,
    scene: String(request.scene),
    hostIdentity: String(request.hostIdentity),
    candidateHash: String(request.candidateHash),
    transport: "invalid",
    tools: [],
    probes: [],
    error: safeText(error),
  };
}

async function run(ctx, request) {
  // A host that exposes the agent registry must provide a scoped agent; falling
  // back to the root context would probe a different runtime. Contexts without
  // the registry are the legacy single-context harness used by older hosts.
  const isolationRequested = typeof ctx.get === "function";
  let agentHandle = null;
  try {
    agentHandle = await createProbeAgent(ctx);
  } catch (error) {
    const detail = safeText(error?.message ?? error);
    process.stderr.write(`auto-upgrade host probe agent unavailable: ${detail}\n`);
    writeJsonAtomic(
      request.outPath,
      invalidReport(request, `probe agent isolation unavailable: ${detail}`),
    );
    return;
  }
  const agent = agentHandle?.agent ?? null;
  if (agent === null && isolationRequested) {
    await agentHandle?.dispose().catch(() => {});
    writeJsonAtomic(
      request.outPath,
      invalidReport(request, "probe agent isolation unavailable: the host returned no scoped probe context"),
    );
    return;
  }
  const definitionCtx = agent?.ctx ?? ctx;
  const definitionTools = definitionCtx?.tools ?? null;
  if (definitionTools === null) {
    await agentHandle?.dispose().catch(() => {});
    writeJsonAtomic(
      request.outPath,
      invalidReport(request, "probe agent isolation unavailable: the scoped context exposes no tool service"),
    );
    return;
  }
  const transport = detectTransport(definitionTools);
  const deadline = Date.now() + Number(request.waitMs || DEFAULT_WAIT_MS);
  const timeoutMs = Math.max(1, Number(request.probeTimeoutMs || 30000));
  try {
    if (transport === "unknown") {
      writeJsonAtomic(
        request.outPath,
        invalidReport(request, "tool transport capability is unknown: the service exposes neither definitions() nor schemas()"),
      );
      return;
    }
    const inventoryTools = definitionTools;
    const wanted = [...new Set(request.probes.map((probe) => String(probe.tool)))];
    let names;
    try {
      names = await waitForTools(transport, inventoryTools, wanted, deadline);
    } catch (error) {
      writeJsonAtomic(
        request.outPath,
        invalidReport(request, `tool inventory is unavailable: ${safeText(error?.message ?? error)}`),
      );
      return;
    }
    if (!Array.isArray(names) || names.length === 0) {
      writeJsonAtomic(request.outPath, invalidReport(request, "tool inventory is empty"));
      return;
    }
    const probes = [];
    for (const probe of request.probes) {
      const tool = String(probe.tool);
      if (!names.includes(tool)) {
        // A missing definition is authoritative only because an inventory was
        // actually available. Never synthesize an inventory from the request.
        probes.push({
          id: String(probe.id),
          tool,
          ok: false,
          error: "tool does not exist in this host",
          result: null,
          durationMs: 0,
        });
        continue;
      }
      probes.push(await executeProbe(ctx, probe, timeoutMs, agent, transport));
    }
    writeJsonAtomic(request.outPath, {
      schemaVersion: 1,
      scene: String(request.scene),
      hostIdentity: String(request.hostIdentity),
      candidateHash: String(request.candidateHash),
      transport,
      tools: names,
      probes,
    });
  } catch (error) {
    writeJsonAtomic(request.outPath, invalidReport(request, error?.message ?? error));
  } finally {
    if (agentHandle !== null) await agentHandle.dispose().catch(() => {});
  }
}

/** Cordis plugin name. */
export { NAME };
export const name = NAME;
/** Only the tool service is consumed; no lifecycle hook, service or UI is added. */
export const inject = ["tools"];

/** Run one scene when the transaction supplied a request file. */
export function apply(ctx) {
  let request;
  try {
    request = loadRequest();
  } catch (error) {
    process.stderr.write(`auto-upgrade host probe: ${safeText(error?.message ?? error)}\n`);
    return;
  }
  if (!request) return;
  // `apply` runs before Cordis commits this plugin's fiber. Defer one turn so
  // the injected `tools` service resolves through the active fiber rather than
  // throwing "cannot get required service ... in inactive context".
  const start = () => run(ctx, request).catch((error) => {
    try {
      writeJsonAtomic(request.outPath, invalidReport(request, error?.message ?? error));
    } catch {
      process.stderr.write(`auto-upgrade host probe failed: ${safeText(error?.message ?? error)}\n`);
    }
  });
  setTimeout(start, 0);
}
