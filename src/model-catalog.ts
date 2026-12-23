import { readdir, readFile, rename, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { PATHS } from "./config.ts";
import { claudeBin, codexBin } from "./tmux.ts";
import { isEffortLevel } from "./session-effort.ts";

export type AgentModelCatalog = {
  version: string | null;
  defaultModel: string;
  models: string[];
  // Reasoning levels each model accepts, keyed by model id. [] = the model has
  // no effort control (Claude Haiku). A model missing from the map is unknown;
  // clients then fall back to the CLI's usual levels.
  efforts: Record<string, string[]>;
};

export type ModelCatalogResponse = {
  agents: {
    claude: AgentModelCatalog;
    codex: AgentModelCatalog;
  };
};

export const BUNDLED_MODEL_CATALOG: ModelCatalogResponse = {
  agents: {
    claude: {
      version: null,
      // Claude Code resolves these aliases against its installed catalog, so
      // they stay usable on hosts that predate GET /api/models.
      defaultModel: "opus",
      models: ["opus", "fable", "sonnet", "haiku"],
      efforts: {},
    },
    codex: {
      version: null,
      // Current default plus compatibility choices for offline discovery.
      defaultModel: "gpt-6.1-sol",
      models: ["gpt-6.1-sol", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna"],
      efforts: {},
    },
  },
};

const MODEL_ID_RE = /^[A-Za-z0-9_.:-]{1,80}$/;

export function isSafeModelId(value: unknown): value is string {
  return typeof value === "string" && MODEL_ID_RE.test(value);
}

function uniqueSafeModels(values: unknown[]): string[] {
  return [...new Set(values.filter(isSafeModelId))];
}

function uniqueEfforts(values: unknown[]): string[] {
  return [...new Set(values.filter(isEffortLevel))];
}

export function parseClaudeCatalog(raw: string, version: string | null): AgentModelCatalog | null {
  try {
    const parsed = JSON.parse(raw) as {
      catalog?: {
        config?: { models?: Array<{
          id?: unknown;
          section?: unknown;
          thinking?: { type?: unknown; effort_options?: Array<{ id?: unknown }> };
        }> };
        state?: { model?: unknown };
      };
    };
    const entries = parsed.catalog?.config?.models;
    if (!Array.isArray(entries)) return null;
    const main = entries.filter(entry => entry?.section === "main");
    const models = uniqueSafeModels(main.map(entry => entry?.id));
    if (models.length === 0) return null;
    const stateModel = parsed.catalog?.state?.model;
    const defaultModel = isSafeModelId(stateModel) && models.includes(stateModel)
      ? stateModel
      : models[0]!;
    const efforts: Record<string, string[]> = {};
    for (const entry of main) {
      if (!isSafeModelId(entry?.id) || entry.id in efforts || !entry.thinking) continue;
      // `{ type: "none" }` (Haiku) is a real "no effort control", not unknown.
      const options = Array.isArray(entry.thinking.effort_options) ? entry.thinking.effort_options : [];
      efforts[entry.id] = uniqueEfforts(options.map(option => option?.id));
    }
    return { version, defaultModel, models, efforts };
  } catch {
    return null;
  }
}

export function parseCodexModelListOutput(raw: string, version: string | null, configuredModel?: unknown): AgentModelCatalog | null {
  let response: {
    id?: unknown;
    result?: { data?: Array<{
      model?: unknown;
      hidden?: unknown;
      isDefault?: unknown;
      supportedReasoningEfforts?: Array<{ reasoningEffort?: unknown }>;
    }> };
  } | null = null;
  for (const line of raw.split("\n")) {
    try {
      const candidate = JSON.parse(line);
      if (candidate?.id === 2 && Array.isArray(candidate?.result?.data)) response = candidate;
    } catch {
      // App-server stderr/config warnings are not protocol responses.
    }
  }
  const entries = response?.result?.data;
  if (!entries) return null;
  const visible = entries.filter(entry => entry?.hidden !== true && isSafeModelId(entry?.model));
  const models = uniqueSafeModels(visible.map(entry => entry.model));
  if (models.length === 0) return null;
  const providerDefault = visible.find(entry => entry.isDefault === true)?.model;
  const defaultModel = isSafeModelId(configuredModel) ? configuredModel
    : isSafeModelId(providerDefault) && models.includes(providerDefault)
    ? providerDefault
    : models[0]!;
  const efforts: Record<string, string[]> = {};
  for (const entry of visible) {
    const model = entry.model as string;
    if (model in efforts || !Array.isArray(entry.supportedReasoningEfforts)) continue;
    efforts[model] = uniqueEfforts(entry.supportedReasoningEfforts.map(option => option?.reasoningEffort));
  }
  return { version, defaultModel, models, efforts };
}

export function mergeWithBundledFallbacks(discovered: {
  claude: AgentModelCatalog | null;
  codex: AgentModelCatalog | null;
}): ModelCatalogResponse {
  return {
    agents: {
      claude: discovered.claude ?? BUNDLED_MODEL_CATALOG.agents.claude,
      codex: discovered.codex ?? BUNDLED_MODEL_CATALOG.agents.codex,
    },
  };
}

/** Resolve aliases/defaults exactly as the shared native selectors do. */
export function catalogEfforts(catalog: AgentModelCatalog, agent: "claude" | "codex", model?: string | null): string[] | undefined {
  const effective = model || catalog.defaultModel;
  const exact = catalog.efforts[effective];
  if (exact) return exact;
  if (agent === "claude") {
    const family = ["opus", "sonnet", "haiku", "fable"].find(value => effective.toLowerCase().includes(value));
    const match = family && catalog.models.find(value => value.toLowerCase().includes(family) && catalog.efforts[value] != null);
    if (match) return catalog.efforts[match];
  }
  return undefined;
}

// Last successful discovery per agent, persisted so a failed discovery (a codex
// app-server that misses its deadline) serves the host's real list instead of
// the compiled one. Clients save whatever this endpoint answers, so a single
// fallback to the compiled gpt-5.6 list would otherwise spread to every phone.
export type LastGoodModelCatalog = Partial<Record<"claude" | "codex", AgentModelCatalog>>;

export function resolveModelCatalog(
  discovered: { claude: AgentModelCatalog | null; codex: AgentModelCatalog | null },
  lastGood: LastGoodModelCatalog,
): { catalog: ModelCatalogResponse; lastGood: LastGoodModelCatalog } {
  const claude = discovered.claude ?? lastGood.claude ?? null;
  const codex = discovered.codex ?? lastGood.codex ?? null;
  const next: LastGoodModelCatalog = {};
  if (claude) next.claude = claude;
  if (codex) next.codex = codex;
  return { catalog: mergeWithBundledFallbacks({ claude, codex }), lastGood: next };
}

function sanitizeAgentCatalog(value: unknown): AgentModelCatalog | null {
  if (!value || typeof value !== "object") return null;
  const raw = value as { version?: unknown; defaultModel?: unknown; models?: unknown; efforts?: unknown };
  const models = Array.isArray(raw.models) ? uniqueSafeModels(raw.models) : [];
  if (models.length === 0) return null;
  const defaultModel = isSafeModelId(raw.defaultModel)
    ? raw.defaultModel
    : models[0]!;
  const efforts: Record<string, string[]> = {};
  if (raw.efforts && typeof raw.efforts === "object") {
    for (const [model, levels] of Object.entries(raw.efforts as Record<string, unknown>)) {
      if (models.includes(model) && Array.isArray(levels)) efforts[model] = uniqueEfforts(levels);
    }
  }
  return { version: typeof raw.version === "string" ? raw.version : null, defaultModel, models, efforts };
}

export function parseLastGoodCatalog(raw: string): LastGoodModelCatalog {
  let parsed: Record<string, unknown>;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return {};
  }
  const out: LastGoodModelCatalog = {};
  for (const agent of ["claude", "codex"] as const) {
    const catalog = sanitizeAgentCatalog(parsed?.[agent]);
    if (catalog) out[agent] = catalog;
  }
  return out;
}

export async function readLastGoodCatalog(path: string): Promise<LastGoodModelCatalog> {
  try {
    return parseLastGoodCatalog(await readFile(path, "utf8"));
  } catch {
    return {};
  }
}

export async function writeLastGoodCatalog(path: string, value: LastGoodModelCatalog): Promise<void> {
  const tmp = `${path}.${process.pid}.tmp`;
  await writeFile(tmp, JSON.stringify(value, null, 2) + "\n");
  await rename(tmp, path);
}

function lastGoodCatalogPath(): string {
  return join(PATHS.data, "model-catalog.json");
}

async function executableVersion(bin: string, pattern: RegExp): Promise<string | null> {
  try {
    const proc = Bun.spawn([bin, "--version"], { stdout: "pipe", stderr: "ignore" });
    const output = await new Response(proc.stdout).text();
    if (await proc.exited !== 0) return null;
    return output.match(pattern)?.[1] ?? null;
  } catch {
    return null;
  }
}

async function discoverClaudeModels(): Promise<AgentModelCatalog | null> {
  const version = await executableVersion(claudeBin(), /\b(\d+\.\d+\.\d+)\b/);
  const cacheDir = join(process.env.HOME ?? homedir(), ".claude", "cache", "model-catalog");
  try {
    const candidates: Array<{ fetchedAt: number; raw: string }> = [];
    for (const entry of await readdir(cacheDir, { withFileTypes: true })) {
      if (!entry.isFile() || !entry.name.endsWith(".json")) continue;
      const raw = await readFile(join(cacheDir, entry.name), "utf8");
      try {
        const fetchedAt = Number((JSON.parse(raw) as { fetchedAt?: unknown }).fetchedAt ?? 0);
        candidates.push({ fetchedAt: Number.isFinite(fetchedAt) ? fetchedAt : 0, raw });
      } catch {
        // Ignore corrupt/partially replaced cache files.
      }
    }
    candidates.sort((a, b) => b.fetchedAt - a.fetchedAt);
    for (const candidate of candidates) {
      const parsed = parseClaudeCatalog(candidate.raw, version);
      if (parsed) return parsed;
    }
  } catch {
    // Missing cache is expected on a fresh or signed-out Claude Code install.
  }
  return null;
}

async function readProtocolLine(
  reader: { read: () => Promise<{ done: boolean; value?: Uint8Array }> },
  state: { buffer: string },
  predicate: (value: unknown) => boolean,
  deadline: number,
): Promise<unknown> {
  const decoder = new TextDecoder();
  while (Date.now() < deadline) {
    let newline = state.buffer.indexOf("\n");
    while (newline >= 0) {
      const line = state.buffer.slice(0, newline);
      state.buffer = state.buffer.slice(newline + 1);
      try {
        const parsed = JSON.parse(line);
        if (predicate(parsed)) return parsed;
      } catch {}
      newline = state.buffer.indexOf("\n");
    }
    const remaining = Math.max(1, deadline - Date.now());
    const chunk = await Promise.race([
      reader.read(),
      Bun.sleep(remaining).then(() => null),
    ]);
    if (chunk == null) throw new Error("Codex model discovery timed out");
    if (chunk.done || !chunk.value) throw new Error("Codex app-server exited before model/list");
    state.buffer += decoder.decode(chunk.value, { stream: true });
  }
  throw new Error("Codex model discovery timed out");
}

export async function discoverCodexModels(cwd?: string, options: { bin?: string; timeoutMs?: number } = {}): Promise<AgentModelCatalog | null> {
  const bin = options.bin ?? codexBin();
  const version = await executableVersion(bin, /\b(\d+\.\d+\.\d+)\b/);
  let proc: ReturnType<typeof Bun.spawn> | null = null;
  try {
    proc = Bun.spawn([bin, "app-server", "--stdio"], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "ignore",
    });
    if (!proc.stdout || typeof proc.stdout === "number"
        || !proc.stdin || typeof proc.stdin === "number") return null;
    const input = proc.stdin;
    const reader = proc.stdout.getReader();
    const state = { buffer: "" };
    const deadline = Date.now() + (options.timeoutMs ?? 15_000);
    input.write(JSON.stringify({
      id: 1,
      method: "initialize",
      params: { clientInfo: { name: "lfg-model-catalog", version: "1" }, capabilities: {} },
    }) + "\n");
    await readProtocolLine(reader, state, value => (value as { id?: unknown })?.id === 1, deadline);
    input.write(JSON.stringify({ method: "initialized" }) + "\n");
    input.write(JSON.stringify({ id: 3, method: "config/read", params: { includeLayers: false, ...(cwd ? { cwd } : {}) } }) + "\n");
    const configuration = await readProtocolLine(reader, state,
      value => (value as { id?: unknown })?.id === 3, deadline) as { error?: unknown; result?: { config?: { model?: unknown } } };
    if (configuration.error || !configuration.result?.config) return null;
    const data: unknown[] = [];
    const cursors = new Set<string>();
    let cursor: string | undefined;
    do {
      input.write(JSON.stringify({ id: 2, method: "model/list",
        params: { includeHidden: false, limit: 100, ...(cursor ? { cursor } : {}) },
      }) + "\n");
      const response = await readProtocolLine(reader, state,
        value => (value as { id?: unknown })?.id === 2, deadline,
      ) as { result?: { data?: unknown[]; nextCursor?: unknown } };
      if (!Array.isArray(response.result?.data)) return null;
      data.push(...response.result.data);
      const next = response.result.nextCursor;
      if (next != null && (typeof next !== "string" || !next || cursors.has(next))) return null;
      cursor = typeof next === "string" ? next : undefined;
      if (cursor) cursors.add(cursor);
    } while (cursor);
    return parseCodexModelListOutput(JSON.stringify({ id: 2, result: { data } }), version, configuration.result?.config?.model);
  } catch {
    return null;
  } finally {
    try {
      const input = proc?.stdin;
      if (input && typeof input !== "number") input.end();
    } catch {}
    try { proc?.kill(); } catch {}
  }
}

/** Resolve Default for an in-place switch, where the native picker needs an ID. */
export async function configuredCodexModel(cwd?: string): Promise<string | null> {
  return (await discoverCodexModels(cwd))?.defaultModel ?? null;
}

let cached: { expiresAt: number; value: ModelCatalogResponse } | null = null;
let inFlight: Promise<ModelCatalogResponse> | null = null;
let lastGood: LastGoodModelCatalog | null = null;

export async function currentModelCatalog(force = false): Promise<ModelCatalogResponse> {
  if (!force && cached && cached.expiresAt > Date.now()) return cached.value;
  if (inFlight) return inFlight;
  inFlight = (async () => {
    const [claude, codex] = await Promise.all([discoverClaudeModels(), discoverCodexModels()]);
    const path = lastGoodCatalogPath();
    const previous = lastGood ?? await readLastGoodCatalog(path);
    const resolved = resolveModelCatalog({ claude, codex }, previous);
    if (JSON.stringify(resolved.lastGood) !== JSON.stringify(previous)) {
      // Best effort: a failed write only costs the fallback after a restart.
      await writeLastGoodCatalog(path, resolved.lastGood).catch(() => {});
    }
    lastGood = resolved.lastGood;
    const value = resolved.catalog;
    cached = { expiresAt: Date.now() + 15_000, value };
    return value;
  })();
  try {
    return await inFlight;
  } finally {
    inFlight = null;
  }
}
