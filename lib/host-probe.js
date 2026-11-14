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
 * or absolute path. It calls `ctx.tools.execute` in-process, which is the only
 * stable tool transport exposed by the host.
 */
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const NAME = "auto-upgrade-host-probe";
const REQUEST_ENV = "DSH_AU_HOST_PROBE_REQUEST";
const DEFAULT_WAIT_MS = 30000;

function optional(object, name) {
  return object && Object.prototype.hasOwnProperty.call(object, name) ? object[name] : undefined;
}

function safeText(value) {
  const text = String(value ?? "");
  return text
    .replace(/\b(?:token|cookie|authorization|secret|password)\s*[=:]\s*\S+/gi, "<redacted>")
    .replace(/[A-Za-z]:\\[^\s"']+/g, "<path>")
    .slice(0, 500);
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

function toolNames(ctx) {
  try {
    const definitions = ctx.tools.definitions();
    return (Array.isArray(definitions) ? definitions : []).map((entry) => String(entry?.name ?? "")).filter(Boolean).sort();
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

async function waitForTools(ctx, wanted, deadline) {
  while (Date.now() < deadline) {
    const names = toolNames(ctx);
    if (wanted.every((name) => names.includes(name))) return names;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  return toolNames(ctx);
}

async function executeProbe(ctx, probe, timeoutMs) {
  const started = Date.now();
  const call = {
    type: "tool-call",
    id: String(probe.id),
    name: String(probe.tool),
    arguments: JSON.stringify(probe.arguments ?? {}),
  };
  try {
    const batch = await ctx.tools.execute({
      calls: [call],
      signal: AbortSignal.timeout(timeoutMs),
    });
    const outcome = Array.isArray(batch?.results) ? batch.results.find((item) => String(item?.callId) === call.id) ?? batch.results[0] : null;
    const result = outcome?.result;
    const errorText = result?.isError ? firstText(result) : "";
    return {
      id: call.id,
      tool: call.name,
      ok: Boolean(result) && !result.isError,
      error: errorText ? safeText(errorText) : null,
      result: resultShape(result),
      durationMs: Date.now() - started,
    };
  } catch (error) {
    return {
      id: call.id,
      tool: call.name,
      ok: false,
      error: safeText(error?.message ?? error),
      result: null,
      durationMs: Date.now() - started,
    };
  }
}

async function run(ctx, request) {
  const wanted = [...new Set(request.probes.map((probe) => String(probe.tool)))];
  const deadline = Date.now() + Number(request.waitMs || DEFAULT_WAIT_MS);
  const names = await waitForTools(ctx, wanted, deadline);
  const probes = [];
  const timeoutMs = Number(request.probeTimeoutMs || 30000);
  for (const probe of request.probes) {
    // An unscoped deployment root may not expose session-visible definitions yet.
    // If definitions are present, a missing name is authoritative. If they are
    // empty, execute anyway so the executor can report a genuine absence.
    if (names.length > 0 && !names.includes(String(probe.tool))) {
      probes.push({
        id: String(probe.id),
        tool: String(probe.tool),
        ok: false,
        error: "tool does not exist in this host",
        result: null,
        durationMs: 0,
      });
      continue;
    }
    probes.push(await executeProbe(ctx, probe, timeoutMs));
  }
  const reportedTools = names.length > 0 ? names : [...new Set(request.probes.map((probe) => String(probe.tool)))].sort();
  writeJsonAtomic(request.outPath, {
    schemaVersion: 1,
    scene: String(request.scene),
    hostIdentity: String(request.hostIdentity),
    candidateHash: String(request.candidateHash),
    tools: reportedTools,
    probes,
  });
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
  run(ctx, request).catch((error) => {
    try {
      writeJsonAtomic(request.outPath, {
        schemaVersion: 1,
        scene: String(request.scene),
        hostIdentity: String(request.hostIdentity),
        candidateHash: String(request.candidateHash),
        tools: toolNames(ctx),
        probes: [],
        error: safeText(error?.message ?? error),
      });
    } catch {
      process.stderr.write(`auto-upgrade host probe failed: ${safeText(error?.message ?? error)}\n`);
    }
  });
}
