// Running Claude Code sessions: enumerate live `claude` processes and tail
// their on-disk transcripts (~/.claude/projects/<proj>/<sessionId>.jsonl).
import { readdir, rename } from "node:fs/promises";
import { isChatRuntimePid, isChatProviderSession, isChatProviderDirectory, isChatProviderCommand } from "./chat-claude.ts";
import { scanBack, tail } from "./transcript.ts";
import { mergeClaudeNotices, observeClaudePaneNotice } from "./claude-system-notices.ts";
import { resolveBusy, sessionTurnState } from "./session-state.ts";
import { statSync, readFileSync, existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join, basename, relative } from "node:path";
import { SessionContentIndex, watchTranscriptRoots } from "./session-content-index";
import { rankSessions, RankedSearchPager } from "./ranked-session-search";
import { tmpdir } from "node:os";
import { tmuxTargetForPid, paneTtyForTarget, capturePaneAsync } from "./tmux";
import { codexModelFromPane } from "./codex-model-state.ts";
import { codexEffortFromPane, isEffortLevel, launchFlag, liveLaunchSetting } from "./session-effort.ts";
import { listManaged, patchManaged, type ManagedSession } from "./managed";
import { isClosing } from "./closing";
import { userAssignments } from "./users";
import { PATHS } from "./config";
import {
  applyTitleOverrides,
  matchingEntries,
  parseIndexFile,
  planRefresh,
  capUserText,
  queryTerms,
  searchPreview,
  serializeIndex,
  USER_TEXT_MAX_CHARS,
  type IndexEntry,
} from "./session-index";
import { anyFreshAt, ensureLease } from "./leases";
import { ranHereAt } from "./ran-here.ts";
import { hidesCwd, normalizeExcludes } from "./hidden-dirs";
import { countClosed, createTotalCache } from "./resumable-total.ts";
import { createRolloutMemo } from "./codex-rollout-memo.ts";
import {
  flattenTitles,
  parseTitleFile,
  type TitleFile,
  type TitleRecord,
  type TitleSource,
} from "./autopilot/titles.ts";
import { homedir } from "node:os";
import { createHash } from "node:crypto";
import {
  codexDelegationSessionIds,
  lastPaneBackgroundProcessCount,
  lastPaneBusy,
} from "./activity.ts";
import {
  listSubagentSessions,
  runningBackgroundProcessCounts as claudeBackgroundProcessCounts,
  withChildSessionActivity,
  withSessionWorkActivity,
  type SubagentSession,
} from "./subagents.ts";
import {
  codexSubagentTranscriptFor,
  listCodexSubagentSessions,
  type CodexSubagentThread,
} from "./codex-subagents.ts";
import {
  listProcs,
  cwdOf,
  openCodexRolloutPaths,
  primeCwds,
  primeOpenCodexRollouts,
  primeProcSnapshot,
  startTimeMsOf,
  procStartMatches,
  ttyOf,
} from "./procinfo";

const HOME = process.env.HOME ?? homedir();
const PROJECTS_DIR = join(HOME, ".claude", "projects");
const TITLE_MAX = 72;
const CODEX_PROMPT_READ_BYTES = 1024 * 1024;
const COMPACTING_CONVERSATION_TEXT = "Compacting conversation";

function claudeProjectsDir(): string {
  return process.env.LFG_CLAUDE_PROJECTS_DIR ?? PROJECTS_DIR;
}

function codexSessionsDir(): string {
  return process.env.LFG_CODEX_SESSIONS_DIR
    ?? join(process.env.HOME ?? homedir(), ".codex", "sessions");
}

export type SessionMsg = {
  // Stable per-line id (the transcript `uuid`). Lets the client dedup messages
  // that the live stream legitimately re-sends — e.g. the 40-message backlog
  // replayed on every EventSource reconnect — instead of re-rendering the
  // whole chunk again.
  id: string | null;
  role: string;
  kind: "text" | "thinking" | "tool_use" | "tool_result" | "system_notice" | "memory_citation";
  text: string;
  ts: number | null;
  // True only for a genuine upstream API-error turn (Claude Code stamps the
  // transcript line with `isApiErrorMessage: true` — e.g. a 400 credit-balance
  // block, a 404/synthetic model-unavailable turn, a 429 limit). Normal
  // assistant prose that merely *quotes* such an error is NOT flagged, which is
  // exactly what lets computeStatus avoid false "build paused" banners on
  // sessions that are debugging or summarizing those errors.
  apiError?: boolean;
  // Structured error identity for an apiError turn, straight off the transcript
  // line: Claude Code writes a top-level `error` code (e.g. "authentication_failed")
  // and `apiErrorStatus` (the HTTP status). Present only on real upstream errors —
  // some isApiErrorMessage lines ("No response requested.") carry neither, and
  // those are not blocks. Prefer these over reading the English.
  errorCode?: string;
  apiErrorStatus?: number;
  // Tool rows (B11, sessions-redesign-s2). `toolUseId` is the call id and sits
  // on BOTH the call and its result, so a client can pair them; `tool` names a
  // Claude call and what it acts on; `isError` marks a Claude result that
  // failed. Display text is unchanged — older clients ignore these.
  toolUseId?: string;
  tool?: { name: string; target?: string };
  isError?: boolean;
};

const TOOL_TARGET_MAX = 240;

/** What a Claude tool call acts on, in one line: the command, file, pattern,
 *  URL, query or agent description. Undefined when there is nothing to name. */
export function toolTarget(name: string, input: unknown): string | undefined {
  if (!input || typeof input !== "object" || Array.isArray(input)) return undefined;
  const o = input as Record<string, unknown>;
  const pick = (...keys: string[]) => {
    for (const k of keys) if (typeof o[k] === "string") return o[k] as string;
    return undefined;
  };
  let raw: string | undefined;
  switch (name) {
    case "Bash": raw = pick("command"); break;
    case "Read": case "Edit": case "Write": case "MultiEdit": case "NotebookRead": case "NotebookEdit":
      raw = pick("file_path", "notebook_path"); break;
    case "Grep": case "Glob": raw = pick("pattern"); break;
    case "WebFetch": raw = pick("url"); break;
    case "WebSearch": raw = pick("query"); break;
    case "Agent": case "Task": raw = pick("description"); break;
    default: raw = undefined;
  }
  const line = raw?.split("\n").map((l) => l.trim()).find((l) => l.length > 0);
  if (!line) return undefined;
  return line.length > TOOL_TARGET_MAX ? `${line.slice(0, TOOL_TARGET_MAX - 1)}…` : line;
}

export type Session = {
  kind?: "terminal" | "chat";
  turnOutcome?: "completed" | "failed" | "interrupted";
  suppressCompletionNotification?: boolean;
  agent: "claude" | "codex";
  // Whether LFG can send directly to the owning frontend. `external` means the
  // transcript is readable, but another app/process owns the writer; callers
  // must fork to continue without interrupting it.
  control: "direct" | "external";
  // Best-effort frontend label for product copy and diagnostics. Ownership is
  // carried separately in `control` so behavior never depends on this label.
  source: "lfg" | "chatgpt-desktop" | "claude-desktop" | "codex-app-server" | "terminal";
  pid: number;
  cmd: string;
  cwd: string | null;
  project: string;
  title: string;
  lastUserText: string | null;
  // When the newest genuine user turn was sent (epoch ms). Clients time
  // "Working · 4m" from it; absorbed mid-turn messages don't reset it.
  lastUserAt?: number | null;
  sessionId: string | null;
  startedAt: number | null;
  transcriptPath: string | null;
  lastActivityAt: number | null;
  // Best-effort "is this session mid-turn" baseline carried on the REST list so
  // the client can correct a stale "Working" badge for sessions outside the live
  // SSE window (or whose busy delta was missed across a stream reconnect). Pane
  // sessions use the pump's recent pane scrape when available; transcript
  // freshness is only the fallback. Background Codex delegations are folded in
  // here too so every surface shares the same busy boolean.
  busy: boolean;
  // Number of native child agents currently active. Added after the parent row
  // is deduplicated; active children also promote `busy` so every consumer sees
  // the parent as working even while its own pane is idle. Claude children come
  // from transcript sidecars; Codex children come from rollout parent lineage.
  runningChildAgentCount?: number;
  // The child agents behind `runningChildAgentCount` (all statuses), present
  // only when there are any. Lets the client seed its detail view from the
  // list row instead of a per-session read that may route to a peer host whose
  // synced sidecars lag (see withSessionWorkActivity).
  childAgents?: SubagentSession[];
  // Number of SPAWNED child sessions (separate live sessions carrying this
  // session's id as `parentSessionId`) currently busy. This is context only:
  // separate sessions own their turn state and may later run unrelated work.
  runningChildSessionCount?: number;
  // Active background shell processes: Claude derives these from transcript
  // task lifecycle; Codex derives them from its live pane status.
  runningBackgroundProcessCount?: number;
  last: SessionMsg | null;
  tmuxTarget: string | null;
  // tmux session name (the `name` in `name:0.0`) when targetable, and whether
  // lfg started this session itself (registry hit) — managed sessions get a
  // clean kill-session teardown and a badge in the UI.
  tmuxName: string | null;
  managed: boolean;
  // The user this session is tagged to (by tmux name), or null if unassigned.
  assignedUser: string | null;
  // Active model as a short alias (opus/sonnet/haiku/fable), resolved from the
  // latest assistant turn in the transcript (so it reflects a mid-session
  // `/model` switch, not just the launch flag), falling back to the launch
  // `--model` arg. null when not yet known (e.g. no assistant output yet).
  model: string | null;
  // Reasoning effort the live process is running with (low/medium/high/xhigh/
  // max, plus Codex's ultra). Claude: this process's latest assistant turn,
  // else its `--effort` flag; Codex: the status footer, else the rollout's
  // turn_context. null when unknown or the model has no effort control.
  effort?: string | null;
  // Health of the session as far as the build is concerned. "ok" = running
  // normally; "blocked" = the session can't make forward progress until a
  // human acts (e.g. its model was retired/disabled, or the agent ran out of
  // API credits). Surfaced to the user as a "build paused" banner so a frozen
  // session reads as an explained pause, not a silent stall. See computeStatus.
  status: "ok" | "blocked";
  // Machine-readable reason when status === "blocked"; null when ok.
  statusReason: "model_unavailable" | "out_of_credits" | "usage_limit" | "auth_required" | "unknown" | null;
  // Human-readable one-liner for the banner (e.g. the dead model id), or null.
  statusDetail: string | null;
  // Present only for orchestrator-spawned worker sessions. Omitted for
  // untagged rows so existing clients see byte-identical JSON.
  parentSessionId?: string;
  // Present only for a scheduled task's edit chat (and the task it edits).
  purpose?: "task-edit";
  taskId?: string;
};

// Classify a session's health from the most recent assistant turn. Claude Code
// emits a "<synthetic>"-model assistant turn (not a real inference) when it
// can't run — most commonly because the selected model was retired/disabled
// ("It may not exist or you may not have access to it. Run /model…"), which
// freezes the session: every subsequent turn replays the same error. We detect
// that (and the out-of-credits 400) so the UI can explain the pause instead of
// showing a spinner forever. `liveModel` is the raw model string off the last
// assistant line ("<synthetic>" for these synthetic errors).
// `lastAssistant` is the last ASSISTANT turn, not the last message. Reading the
// last message instead was a latch in the other direction: sending into a
// wedged session made its own user row the tail, which short-circuited this
// function to "ok" and erased the very error that explained the wedge. A 403 two
// rows up is still a 403 (`.claude/diagnosis-stop-close-noop-20260806.md`).
//
// The scan is bounded by correctness, not by a window: it returns the NEWEST
// assistant turn, so a successful reply after the error clears `blocked` on its
// own. The residual case is the few seconds between submitting a prompt and the
// first assistant row of the new turn, during which a previously-errored session
// still reports blocked. That is honest — the last thing the agent actually said
// was an error — and it self-clears the moment the new turn produces output.
function computeStatus(
  lastAssistant: SessionMsg | null,
  liveModel: string | null,
): { status: "ok" | "blocked"; statusReason: Session["statusReason"]; statusDetail: string | null } {
  const last = lastAssistant;
  const text = last && last.role === "assistant" ? last.text : "";
  // Only a genuine upstream API-error turn can block the build. Claude Code
  // stamps those with `isApiErrorMessage: true` (surfaced here as last.apiError);
  // normal assistant prose that merely *quotes* an error string is not flagged.
  // Gating on this is what stops a session that's debugging / shipping a fix for
  // credit or model errors from tripping a false "build paused".
  if (!text || !last?.apiError) return { status: "ok", statusReason: null, statusDetail: null };

  const code = last.errorCode ?? null;
  const httpStatus = last.apiErrorStatus ?? null;

  // --- transient: the turn failed, the session did not ------------------
  // `server_error` is Claude Code's code for a NETWORK failure after its own
  // retries ran out: "Connection dropped (ECONNRESET)", "Connection lost
  // mid-response", "Can't reach the API server (ENOTFOUND)", "Your computer went
  // to sleep mid-response". The turn is over (turn_duration follows) and the next
  // prompt runs normally, so this is idle, not "Build paused". Grading it as an
  // unknown block parked two SleepingBeauty sessions under the paused banner for
  // a night after a VPN outage (2026-10-07) — they read as stuck, not finished.
  // Checked before the prose labels: a future wording that mentions "model" must
  // not be relabelled model_unavailable.
  if (code === "server_error") return { status: "ok", statusReason: null, statusDetail: null };

  // --- structured first -------------------------------------------------
  // Claude Code writes a machine-readable `error` code and `apiErrorStatus`.
  // Reading those beats matching English, which changes with every upstream
  // wording tweak. Observed in real transcripts: error="authentication_failed"
  // with apiErrorStatus 401/403 and text "Please run /login · API Error: 403".
  // That case matched none of the prose patterns below, so a logged-out host
  // used to report a perfectly healthy "ok" while every turn failed.
  if (code === "authentication_failed" || httpStatus === 401 || httpStatus === 403) {
    return {
      status: "blocked",
      statusReason: "auth_required",
      statusDetail: "Not signed in on the host — run /login there",
    };
  }

  // --- codex vocabulary -------------------------------------------------
  // A codex turn error carries `codex_error_info` (surfaced as errorCode) and
  // prose, never an HTTP status — deliberately: its "unexpected status 403
  // Forbidden" is an edge/HTML page from chatgpt.com, not an auth failure, and
  // must not land in the "run /login" branch above. Its two named cases map
  // onto the existing reasons so no client needs a protocol change; the detail
  // keeps codex's own sentence, which is where the reset time lives.
  const firstLine = (max: number) => text.split("\n")[0].trim().slice(0, max);
  if (code === "rate_limit" || httpStatus === 429) {
    return { status: "blocked", statusReason: "usage_limit", statusDetail: firstLine(240) };
  }
  if (code === "usage_limit_exceeded") {
    return { status: "blocked", statusReason: "out_of_credits", statusDetail: firstLine(240) };
  }
  if (/\bmodel (?:is not supported\b|requires a newer version\b)/i.test(text)) {
    return { status: "blocked", statusReason: "model_unavailable", statusDetail: firstLine(240) };
  }

  // --- prose as a labeller, never as the gate ---------------------------
  // These stay because no structured code has been observed for the model and
  // credit cases yet. They now only *label* a turn already proven to be an API
  // error; they no longer decide whether one exists.
  const modelErr =
    /issue with the selected model|may not have access to it\.?\s*run \/model|claude[\w.\s-]*is (currently )?unavailable|\bis no longer (available|supported)\b/i.test(
      text,
    );
  if (modelErr || (liveModel === "<synthetic>" && /\bmodel\b/i.test(text))) {
    const bad = text.match(/\(([^)]+)\)/)?.[1] ?? (liveModel && liveModel !== "<synthetic>" ? liveModel : null);
    return {
      status: "blocked",
      statusReason: "model_unavailable",
      statusDetail: bad ? `Model "${bad}" is unavailable` : "Selected model is unavailable",
    };
  }
  if (/credit balance is too low|"type":\s*"(credit_balance_too_low|billing_error)"/i.test(text)) {
    return { status: "blocked", statusReason: "out_of_credits", statusDetail: "Out of API credits" };
  }

  // --- unknown is a first-class state, not silence ----------------------
  // An API error we cannot name is still an API error: the session is frozen and
  // every turn replays it. Reporting "ok" here is how a new upstream wording
  // becomes an invisible outage. Surface the raw text and let the user read it.
  // Requires a structured signal: some isApiErrorMessage lines carry neither a
  // code nor a status (e.g. "No response requested.") and are not real blocks.
  if (code || httpStatus) {
    const detail = text.split("\n")[0].trim().slice(0, 160);
    return { status: "blocked", statusReason: "unknown", statusDetail: detail || "Upstream API error" };
  }

  return { status: "ok", statusReason: null, statusDetail: null };
}

// Test seam: computeStatus is private, but it is the whole of the status
// contract, so the tests drive it directly rather than standing up listSessions.
export const statusForTest = computeStatus;

// Test seam for the OTHER half of the status contract: which message
// `computeStatus` is handed. Passing the wrong one is what made a wedged session
// report healthy, and that bug is invisible to a test that calls computeStatus
// directly — it lives entirely in the selection.
export const lastAssistantForTest = (path: string) => lastAssistantMsg(path);

const UUID = /[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/;
// Whole-string variant for validating a bare id (e.g. a transcript filename).
const UUID_EXACT = new RegExp(`^${UUID.source}$`);

// Live `claude` / `codex` processes with their full command line. Platform
// details (pgrep on Linux, ps on macOS) live in ./procinfo; the include gate
// (argv[0] basename must be the tool) is identical across platforms.
function listClaudeProcs(): { pid: number; cmd: string }[] {
  return listProcs("claude").filter(p => !isChatRuntimePid(p.pid) && !isChatProviderCommand(p.cmd));
}

function listCodexProcs(): { pid: number; cmd: string }[] {
  return listProcs("codex");
}

// Authoritative pid→session map. Claude writes ~/.claude/sessions/<pid>.json
// with the LIVE sessionId. The `--resume <uuid>` in the command line is the
// *pre-resume* id (Claude continues into a fresh transcript), so it points at a
// stale file. `procStart` lets us reject a recycled pid's leftover json.
function readPidSession(
  pid: number,
): { sessionId: string; cwd: string | null; boundAt: number | null } | null {
  try {
    const raw = readFileSync(
      join(HOME, ".claude", "sessions", `${pid}.json`),
      "utf8",
    );
    const j = JSON.parse(raw) as {
      sessionId?: string;
      cwd?: string;
      procStart?: string;
      startedAt?: number;
    };
    if (!j.sessionId) return null;
    // Reject a recycled pid's leftover json: the live process's start time must
    // match the one claude stamped. Platform/encoding differences (Linux clock
    // ticks vs macOS UTC-vs-local lstart) are handled inside procStartMatches.
    if (j.procStart && !procStartMatches(pid, j.procStart)) return null;
    // `startedAt` is when this process BOUND this sessionId, which is not the
    // process start time when a running claude switches session (in-TUI
    // /resume). It is the tiebreak `resolveSessionOwners` needs, and unlike the
    // pidfile's mutable `updatedAt` it never changes for a given process — so a
    // winner picked from it cannot flap between ticks.
    return {
      sessionId: j.sessionId,
      cwd: j.cwd ?? null,
      boundAt: typeof j.startedAt === "number" ? j.startedAt : null,
    };
  } catch {
    return null;
  }
}

// Resolve a live claude pid to its sessionId via the authoritative pidfile.
// Returns null until claude has written ~/.claude/sessions/<pid>.json.
export function sessionIdForPid(pid: number): string | null {
  return readPidSession(pid)?.sessionId ?? null;
}

function projectName(cwd: string | null): string {
  if (!cwd) return "—";
  return cwd.replace(/[/.]/g, "-").replace(/^-/, "");
}

// Title overrides, keyed by sessionId (~/.lfg/session-titles.json). Each row
// carries its provenance so the autopilot can rename sessions without ever
// clobbering a name the human chose — see `src/autopilot/titles.ts` for the
// record shape and the legacy-string upgrade.
export async function readTitleRecords(): Promise<TitleFile> {
  return (await readTitleFileStrict()).records;
}

/**
 * The read that a WRITER must use.
 *
 * `readTitleRecords` degrades an unreadable file to "no overrides", which is the
 * right call for display — a corrupt file should cost a title, not a request.
 * For a read-modify-write it is catastrophic: the writer would treat the file as
 * empty and then persist only its own row, silently destroying every other
 * override. `ok: false` lets the writer abort instead.
 */
async function readTitleFileStrict(): Promise<{ records: TitleFile; ok: boolean }> {
  const f = Bun.file(PATHS.sessionTitles);
  try {
    if (!(await f.exists())) return { records: {}, ok: true }; // absent ≠ corrupt
    return { records: parseTitleFile(await f.json()), ok: true };
  } catch {
    return { records: {}, ok: false };
  }
}

/** The flat `id → title` map the session list and search index consume. */
export async function readTitleOverrides(): Promise<Record<string, string>> {
  return flattenTitles(await readTitleRecords());
}

export async function setSessionTitle(
  sessionId: string,
  title: string,
  opts: { source?: TitleSource; basis?: string } = {},
): Promise<void> {
  await updateTitleRecord(sessionId, (prev) => {
    const t = title.trim();
    if (!t) return null; // empty title clears the override
    return {
      ...prev,
      title: t.slice(0, 200),
      // Defaults to "user": the only caller that doesn't pass a source is the
      // client's rename endpoint, and a human rename must pin the title.
      source: opts.source ?? "user",
      setAt: Date.now(),
      ...(opts.basis ? { basis: opts.basis } : {}),
    };
  });
}

/** Give a new branch a display name without pinning it against autopilot. */
export async function seedForkSessionTitle(
  sessionId: string,
  sourceId: string,
  sourceTranscript?: string | null,
): Promise<string> {
  if (sessionId === sourceId) throw new Error("fork must have a distinct session ID");
  const titles = await readTitleRecords();
  if (titles[sessionId]) return titles[sessionId].title;
  const transcript = sourceTranscript ?? await resolveTranscript(sourceId);
  const sourceTitle = titles[sourceId]?.title
    || (transcript ? await firstPromptTitle(transcript) : null);
  const title = sourceTitle ? `Fork of ${sourceTitle}`.slice(0, 200) : "Forked session";
  let result = title;
  await updateTitleRecord(sessionId, (prev) => {
    // Discovery and the fork response may race with each other or a rename.
    // A seed must never restore an old title after either writer has named it.
    if (prev.title) {
      result = prev.title;
      return prev as TitleRecord;
    }
    return { title, source: "auto", setAt: Date.now(), basis: `forked from ${sourceId}` };
  });
  return result;
}

/**
 * Read-modify-write one row. `mutate` returns the next record, or null to drop
 * the row; returning the previous record unchanged is a no-op write.
 *
 * Three things protect the other rows in this file, and every one of them is
 * load-bearing because a bad write here destroys titles the human chose:
 *
 *   1. In-process serialization (`titleWriteChain`). The autopilot updates many
 *      rows in a batch while the client's rename endpoint can land at any
 *      moment; without this the two read-modify-writes lose whichever wrote
 *      first.
 *   2. ATOMIC replace (temp file + rename). `Bun.write` truncates in place, so a
 *      reader — including the OTHER process, since `lfg autopilot` and `lfg
 *      serve` both write this file and a promise chain cannot span processes —
 *      can observe a half-written file. `rename(2)` is atomic within a
 *      filesystem, so a reader sees either the old file or the new one.
 *   3. Abort on an unreadable file (2). Truncation and clobbering compound: a
 *      reader that parses a partial file falls back to `{}` and the next write
 *      persists only its own row. Refusing to write is always recoverable;
 *      writing over everything is not.
 */
let titleWriteChain: Promise<unknown> = Promise.resolve();

export function updateTitleRecord(
  sessionId: string,
  mutate: (prev: Partial<TitleRecord>) => TitleRecord | null,
): Promise<void> {
  const run = titleWriteChain.catch(() => {}).then(async () => {
    const { records: all, ok } = await readTitleFileStrict();
    if (!ok) {
      throw new Error(
        `refusing to write ${PATHS.sessionTitles}: existing file is unreadable ` +
          `(writing would drop every other title override)`,
      );
    }
    const next = mutate(all[sessionId] ?? {});
    if (next) all[sessionId] = next;
    else delete all[sessionId];
    const tmp = `${PATHS.sessionTitles}.tmp-${process.pid}`;
    await Bun.write(tmp, JSON.stringify(all, null, 2));
    await rename(tmp, PATHS.sessionTitles);
  });
  titleWriteChain = run.catch(() => {});
  return run;
}

// Claude's /resume picker titles a session by its first real user prompt; mirror
// that. Scan from the top, skipping meta rows and command/caveat wrappers
// (which start with "<"), and return the first prose line, truncated.
async function firstPromptTitle(path: string): Promise<string | null> {
  try {
    const text = await Bun.file(path).slice(0, 256 * 1024).text();
    for (const line of text.split("\n")) {
      if (!line.trim()) continue;
      let x: {
        type?: string;
        isMeta?: boolean;
        isCompactSummary?: boolean;
        message?: { content?: unknown };
      };
      try {
        x = JSON.parse(line);
      } catch {
        continue;
      }
      const cms = normalizeCodexLine(line, createCodexNormalizationState());
      const codexHuman = cms
        ?.filter((message) => message.role === "user" && message.kind === "text")
        .map((message) => message.text)
        .join("\n\n");
      if (codexHuman) {
        const t = stripConversationPrefix(codexHuman).trim().replace(/\s+/g, " ");
        if (t && !t.startsWith("<"))
          return t.length > TITLE_MAX ? t.slice(0, TITLE_MAX - 1) + "…" : t;
      }
      if (x.type !== "user" || x.isMeta || x.isCompactSummary) continue;
      const c = x.message?.content;
      let t: string | null = null;
      if (typeof c === "string") t = c;
      else if (Array.isArray(c)) {
        const p = (c as Array<{ type?: string; text?: string }>).find(
          (e) => e?.type === "text" && typeof e.text === "string",
        );
        t = p?.text ?? null;
      }
      if (!t) continue;
      t = stripHumanPrefix(t.trim().replace(/\s+/g, " "));
      if (!t || t.startsWith("<")) continue;
      return t.length > TITLE_MAX ? t.slice(0, TITLE_MAX - 1) + "…" : t;
    }
  } catch {}
  return null;
}

function candidateDirs(cwd: string): string[] {
  // claude maps cwd to a dir name by replacing path separators; try the
  // common encodings so bare sessions still resolve.
  const slash = cwd.replace(/\//g, "-");
  const dots = cwd.replace(/[/.]/g, "-");
  return [...new Set([slash, dots])];
}

async function findTranscriptById(id: string): Promise<string | null> {
  let dirs: string[];
  const projectsDir = claudeProjectsDir();
  try {
    dirs = await readdir(projectsDir);
  } catch {
    return null;
  }
  for (const d of dirs) {
    const p = join(projectsDir, d, `${id}.jsonl`);
    if (await Bun.file(p).exists()) return p;
  }
  return null;
}

async function codexRolloutFiles(): Promise<string[]> {
  const out: string[] = [];
  const root = codexSessionsDir();
  let years: string[];
  try {
    years = await readdir(root);
  } catch {
    return out;
  }
  for (const y of years) {
    let months: string[];
    try {
      months = await readdir(join(root, y));
    } catch {
      continue;
    }
    for (const m of months) {
      let days: string[];
      try {
        days = await readdir(join(root, y, m));
      } catch {
        continue;
      }
      for (const d of days) {
        let files: string[];
        try {
          files = await readdir(join(root, y, m, d));
        } catch {
          continue;
        }
        for (const f of files) {
          if (f.endsWith(".jsonl")) out.push(join(root, y, m, d, f));
        }
      }
    }
  }
  return out;
}

async function findCodexTranscriptById(id: string): Promise<string | null> {
  if (!UUID.test(id)) return null;
  for (const p of await codexRolloutFiles()) {
    if (p.includes(id)) return p;
  }
  return null;
}

export type CodexThread = {
  id: string;
  path: string;
  cwd: string | null;
  createdAt: number | null;
  fileCreatedAt?: number | null;
  updatedAt: number | null;
  /** Newest embedded record timestamp; populated only for live open rollouts. */
  lastRecordAt?: number | null;
  firstUserText: string | null;
  forkedFromId: string | null;
  parentThreadId?: string | null;
  agentPath?: string | null;
  agentNickname?: string | null;
  agentRole?: string | null;
  spawnDepth?: number | null;
};

export type SessionControl = Session["control"];
export type SessionSource = Session["source"];

export function sessionControl(tmuxTarget: string | null | undefined): SessionControl {
  return tmuxTarget ? "direct" : "external";
}

export function sessionSource(opts: {
  agent: Session["agent"];
  cmd: string;
  tmuxTarget: string | null | undefined;
  managed: boolean;
}): SessionSource {
  if (opts.managed) return "lfg";
  const command = opts.cmd.toLowerCase();
  if (opts.agent === "codex" && command.includes("/chatgpt.app/")) return "chatgpt-desktop";
  if (opts.agent === "claude" && command.includes("/claude.app/")) return "claude-desktop";
  if (opts.agent === "codex" && /\bapp-server\b/.test(command)) return "codex-app-server";
  return "terminal";
}

export function externalResumeError(
  session: Pick<Session, "control" | "source">,
): string | null {
  if (session.control !== "external") return null;
  const owner = session.source === "chatgpt-desktop"
    ? "ChatGPT Desktop"
    : session.source === "claude-desktop"
      ? "Claude Desktop"
      : session.source === "codex-app-server"
        ? "another Codex desktop client"
        : "another desktop client";
  return `session is active in ${owner}; fork it to continue in LFG`;
}

export function codexAppServerClaims<T extends Pick<CodexThread, "id" | "path">>(opts: {
  procs: Array<{ pid: number; cmd: string }>;
  threads: T[];
  openPathsByPid: ReadonlyMap<number, readonly string[]>;
  claimedIds?: ReadonlySet<string>;
}): Array<{ pid: number; cmd: string; thread: T }> {
  const threadByPath = new Map(opts.threads.map((thread) => [thread.path, thread] as const));
  const claimed = new Set(opts.claimedIds ?? []);
  const out: Array<{ pid: number; cmd: string; thread: T }> = [];
  for (const proc of opts.procs) {
    if (!/\bapp-server\b/.test(proc.cmd)) continue;
    for (const path of opts.openPathsByPid.get(proc.pid) ?? []) {
      const thread = threadByPath.get(path);
      if (!thread || claimed.has(thread.id)) continue;
      claimed.add(thread.id);
      out.push({ ...proc, thread });
    }
  }
  return out;
}

function codexSubagentThread(thread: CodexThread): CodexSubagentThread {
  return {
    id: thread.id,
    path: thread.path,
    parentThreadId: thread.parentThreadId ?? null,
    agentPath: thread.agentPath ?? null,
    agentNickname: thread.agentNickname ?? null,
    agentRole: thread.agentRole ?? null,
    spawnDepth: thread.spawnDepth ?? null,
    createdAt: thread.createdAt,
    updatedAt: thread.updatedAt,
  };
}

async function lastCodexRecordAt(path: string): Promise<number | null> {
  return scanBack(path, (line) => {
    try {
      const timestamp = (JSON.parse(line) as { timestamp?: unknown }).timestamp;
      if (typeof timestamp !== "string") return null;
      const parsed = Date.parse(timestamp);
      return Number.isFinite(parsed) ? parsed : null;
    } catch {
      return null;
    }
  }, { startBytes: 8 * 1024 });
}

type CodexRolloutHead = Pick<
  CodexThread,
  | "id"
  | "cwd"
  | "createdAt"
  | "forkedFromId"
  | "parentThreadId"
  | "agentPath"
  | "agentNickname"
  | "agentRole"
  | "spawnDepth"
>;

type CodexMetaRow = {
  type?: string;
  forked_from_id?: string;
  payload?: {
    id?: string;
    cwd?: string;
    timestamp?: string;
    forked_from_id?: string;
    parent_thread_id?: string;
    thread_source?: string;
    agent_path?: string;
    agent_nickname?: string;
    agent_role?: string;
    source?: {
      subagent?: {
        thread_spawn?: { parent_thread_id?: string; depth?: number };
      };
    };
  };
};

/** Parse a rollout's `session_meta` line. Not final while that line is unterminated. */
async function readCodexRolloutHead(
  path: string,
): Promise<{ head: CodexRolloutHead | null; final: boolean }> {
  const text = await Bun.file(path).slice(0, 128 * 1024).text();
  const nl = text.indexOf("\n");
  const complete = nl >= 0;
  const first = complete ? text.slice(0, nl) : text;
  if (!first) return { head: null, final: complete };
  let row: CodexMetaRow;
  try {
    row = JSON.parse(first) as CodexMetaRow;
  } catch {
    return { head: null, final: complete };
  }
  const id = row.payload?.id ?? path.match(UUID)?.[0] ?? null;
  if (row.type !== "session_meta" || !id) return { head: null, final: true };
  return {
    final: true,
    head: {
      id,
      cwd: row.payload?.cwd ?? null,
      createdAt: row.payload?.timestamp ? Date.parse(row.payload.timestamp) : null,
      forkedFromId: row.payload?.forked_from_id ?? row.forked_from_id ?? null,
      parentThreadId:
        row.payload?.parent_thread_id
        ?? row.payload?.source?.subagent?.thread_spawn?.parent_thread_id
        ?? null,
      agentPath: row.payload?.agent_path ?? null,
      agentNickname: row.payload?.agent_nickname ?? null,
      agentRole: row.payload?.agent_role ?? null,
      spawnDepth: row.payload?.source?.subagent?.thread_spawn?.depth ?? null,
    },
  };
}

// The header and first user message of each rollout, read once per file (see
// codex-rollout-memo.ts). Without it every call re-read about 1 GB.
const codexRolloutMemo = createRolloutMemo<CodexRolloutHead>({
  readHead: readCodexRolloutHead,
  readFirstUserText: (path) => firstUserTextFromTop(path),
  windowBytes: CODEX_PROMPT_READ_BYTES,
});

async function codexThreads(
  liveOpenPaths: ReadonlySet<string> = new Set(),
): Promise<CodexThread[]> {
  const out: CodexThread[] = [];
  const paths = await codexRolloutFiles();
  for (const path of paths) {
    try {
      let stat: ReturnType<typeof statSync>;
      try {
        stat = statSync(path);
      } catch {
        continue;
      }
      const { head, firstUserText } = await codexRolloutMemo.get(path, {
        birthtimeMs: stat.birthtimeMs,
        size: stat.size,
      });
      if (!head) continue;
      out.push({
        ...head,
        path,
        // `session_meta.payload.timestamp` is normally the rollout creation
        // time, but Codex can create an abandoned metadata-only rollout later
        // while preserving the parent TUI's original launch timestamp. Keep the
        // filesystem birth time as a second signal so that late file cannot
        // impersonate the rollout that actually appeared at process launch.
        fileCreatedAt: stat.birthtimeMs > 0 ? stat.birthtimeMs : null,
        updatedAt: stat.mtimeMs,
        // Files in the synced Codex tree can receive a fresh filesystem mtime
        // without new conversation content. For live open rollouts, carry the
        // newest embedded timestamp so binding cannot jump when sync touches an
        // older descriptor the same long-lived TUI still owns.
        lastRecordAt: liveOpenPaths.has(path) ? await lastCodexRecordAt(path) : null,
        firstUserText,
      });
    } catch {}
  }
  codexRolloutMemo.prune(new Set(paths));
  return out;
}

export async function codexSubagentsForParent(parentId: string): Promise<SubagentSession[]> {
  const threads = (await codexThreads()).map(codexSubagentThread);
  return listCodexSubagentSessions(parentId, threads);
}

export async function resolveCodexSubagentTranscript(
  parentId: string,
  childId: string,
): Promise<string | null> {
  const threads = (await codexThreads()).map(codexSubagentThread);
  return codexSubagentTranscriptFor(parentId, childId, threads);
}

function isInjectedCodexUserContext(text: string): boolean {
  const leading = text.trimStart();
  return (
    leading.startsWith("# AGENTS.md instructions") ||
    leading.startsWith("<INSTRUCTIONS>") ||
    leading.startsWith("<user_instructions>") ||
    leading.startsWith("<environment_context>")
  );
}

export async function firstUserTextFromTop(path: string): Promise<string | null> {
  let fallback: string | null = null;
  try {
    const text = await Bun.file(path).slice(0, CODEX_PROMPT_READ_BYTES).text();
    for (const line of text.split("\n")) {
      if (!line.trim()) continue;
      let x: {
        type?: string;
        payload?: {
          type?: string;
          role?: string;
          message?: string;
          content?: unknown;
        };
      };
      try {
        x = JSON.parse(line);
      } catch {
        continue;
      }
      const p = x.payload;
      if (!p) continue;
      if (x.type === "event_msg" && p.type === "user_message" && p.message?.trim()) {
        const human = codexHumanText(stripConversationPrefix(p.message.trim()));
        if (human) return human;
        continue;
      }
      if (fallback || x.type !== "response_item" || p.type !== "message" || p.role !== "user")
        continue;
      const text = codexHumanText(stripConversationPrefix(codexContentText(p.content).trim()));
      if (text && !isInjectedCodexUserContext(text)) fallback = text;
    }
  } catch {}
  return fallback;
}

function decodeBackslashOctalEscapes(text: string): string {
  return text.replace(/\\([0-7]{3})/g, (_, octal: string) =>
    String.fromCharCode(Number.parseInt(octal, 8)),
  );
}

export function codexPromptFromCmd(cmd: string): string | null {
  const m = cmd.match(/\s--\s+([\s\S]+)$/);
  return m?.[1] ? decodeBackslashOctalEscapes(m[1]).trim() || null : null;
}

function samePrompt(a: string | null, b: string | null): boolean {
  if (!a || !b) return false;
  const clean = (s: string) => s.replace(/\s+/g, " ").trim();
  return clean(a) === clean(b);
}

// How far a rollout's createdAt may precede the process startedAt and still be
// trusted as that process's session (clock skew / rollout-before-first-poll).
const CODEX_BIND_SKEW_MS = 30_000;
// For a promptless (interactive) codex, the launch rollout normally appears
// within seconds, but large restored sessions can delay the file by nearly three
// minutes. Anything created much later in the same cwd belongs to a different,
// later session and must NOT be guess-bound. Five minutes covers the observed
// 170-second restore while the filesystem-birth signal still rejects the
// metadata-only phantom created 30 minutes after launch.
const CODEX_BIND_WINDOW_MS = 5 * 60_000;

// A rollout cannot belong to a process before the file itself existed. Codex's
// embedded timestamp can retain the original TUI launch time when it emits an
// abandoned metadata-only rollout much later, so use the later of the semantic
// timestamp and the filesystem birth time for live launch binding.
function codexBindingCreatedAt(thread: CodexThread): number | null {
  const times = [thread.createdAt, thread.fileCreatedAt].filter(
    (time): time is number => time != null && Number.isFinite(time) && time > 0,
  );
  return times.length > 0 ? Math.max(...times) : null;
}

// Bind a running tmux `codex` process to its rollout transcript. Two modes:
//   1. prompt — the process was launched with an inline `-- <prompt>`; match the
//      unclaimed same-cwd thread whose first user text equals it. When two live
//      sessions launched with the same prompt, bind by rollout-created proximity
//      to the process start; only fall back to freshest write when that signal is
//      missing or tied.
//   2. promptless — an interactive `codex` / `codex --yolo` has no prompt and no
//      resume id, so it is bound to the unclaimed same-cwd thread whose createdAt
//      is nearest the process startedAt (codex writes its rollout at launch). This
//      is the ONLY binding path for an interactive codex; without it sessionId
//      stays null and the client can never load the transcript (spins forever).
// Both require createdAt >= startedAt - CODEX_BIND_SKEW_MS so a stale unrelated
// rollout in the same cwd is never guess-bound. Promptless additionally caps the
// upper bound so a newer session's rollout can't be stolen.
export function pickCodexThread(
  proc: { cwd: string | null; startedAt: number | null; prompt: string | null },
  threads: CodexThread[],
  claimed: Set<string>,
): CodexThread | null {
  const { cwd, startedAt, prompt } = proc;
  if (!cwd) return null;
  const minTime = (startedAt ?? 0) - CODEX_BIND_SKEW_MS;
  const inCwd = threads.filter(
    (t) => !t.parentThreadId && t.cwd === cwd && !claimed.has(t.id) && (codexBindingCreatedAt(t) ?? 0) >= minTime,
  );
  if (inCwd.length === 0) return null;
  if (prompt) {
    const matches = inCwd.filter((t) => samePrompt(t.firstUserText, prompt));
    if (matches.length <= 1) return matches[0] ?? null;
    return matches.sort((a, b) => {
      const aCreatedAt = codexBindingCreatedAt(a);
      const bCreatedAt = codexBindingCreatedAt(b);
      if (startedAt != null && aCreatedAt != null && bCreatedAt != null) {
        const byCreatedProximity = Math.abs(aCreatedAt - startedAt) - Math.abs(bCreatedAt - startedAt);
        if (byCreatedProximity !== 0) return byCreatedProximity;
      }
      return (b.updatedAt ?? 0) - (a.updatedAt ?? 0);
    })[0] ?? null;
  }
  // Promptless: require a real startedAt (else "nearest to 0" is meaningless) and
  // bind the thread whose createdAt is closest to launch, within the window.
  if (startedAt == null) return null;
  return (
    inCwd
      .filter((t) => (codexBindingCreatedAt(t) ?? 0) <= startedAt + CODEX_BIND_WINDOW_MS)
      .sort(
        (a, b) =>
          Math.abs((codexBindingCreatedAt(a) ?? 0) - startedAt) -
          Math.abs((codexBindingCreatedAt(b) ?? 0) - startedAt),
      )[0] ?? null
  );
}

export function pickKnownCodexThread(
  sessionId: string | null | undefined,
  threads: CodexThread[],
  claimed: Set<string>,
): CodexThread | null {
  if (!sessionId || claimed.has(sessionId)) return null;
  return threads.find((t) => t.id === sessionId && !t.parentThreadId) ?? null;
}

/**
 * Bind a Codex process to a rollout it demonstrably has open.
 *
 * Process-launch proximity is only a bootstrap fallback. A promptless TUI may
 * create its rollout more than a minute after launch, and the same long-lived
 * process can switch conversations later. In both cases a nearby same-cwd file
 * can belong to another process. Open descriptors narrow the candidates to
 * files this process actually owns; activity chooses the current one when Codex
 * retains descriptors for earlier conversations.
 */
export function pickOpenCodexThread(
  openPaths: ReadonlySet<string>,
  threads: CodexThread[],
  claimed: Set<string>,
): CodexThread | null {
  return (
    threads
      // Codex runs subagents inside the same process and holds their rollouts
      // open too. Their writes must never steal the parent's terminal binding.
      .filter((thread) => !thread.parentThreadId && openPaths.has(thread.path) && !claimed.has(thread.id))
      .sort(
        (a, b) =>
          (b.lastRecordAt ?? b.updatedAt ?? 0) - (a.lastRecordAt ?? a.updatedAt ?? 0) ||
          (codexBindingCreatedAt(b) ?? 0) - (codexBindingCreatedAt(a) ?? 0) ||
          a.id.localeCompare(b.id),
      )[0] ?? null
  );
}

export function pickCodexForkThread(
  proc: { forkedFromId: string | null; spawnedAt: number | null },
  threads: CodexThread[],
  claimed: Set<string>,
): CodexThread | null {
  const { forkedFromId, spawnedAt } = proc;
  if (!forkedFromId || spawnedAt == null) return null;
  return (
    threads
      .filter(
        (t) =>
          !t.parentThreadId && t.forkedFromId === forkedFromId &&
          !claimed.has(t.id) &&
          t.createdAt != null &&
          t.createdAt >= spawnedAt,
      )
      .sort((a, b) => (a.createdAt ?? 0) - (b.createdAt ?? 0))[0] ?? null
  );
}

// How far an unclaimed transcript may lag the freshest transcript in the same
// cwd and still be trusted as a live process's current session. A running
// `claude` writes its transcript continuously, so the session a pid is on is
// (near) the freshest file in that cwd; a much older "newest unclaimed" file is
// almost certainly a stale, unrelated session and must NOT be guess-bound.
const FALLBACK_FRESHNESS_MS = 10 * 60_000;

// How recently a transcript must have been written for the REST `busy` baseline
// to read a pane session as mid-turn. Wider than the SSE poll cadence so a brief
// pause in output (a silent tool call) doesn't flap a non-streamed session to
// idle; small enough that a finished session reliably reads idle within seconds.
// Only used for sessions NOT covered by the live SSE busy (the client overrides
// with pane-scraped busy for streamed ones), so a little slack here is harmless.
const REST_BUSY_WINDOW_MS = 12_000;

async function newestUnclaimedInCwd(
  cwd: string,
  claimed: Set<string>,
): Promise<{ path: string; id: string } | null> {
  if (isChatProviderDirectory(cwd)) return null;
  let best: { path: string; id: string; mtime: number } | null = null;
  let newestAny = 0; // freshest transcript regardless of claim status
  const projectsDir = claudeProjectsDir();
  for (const dir of candidateDirs(cwd)) {
    const abs = join(projectsDir, dir);
    let files: string[];
    try {
      files = await readdir(abs);
    } catch {
      continue;
    }
    for (const f of files) {
      if (!f.endsWith(".jsonl")) continue;
      let mtime = 0;
      try {
        mtime = statSync(join(abs, f)).mtimeMs;
      } catch {
        continue;
      }
      if (mtime > newestAny) newestAny = mtime;
      const id = f.replace(/\.jsonl$/, "");
      if (claimed.has(id)) continue;
      if (!best || mtime > best.mtime) best = { path: join(abs, f), id, mtime };
    }
  }
  if (!best) return null;
  // Don't silently bind a live pid to a stale, unrelated transcript — that
  // mis-attributes its pane (e.g. a "needs input" prompt) to the wrong session.
  if (newestAny - best.mtime > FALLBACK_FRESHNESS_MS) {
    console.warn(
      `[sessions] no confident session for cwd ${cwd}: newest unclaimed transcript ${best.id} is ${Math.round((newestAny - best.mtime) / 60000)}m staler than the freshest in this cwd — leaving unidentified`,
    );
    return null;
  }
  return { path: best.path, id: best.id };
}

// AI-SDK backed providers can persist a speaker prefix ("Human:" for Claude,
// "User:" for Codex). Strip it so cards and transcript user messages read like
// normal CLI sessions.
function stripHumanPrefix(text: string): string {
  return unwrapPastedContent(stripConversationPrefix(text));
}

// Claude Code 2.1.278+ wraps anything delivered by BRACKETED PASTE in
// `<pasted_content id="XXXX">…</pasted_content id="XXXX">` before persisting the
// turn (a prompt-injection guard — the system prompt tells the model that text
// may not be the user's own). The TUI hides the wrapper behind a
// "[Pasted text +N lines]" chip; we render the raw transcript string, so it
// leaks into the bubble.
//
// This is not an edge case here: `sendq.deliver` routes EVERY multi-line message
// through `tmuxPaste` (bracketed paste) because `send-keys -l` would submit at
// the first newline — so every multi-line message Eugene sends from the phone
// arrives wrapped. Two consequences, and the second is the one that bites:
// the wrapper shows in the transcript, AND `userTurnFromLine` drops any turn
// whose text `startsWith("<")` as Claude Code machinery, so since 2.1.278 those
// turns vanished from session titles and the user-turn digest entirely.
//
// Unwrap, don't drop — the body IS the message. Called from `stripHumanPrefix`
// so it lands ahead of that `startsWith("<")` check on every user-text path.
// The closing tag repeats the id (`</pasted_content id="c020">`); accept the
// well-formed `</pasted_content>` too in case that is corrected upstream. Text
// arrives here both raw and whitespace-collapsed (the title readers collapse
// before stripping), so the body match must not assume newlines.
const PASTED_CONTENT_BLOCK =
  /<pasted_content id="([^"]*)">([\s\S]*?)<\/pasted_content(?: id="\1")?>/g;
/** A tag left dangling by a truncated transcript window — no body to keep. */
const PASTED_CONTENT_TAG = /<\/?pasted_content(?: id="[^"]*")?>/g;

export function unwrapPastedContent(text: string): string {
  // Not `"<pasted_content"` — a window truncated mid-block can leave only the
  // CLOSING tag, which spells `</pasted_content`.
  if (!text.includes("pasted_content")) return text;
  const unwrapped = text
    .replace(PASTED_CONTENT_BLOCK, (_match, _id, body: string) => body.trim())
    .replace(PASTED_CONTENT_TAG, "");
  return unwrapped === text ? text : unwrapped.trim();
}

function stripConversationPrefix(text: string): string {
  return text.replace(/^(?:Human|User):[ \t]+/i, "");
}

// Newer Codex rollouts persist human turns only as response items. Their
// per-content provenance separates real input from injected user-role context.
// Older rollouts lack these kinds and also emit user_message events; leave
// those response items hidden so their existing event identity stays canonical.
function codexResponseUserText(payload: {
  content?: unknown;
  internal_chat_message_metadata_passthrough?: unknown;
}): string | null {
  const metadata = payload.internal_chat_message_metadata_passthrough;
  if (!metadata || typeof metadata !== "object") return null;
  const kinds = (metadata as { content_item_kinds?: unknown }).content_item_kinds;
  if (!Array.isArray(kinds) || !Array.isArray(payload.content)) return null;
  const content = payload.content.filter((_, index) => kinds[index] === "user.text");
  const text = stripConversationPrefix(codexContentText(content).trim());
  return text || null;
}

function extractText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    const parts = content
      .map((c: { type?: string; text?: string }) =>
        c?.type === "text" && typeof c.text === "string" ? c.text : "",
      )
      .filter(Boolean);
    if (parts.length) return parts.join("\n");
  }
  return "";
}

function codexContentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return (content as Array<{ type?: string; text?: string }>)
    .map((c) =>
      (c?.type === "output_text" || c?.type === "input_text" || c?.type === "text") &&
      typeof c.text === "string"
        ? c.text
        : "",
    )
    .filter(Boolean)
    .join("\n");
}

function codexOutputText(output: unknown): string {
  if (typeof output === "string") return output.trim();
  const content = codexContentText(output).trim();
  if (content) return content;
  if (output == null) return "";
  try {
    return JSON.stringify(output);
  } catch {
    return String(output);
  }
}

type CodexOutputImage = { data: string; mediaType: string };

/**
 * Image blocks returned by Codex tools are durable transcript content, not just
 * model input. Decode them to the same served temp-file store used for Claude
 * attachments so clients receive small markdown refs instead of multi-megabyte
 * data URLs on every REST/SSE refresh.
 */
function codexOutputImages(output: unknown): string[] {
  const images: CodexOutputImage[] = [];

  const dataURLImage = (raw: string): CodexOutputImage | null => {
    const match = /^data:(image\/[a-z0-9.+-]+);base64,([a-z0-9+/=\r\n]+)$/i.exec(raw);
    return match ? { mediaType: match[1].toLowerCase(), data: match[2] } : null;
  };

  const visit = (value: unknown) => {
    if (Array.isArray(value)) {
      for (const item of value) visit(item);
      return;
    }
    if (!value || typeof value !== "object") return;
    const block = value as Record<string, unknown>;
    if (block.type === "input_image" && typeof block.image_url === "string") {
      const image = dataURLImage(block.image_url);
      if (image) images.push(image);
      return;
    }
    if (block.type === "image" && typeof block.data === "string") {
      const mediaType =
        typeof block.mimeType === "string"
          ? block.mimeType
          : typeof block.media_type === "string"
            ? block.media_type
            : "image/png";
      if (mediaType.toLowerCase().startsWith("image/")) {
        images.push({ data: block.data, mediaType: mediaType.toLowerCase() });
      }
      return;
    }
    for (const child of Object.values(block)) visit(child);
  };
  visit(output);

  const paths: string[] = [];
  for (const image of images) {
    try {
      const bytes = Buffer.from(image.data, "base64");
      if (bytes.length === 0) continue;
      const hash = createHash("sha256").update(bytes).digest("hex").slice(0, 24);
      const ext = extForMediaType(image.mediaType, "image");
      const dir = join(tmpdir(), "lfg-uploads", `codex-image-${hash}`);
      const path = join(dir, `image.${ext}`);
      if (!existsSync(path)) {
        mkdirSync(dir, { recursive: true });
        writeFileSync(path, bytes);
      }
      paths.push(path);
    } catch {
      // A malformed attachment must not make the rest of the transcript vanish.
    }
  }
  return paths;
}

type CodexCallDisposition = "show-output" | "hide-output";
type CodexCallInfo = {
  disposition: CodexCallDisposition;
  tool?: string;
  startedAt?: number | null;
};

export type CodexNormalizationState = {
  cwd: string | null;
  calls: Map<string, CodexCallInfo>;
};

export function createCodexNormalizationState(): CodexNormalizationState {
  return { cwd: null, calls: new Map() };
}

function stripCodeModeEnvelope(text: string): string {
  const trimmed = text.trim();
  const match = trimmed.match(
    /^Script (?:completed|failed|running with cell ID [^\n]+)\r?\nWall time [^\n]*\r?\nOutput:\s*\r?\n?([\s\S]*)$/,
  );
  return (match?.[1] ?? trimmed).trim();
}

function parseJsonObject(source: string): Record<string, unknown> | null {
  try {
    const value = JSON.parse(source);
    return value && typeof value === "object" && !Array.isArray(value)
      ? (value as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

function readJsString(source: string, start: number): { value: string; end: number } | null {
  const quote = source[start];
  if (quote !== '"' && quote !== "'" && quote !== "`") return null;
  let value = "";
  for (let i = start + 1; i < source.length; i++) {
    const ch = source[i];
    if (ch === quote) return { value, end: i + 1 };
    if (ch !== "\\") {
      value += ch;
      continue;
    }
    const next = source[++i];
    if (next == null) return null;
    const escapes: Record<string, string> = {
      n: "\n",
      r: "\r",
      t: "\t",
      b: "\b",
      f: "\f",
      v: "\v",
      "0": "\0",
      "\\": "\\",
      '"': '"',
      "'": "'",
      "`": "`",
    };
    if (next === "u" && /^[0-9a-fA-F]{4}$/.test(source.slice(i + 1, i + 5))) {
      value += String.fromCharCode(Number.parseInt(source.slice(i + 1, i + 5), 16));
      i += 4;
    } else if (next === "x" && /^[0-9a-fA-F]{2}$/.test(source.slice(i + 1, i + 3))) {
      value += String.fromCharCode(Number.parseInt(source.slice(i + 1, i + 3), 16));
      i += 2;
    } else {
      value += escapes[next] ?? next;
    }
  }
  return null;
}

function jsStringProperty(source: string, key: string, from = 0): string | null {
  const re = new RegExp(`(?:^|[,\\s{])(?:["']?${key}["']?)\\s*:\\s*`, "g");
  re.lastIndex = from;
  const match = re.exec(source);
  if (!match) return null;
  let start = re.lastIndex;
  while (/\s/.test(source[start] ?? "")) start++;
  return readJsString(source, start)?.value ?? null;
}

function jsStringArrayVariable(source: string, name: string): string[] {
  const match = new RegExp(`(?:const|let|var)\\s+${name}\\s*=\\s*\\[`).exec(source);
  if (!match) return [];
  const values: string[] = [];
  let cursor = (match.index ?? 0) + match[0].length;
  while (cursor < source.length) {
    while (/[,\s]/.test(source[cursor] ?? "")) cursor++;
    if (source[cursor] === "]") break;
    const value = readJsString(source, cursor);
    if (!value) break;
    values.push(value.value);
    cursor = value.end;
  }
  return values;
}

type InnerCodexToolCall = { name: string; argumentSource: string; args: Record<string, unknown> | null };

function innerCodexToolCalls(source: string): InnerCodexToolCall[] {
  const calls: InnerCodexToolCall[] = [];
  const marker = "tools.";
  let cursor = 0;
  const nextMarker = (from: number): number => {
    let quote: string | null = null;
    let escaped = false;
    for (let i = from; i < source.length; i++) {
      const ch = source[i];
      if (quote) {
        if (escaped) escaped = false;
        else if (ch === "\\") escaped = true;
        else if (ch === quote) quote = null;
        continue;
      }
      if (ch === '"' || ch === "'" || ch === "`") {
        quote = ch;
        continue;
      }
      if (source.startsWith(marker, i)) return i;
    }
    return -1;
  };
  while ((cursor = nextMarker(cursor)) >= 0) {
    const nameStart = cursor + marker.length;
    const nameMatch = source.slice(nameStart).match(/^[A-Za-z0-9_]+/);
    if (!nameMatch) {
      cursor = nameStart;
      continue;
    }
    const name = nameMatch[0];
    let open = nameStart + name.length;
    while (/\s/.test(source[open] ?? "")) open++;
    if (source[open] !== "(") {
      cursor = open;
      continue;
    }
    let quote: string | null = null;
    let escaped = false;
    let depth = 1;
    let end = open + 1;
    for (; end < source.length; end++) {
      const ch = source[end];
      if (quote) {
        if (escaped) escaped = false;
        else if (ch === "\\") escaped = true;
        else if (ch === quote) quote = null;
        continue;
      }
      if (ch === '"' || ch === "'" || ch === "`") quote = ch;
      else if (ch === "(") depth++;
      else if (ch === ")" && --depth === 0) break;
    }
    const argumentSource = source.slice(open + 1, end).trim();
    calls.push({ name, argumentSource, args: parseJsonObject(argumentSource) });
    cursor = Math.max(end + 1, open + 1);
  }
  return calls;
}

function shellSegments(command: string): string[] {
  const out: string[] = [];
  let start = 0;
  let quote: string | null = null;
  let escaped = false;
  for (let i = 0; i < command.length; i++) {
    const ch = command[i];
    if (quote) {
      if (escaped) escaped = false;
      else if (ch === "\\") escaped = true;
      else if (ch === quote) quote = null;
      continue;
    }
    if (ch === '"' || ch === "'" || ch === "`") quote = ch;
    else if (ch === ";" || (ch === "&" && command[i + 1] === "&")) {
      const part = command.slice(start, i).trim();
      if (part) out.push(part);
      if (ch === "&") i++;
      start = i + 1;
    }
  }
  const tail = command.slice(start).trim();
  if (tail) out.push(tail);
  return out;
}

function unquoteShell(value: string): string {
  return value.trim().replace(/^(['"])([\s\S]*)\1$/, "$2");
}

function exploreSummary(command: string): string | null {
  const cmd = command.trim();
  let match = cmd.match(/^(?:cat|head|tail)\b[\s\S]*?\s([^\s]+)\s*$/);
  if (match) return `Read ${unquoteShell(match[1])}`;
  match = cmd.match(/^sed\b[\s\S]*?\s([^\s]+)\s*$/);
  if (match) return `Read ${unquoteShell(match[1])}`;
  if (/^rg\s+--files\b/.test(cmd)) {
    const rest = cmd.replace(/^rg\s+--files\b/, "").trim();
    return `List${rest ? ` ${rest}` : " files"}`;
  }
  if (/^ls\b/.test(cmd)) {
    const rest = cmd.replace(/^ls\b/, "").replace(/(?:^|\s)-\S+/g, "").trim();
    return `List${rest ? ` ${rest}` : " files"}`;
  }
  if (/^find\b/.test(cmd)) {
    const root = unquoteShell(cmd.match(/^find\s+([^\s]+)/)?.[1] ?? ".");
    const pattern = cmd.match(/(?:^|\s)-name\s+(['"]?)([^\s'"]+)\1/)?.[2];
    return pattern ? `Search ${pattern} in ${root}` : `Search files in ${root}`;
  }
  if (/^rg\b/.test(cmd)) {
    const withoutFlags = cmd.replace(/^rg\b/, "").replace(/^\s+(?:--?\S+\s+)*/, "").trim();
    const quoted = withoutFlags.match(/^(['"])([\s\S]*?)\1(?:\s+([\s\S]+))?$/);
    const parts = quoted
      ? { query: quoted[2], path: quoted[3] }
      : { query: withoutFlags.split(/\s+/)[0], path: withoutFlags.split(/\s+/).slice(1).join(" ") };
    return `Search ${parts.query || "text"}${parts.path ? ` in ${parts.path}` : ""}`;
  }
  return null;
}

function commandCellText(command: string): string {
  const parts = shellSegments(command);
  const explored = parts.map(exploreSummary);
  if (parts.length > 0 && explored.every((part): part is string => part != null)) {
    return `Explored\n${explored.join("\n")}`;
  }
  return `Ran\n${command.trim()}`;
}

function planCellText(source: string, args: Record<string, unknown> | null): string {
  const explanation =
    (typeof args?.explanation === "string" ? args.explanation : null) ??
    jsStringProperty(source, "explanation");
  const rows: string[] = ["Updated Plan"];
  if (explanation?.trim()) rows.push(explanation.trim());
  const structured = Array.isArray(args?.plan) ? args.plan : null;
  const plan = structured
    ? structured
        .filter((item): item is Record<string, unknown> => !!item && typeof item === "object")
        .map((item) => ({ step: item.step, status: item.status }))
    : Array.from(source.matchAll(/(?:^|[,\s{])step\s*:\s*/g)).map((match) => {
        const stepStart = (match.index ?? 0) + match[0].length;
        const step = readJsString(source, stepStart)?.value;
        const status = jsStringProperty(source, "status", stepStart);
        return { step, status };
      });
  if (plan.length === 0) rows.push("(no steps provided)");
  for (const item of plan) {
    if (typeof item.step !== "string" || !item.step.trim()) continue;
    rows.push(`${item.status === "completed" ? "✔" : "□"} ${item.step.trim()}`);
  }
  return rows.join("\n");
}

function displayCodexPath(path: string, cwd: string | null): string {
  if (!cwd || !path.startsWith("/")) return path;
  const rel = relative(cwd, path);
  return rel && !rel.startsWith("..") ? rel : path;
}

type CodexPatchChange = {
  type?: unknown;
  unified_diff?: unknown;
  content?: unknown;
  move_path?: unknown;
};

function lineCount(text: string): number {
  return text === "" ? 0 : text.split("\n").length - (text.endsWith("\n") ? 1 : 0);
}

function patchLineCounts(change: CodexPatchChange): { added: number; removed: number } {
  const type = typeof change.type === "string" ? change.type : "update";
  if (type === "add") return { added: lineCount(String(change.content ?? "")), removed: 0 };
  if (type === "delete") return { added: 0, removed: lineCount(String(change.content ?? "")) };
  const diff = typeof change.unified_diff === "string" ? change.unified_diff : "";
  let added = 0;
  let removed = 0;
  for (const line of diff.split("\n")) {
    if (line.startsWith("+") && !line.startsWith("+++")) added++;
    else if (line.startsWith("-") && !line.startsWith("---")) removed++;
  }
  return { added, removed };
}

function codexPatchChangesText(changes: unknown, cwd: string | null): string {
  if (!changes || typeof changes !== "object" || Array.isArray(changes)) return "";
  const rows: Array<{
    path: string;
    type: string;
    added: number;
    removed: number;
    detail: string;
  }> = [];
  for (const [rawPath, raw] of Object.entries(changes).sort(([a], [b]) => a.localeCompare(b))) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
    const change = raw as CodexPatchChange;
    const type = typeof change.type === "string" ? change.type : "update";
    const path = displayCodexPath(rawPath, cwd);
    const moved =
      typeof change.move_path === "string"
        ? ` → ${displayCodexPath(change.move_path, cwd)}`
        : "";
    const detail =
      typeof change.unified_diff === "string"
        ? change.unified_diff.trim()
        : typeof change.content === "string"
          ? change.content.trim()
          : "";
    const counts = patchLineCounts(change);
    rows.push({ path: `${path}${moved}`, type, ...counts, detail });
  }
  if (rows.length === 0) return "";
  const totalAdded = rows.reduce((sum, row) => sum + row.added, 0);
  const totalRemoved = rows.reduce((sum, row) => sum + row.removed, 0);
  const counts = (added: number, removed: number) => `(+${added} -${removed})`;
  const header =
    rows.length === 1
      ? `${rows[0].type === "add" ? "Added" : rows[0].type === "delete" ? "Deleted" : "Edited"} ${rows[0].path} ${counts(rows[0].added, rows[0].removed)}`
      : `Edited ${rows.length} files ${counts(totalAdded, totalRemoved)}`;
  const details = rows.map((row) => {
    const rowHeader = rows.length === 1 ? "" : `${row.path} ${counts(row.added, row.removed)}`;
    return [rowHeader, row.detail].filter(Boolean).join("\n");
  });
  const body = details.filter(Boolean).join("\n\n");
  return body ? `${header}\n${body}` : header;
}

function blockId(id: string | null, idx: number): string | null {
  if (!id) return null;
  return idx === 0 ? id : `${id}#${idx}`;
}

// File extension for an attached content block's MIME type (best-effort).
function extForMediaType(mediaType: string | undefined, blockType: string | undefined): string {
  const map: Record<string, string> = {
    "image/png": "png", "image/jpeg": "jpg", "image/jpg": "jpg", "image/gif": "gif",
    "image/webp": "webp", "image/heic": "heic", "image/bmp": "bmp", "image/tiff": "tiff",
    "application/pdf": "pdf", "text/plain": "txt", "text/markdown": "md", "text/csv": "csv",
    "application/json": "json", "application/zip": "zip",
    "video/mp4": "mp4", "video/quicktime": "mov",
  };
  const mt = (mediaType || "").toLowerCase();
  if (map[mt]) return map[mt];
  const sub = mt.split("/")[1]?.replace(/[^a-z0-9]/gi, "").slice(0, 5);
  if (sub) return sub;
  return blockType === "document" ? "pdf" : blockType === "image" ? "png" : "bin";
}

function describeInput(input: unknown): string {
  if (input == null) return "";
  if (typeof input === "string") return input;
  try {
    return JSON.stringify(input, null, 2);
  } catch {
    return String(input);
  }
}

// `SendUserFile` is the harness tool an agent calls when a file it produced IS
// the deliverable (a chart, a screenshot, a report). Rendered as a plain tool
// line it would be a blob of JSON with the paths buried inside — the one place
// the file must be tappable is the one place it wasn't. Turn the call into an
// assistant text block whose caption is prose and whose files are markdown
// references, so every client's existing media scanner surfaces them as
// attachments (image/PDF cards, inline video) with no client change.
//
// Images use image syntax on purpose: clients strip `![…](…)` from prose once
// it has become an attachment, so an image contributes no leftover text. Other
// types stay links, which read as a filename the user can also tap inline.
export function sendUserFileText(input: unknown): string | null {
  if (!input || typeof input !== "object") return null;
  const inp = input as { files?: unknown; caption?: unknown };
  if (!Array.isArray(inp.files)) return null;
  const files = inp.files.filter((f): f is string => typeof f === "string" && f.trim() !== "");
  if (files.length === 0) return null;
  const parts: string[] = [];
  const caption = typeof inp.caption === "string" ? inp.caption.trim() : "";
  if (caption) parts.push(caption);
  for (const file of files) {
    const path = file.trim();
    const name = basename(path) || path;
    const isImage = /\.(png|jpe?g|gif|webp|heic|bmp|tiff)$/i.test(path);
    // A path containing a space or a paren is only unambiguous inside
    // CommonMark's angle form — `(/a/b c.png)` is not a link destination to a
    // spec-following renderer, and a bare `)` ends the destination early. Agents
    // hand over files from directories with spaces in the name routinely.
    const angle = /[\s()]/.test(path) && !/[<>]/.test(path);
    const dest = angle ? `<${path}>` : path;
    parts.push(`${isImage ? "!" : ""}[${name}](${dest})`);
  }
  return parts.join("\n\n");
}

// True for the `tool_result` turn that answers a `SendUserFile` call. Claude
// Code stamps the structured delivery record on the line, so this keys off that
// shape rather than the result prose. The result only restates the paths and
// their upload uuids directly beneath the attachments we just rendered, so it
// is dropped as duplicate noise.
function isSendUserFileResult(toolUseResult: unknown): boolean {
  if (!toolUseResult || typeof toolUseResult !== "object") return false;
  const r = toolUseResult as { attachments?: unknown };
  if (!Array.isArray(r.attachments) || r.attachments.length === 0) return false;
  return r.attachments.every(
    (a) => !!a && typeof a === "object" && typeof (a as { path?: unknown }).path === "string",
  );
}

function codexLineId(
  x: { timestamp?: string; type?: string; payload?: { type?: string; call_id?: string } },
  text: string,
): string | null {
  const ts = x.timestamp ?? "";
  const kind = x.payload?.type ?? x.type ?? "";
  const call = x.payload?.call_id ?? "";
  const body = text.slice(0, 48);
  return ts || kind || call || body ? `${ts}:${kind}:${call}:${body}` : null;
}

function codexMessage(
  x: { timestamp?: string; type?: string; payload?: { type?: string; call_id?: string } },
  role: string,
  kind: SessionMsg["kind"],
  text: string,
  ts: number | null,
  suffix?: number,
): SessionMsg {
  const id = codexLineId(x, text);
  const message: SessionMsg = { id: suffix && id ? `${id}#${suffix}` : id, role, kind, text, ts };
  const callId = x.payload?.call_id;
  if ((kind === "tool_use" || kind === "tool_result") && typeof callId === "string" && callId) {
    message.toolUseId = callId;
  }
  return message;
}

type UserTextSegment =
  | { kind: "human"; text: string }
  | { kind: "system-notice"; text: string }
  | { kind: "thinking"; text: string };

type AssistantTextSegment =
  | { kind: "assistant"; text: string }
  | { kind: "memory-citation"; text: string };

function memoryCitationNotice(block: string): string | null {
  const entriesMatch = block.match(/<citation_entries>\s*([\s\S]*?)\s*<\/citation_entries>/i);
  const rolloutsMatch = block.match(/<rollout_ids>\s*([\s\S]*?)\s*<\/rollout_ids>/i);
  if (!entriesMatch || !rolloutsMatch) return null;

  const entries = entriesMatch[1]
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean)
    .map((line) => line.match(/^(.+:\d+-\d+)\|note=\[([\s\S]*)\]$/));
  if (entries.length === 0 || entries.some((entry) => !entry)) return null;

  const rolloutCount = rolloutsMatch[1]
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean).length;
  return [
    "Memory sources",
    ...entries.map((entry) => `${entry![1]}\t${entry![2]}`),
    `Prior sessions: ${rolloutCount}`,
  ].join("\n");
}

/**
 * Separate Codex's trailing memory provenance envelope from visible answer
 * prose. The envelope is not Markdown; giving it a semantic kind lets native
 * clients keep the useful citations without printing provider transport tags.
 */
function assistantTextSegments(text: string): AssistantTextSegment[] {
  const pattern = /<oai-mem-citation>[\s\S]*?<\/oai-mem-citation>/gi;
  const matches = Array.from(text.matchAll(pattern));
  if (matches.length === 0) return [{ kind: "assistant", text }];

  const segments: AssistantTextSegment[] = [];
  let offset = 0;
  for (const match of matches) {
    const notice = memoryCitationNotice(match[0]);
    if (!notice) continue;
    const index = match.index ?? offset;
    const prose = text.slice(offset, index).trim();
    if (prose) segments.push({ kind: "assistant", text: prose });
    segments.push({ kind: "memory-citation", text: notice });
    offset = index + match[0].length;
  }
  if (segments.length === 0) return [{ kind: "assistant", text }];
  const trailing = text.slice(offset).trim();
  if (trailing) segments.push({ kind: "assistant", text: trailing });
  return segments;
}

/**
 * Split reserved provider-owned wrappers out of a provider's user-role row.
 *
 * Claude writes the command and its output as separate user rows. Codex can
 * embed local-command output inside the next human response item. Claude also
 * writes background lifecycle updates as `<task-notification>` user rows.
 * None is a prompt sent by the human. Keep source order so clients can render
 * the activity exactly where the provider placed it. An incomplete wrapper is
 * left untouched: an active rollout may have been read between writes, and
 * dropping that text would be worse than briefly showing the envelope.
 */
function userTextSegments(text: string): UserTextSegment[] {
  const pattern = /<command-name>([\s\S]*?)<\/command-name>(?:\s*<command-message>[\s\S]*?<\/command-message>)?(?:\s*<command-args>([\s\S]*?)<\/command-args>)?|<local-command-(?:stdout|stderr)>([\s\S]*?)<\/local-command-(?:stdout|stderr)>|<task-notification>([\s\S]*?)<\/task-notification>/gi;
  const matches = Array.from(text.matchAll(pattern));
  if (matches.length === 0) return [{ kind: "human", text }];

  const segments: UserTextSegment[] = [];
  let offset = 0;
  for (const match of matches) {
    const index = match.index ?? offset;
    const human = text.slice(offset, index).trim();
    if (human) segments.push({ kind: "human", text: human });
    const command = (match[1] ?? "").trim();
    const args = (match[2] ?? "").trim();
    const output = (match[3] ?? "").trim();
    if (match[4] != null) {
      segments.push({ kind: "thinking", text: match[0].trim() });
      offset = index + match[0].length;
      continue;
    }
    const notice = command ? [command, args].filter(Boolean).join(" ") : output;
    if (notice) segments.push({ kind: "system-notice", text: notice });
    offset = index + match[0].length;
  }
  const trailing = text.slice(offset).trim();
  if (trailing) segments.push({ kind: "human", text: trailing });
  return segments;
}

function codexHumanText(text: string): string | null {
  const human = userTextSegments(text)
    .filter((segment): segment is Extract<UserTextSegment, { kind: "human" }> =>
      segment.kind === "human")
    .map((segment) => segment.text)
    .join("\n\n")
    .trim();
  return human || null;
}

function codexUserMessages(
  x: { timestamp?: string; type?: string; payload?: { type?: string; call_id?: string } },
  text: string,
  ts: number | null,
): SessionMsg[] {
  return userTextSegments(text).map((segment, index) =>
    codexMessage(
      x,
      segment.kind === "human" ? "user" : "system",
      segment.kind === "human"
        ? "text"
        : segment.kind === "thinking"
          ? "thinking"
          : "system_notice",
      segment.text,
      ts,
      index,
    ));
}

function codexAssistantMessages(
  x: { timestamp?: string; type?: string; payload?: { type?: string; call_id?: string } },
  role: string,
  text: string,
  ts: number | null,
): SessionMsg[] {
  return assistantTextSegments(text).map((segment, index) =>
    codexMessage(
      x,
      role,
      segment.kind === "assistant" ? "text" : "memory_citation",
      segment.text,
      ts,
      index,
    ));
}

// The human-readable core of a codex `task_complete.error.message`. Two shapes
// observed that hide the actual sentence: the upstream 400 comes JSON-wrapped
// (`{"type":"error","status":400,"error":{"message":"The 'gpt-5.4' model is
// not supported…"}}`), and a 403 from chatgpt.com carries an entire HTML page
// after the status line. Unwrap the first, cut the second at the markup.
function codexTurnErrorText(message: string): string {
  let text = message.trim();
  if (text.startsWith("{")) {
    try {
      const parsed = JSON.parse(text) as { error?: { message?: unknown }; message?: unknown };
      const inner = parsed?.error?.message ?? parsed?.message;
      if (typeof inner === "string" && inner.trim()) text = inner.trim();
    } catch {}
  }
  const markup = text.search(/<(?:!doctype|html)\b/i);
  if (markup >= 0) text = text.slice(0, markup).trim();
  return text;
}

function mcpResultText(result: unknown): string {
  if (!result || typeof result !== "object" || Array.isArray(result)) return "";
  const tagged = result as { Ok?: unknown; Err?: unknown };
  if (tagged.Err != null) return String(tagged.Err).trim();
  if (!tagged.Ok || typeof tagged.Ok !== "object" || Array.isArray(tagged.Ok)) return "";
  const ok = tagged.Ok as { content?: unknown; isError?: unknown };
  if (!Array.isArray(ok.content)) return "";
  return ok.content
    .map((item) => {
      if (!item || typeof item !== "object" || Array.isArray(item)) return "";
      const block = item as { type?: unknown; text?: unknown; uri?: unknown };
      if (block.type === "text" && typeof block.text === "string") return block.text.trim();
      if (block.type === "image") return "<image content>";
      if (block.type === "audio") return "<audio content>";
      if (typeof block.uri === "string") return `link: ${block.uri}`;
      return "";
    })
    .filter(Boolean)
    .join("\n");
}

function webSearchCellText(payload: Record<string, unknown>): string {
  const query = typeof payload.query === "string" ? payload.query : "";
  const action =
    payload.action && typeof payload.action === "object" && !Array.isArray(payload.action)
      ? (payload.action as Record<string, unknown>)
      : null;
  let detail = query;
  if (action) {
    const type = action.type;
    if (type === "search") {
      if (typeof action.query === "string" && action.query) detail = action.query;
      else if (Array.isArray(action.queries) && typeof action.queries[0] === "string") {
        detail = `${action.queries[0]}${action.queries.length > 1 ? " ..." : ""}`;
      }
    } else if (type === "open_page" && typeof action.url === "string") detail = action.url;
    else if (type === "find_in_page") {
      const pattern = typeof action.pattern === "string" ? `'${action.pattern}'` : "";
      const url = typeof action.url === "string" ? action.url : "";
      detail = [pattern, url].filter(Boolean).join(" in ");
    }
  }
  return `Searched the web${detail ? ` for ${detail}` : ""}`;
}

const CODEX_COLLABORATION_TOOLS = new Set([
  "spawn_agent",
  "send_message",
  "followup_task",
  "wait_agent",
  "list_agents",
  "interrupt_agent",
]);

const CODEX_MCP_BUILTINS = new Set([
  "list_mcp_resources",
  "list_mcp_resource_templates",
  "read_mcp_resource",
]);

function codexActivityMessage(
  x: { timestamp?: string; type?: string; payload?: { type?: string; call_id?: string } },
  text: string,
  ts: number | null,
  suffix = 0,
): SessionMsg {
  const message = codexMessage(x, "assistant", "tool_use", text, ts);
  return x.payload?.call_id
    ? { ...message, id: `codex-activity:${x.payload.call_id}${suffix ? `#${suffix}` : ""}` }
    : message;
}

function normalizeToolCall(
  x: { timestamp?: string; type?: string; payload?: { type?: string; call_id?: string } },
  name: string,
  namespace: string | undefined,
  source: string,
  args: Record<string, unknown> | null,
  ts: number | null,
  state: CodexNormalizationState,
  suffix = 0,
): SessionMsg | null {
  const callID = x.payload?.call_id;
  const remember = (disposition: CodexCallDisposition) => {
    if (callID) state.calls.set(callID, { disposition, tool: name, startedAt: ts });
  };
  if (namespace?.startsWith("mcp__") || CODEX_MCP_BUILTINS.has(name)) {
    remember("hide-output");
    const server = namespace?.replace(/^mcp__/, "") ?? "codex";
    const argumentText = source.trim();
    return codexActivityMessage(
      x,
      `Called ${server}.${name}${argumentText ? `(${argumentText})` : ""}`,
      ts,
    );
  }
  if (name === "apply_patch") {
    remember("hide-output");
    return null;
  }
  if (name === "web__run") {
    remember("hide-output");
    return codexMessage(x, "assistant", "tool_use", "Searching the web", ts, suffix);
  }
  if (name === "wait_agent") {
    remember("show-output");
    return codexMessage(x, "assistant", "tool_use", "Waiting for agents", ts, suffix);
  }
  if (CODEX_COLLABORATION_TOOLS.has(name)) {
    remember("hide-output");
    return null;
  }
  if (name === "update_plan") {
    remember("hide-output");
    return codexMessage(x, "assistant", "tool_use", planCellText(source, args), ts, suffix);
  }
  if (name === "view_image") {
    remember("hide-output");
    const path =
      (typeof args?.path === "string" ? args.path : null) ?? jsStringProperty(source, "path") ?? "";
    return codexActivityMessage(
      x,
      `Viewed Image${path ? `\n${displayCodexPath(path, state.cwd)}` : ""}`,
      ts,
      suffix,
    );
  }
  if (name === "exec_command") {
    remember("show-output");
    const command =
      (typeof args?.cmd === "string" ? args.cmd : null) ?? jsStringProperty(source, "cmd") ?? "";
    return codexActivityMessage(x, commandCellText(command), ts, suffix);
  }
  if (name === "wait") {
    remember("show-output");
    return null;
  }
  if (name === "write_stdin") {
    remember("show-output");
    const chars =
      (typeof args?.chars === "string" ? args.chars : null) ?? jsStringProperty(source, "chars");
    const text = `Interacted with background terminal${chars ? `\n${chars}` : ""}`;
    return codexMessage(x, "assistant", "tool_use", text, ts, suffix);
  }
  remember("show-output");
  const server = namespace?.replace(/^mcp__/, "");
  const qualified = server ? `${server}.${name}` : name;
  const argumentText = source.trim();
  return codexMessage(
    x,
    "assistant",
    "tool_use",
    `Called ${qualified}${argumentText ? `(${argumentText})` : ""}`,
    ts,
    suffix,
  );
}

function normalizeCodexLine(
  line: string,
  state: CodexNormalizationState,
): SessionMsg[] | null {
  let x: {
    timestamp?: string;
    type?: string;
    payload?: {
      [key: string]: unknown;
      type?: string;
      role?: string;
      content?: unknown;
      message?: string;
      name?: string;
      arguments?: string;
      input?: unknown;
      output?: unknown;
      summary?: Array<{ text?: string }>;
      call_id?: string;
      phase?: string;
      success?: boolean;
      stdout?: string;
      stderr?: string;
      changes?: unknown;
      namespace?: string;
      cwd?: string;
      invocation?: unknown;
      result?: unknown;
      action?: unknown;
      query?: string;
      kind?: string;
      agent_path?: string;
      event_id?: string;
      status?: string;
      revised_prompt?: string;
      saved_path?: string;
    };
  };
  try {
    x = JSON.parse(line);
  } catch {
    return null;
  }
  const ts = x.timestamp ? Date.parse(x.timestamp) : null;
  const p = x.payload;
  const codexTopLevel = new Set([
    "session_meta",
    "turn_context",
    "world_state",
    "inter_agent_communication_metadata",
    "compacted",
  ]);
  if (x.type === "session_meta") {
    if (typeof p?.cwd === "string") state.cwd = p.cwd;
    return [];
  }
  if (codexTopLevel.has(x.type ?? "")) return [];
  if (!p) return null;

  if (x.type === "event_msg") {
    if (p.type === "user_message" && p.message?.trim()) {
      const text = stripConversationPrefix(p.message.trim());
      return codexUserMessages(x, text, ts);
    }
    if (p.type === "patch_apply_end") {
      if (p.success === false) {
        const detail = p.stderr?.trim() || p.stdout?.trim() || "Patch failed";
        const text = `Failed to apply patch\n${detail}`;
        return [codexMessage(x, "tool", "tool_result", text, ts)];
      }
      const text = codexPatchChangesText(p.changes, state.cwd);
      return text ? [codexMessage(x, "assistant", "tool_use", text, ts)] : [];
    }
    if (p.type === "exec_command_end") {
      const parts = Array.isArray(p.command)
        ? p.command.filter((part): part is string => typeof part === "string")
        : [];
      const command =
        parts.length >= 3 && /(?:^|\/)\w*(?:ba|z|fi)?sh$/.test(parts[0]) && parts[1] === "-lc"
          ? parts.slice(2).join(" ")
          : parts.join(" ");
      if (!command) return [];
      const startedAt = p.call_id ? state.calls.get(p.call_id)?.startedAt : null;
      if (p.call_id) {
        state.calls.set(p.call_id, {
          disposition: "show-output",
          tool: "exec_command",
          startedAt: startedAt ?? ts,
        });
      }
      return [codexActivityMessage(x, commandCellText(command), startedAt ?? ts)];
    }
    if (p.type === "view_image_tool_call") {
      const path = typeof p.path === "string" ? p.path : "";
      const startedAt = p.call_id ? state.calls.get(p.call_id)?.startedAt : null;
      if (p.call_id) {
        state.calls.set(p.call_id, {
          disposition: "hide-output",
          tool: "view_image",
          startedAt: startedAt ?? ts,
        });
      }
      return [
        codexActivityMessage(
          x,
          `Viewed Image${path ? `\n${displayCodexPath(path, state.cwd)}` : ""}`,
          startedAt ?? ts,
        ),
      ];
    }
    if (p.type === "web_search_end") {
      const text = webSearchCellText(p);
      return [codexMessage(x, "assistant", "tool_use", text, ts)];
    }
    if (p.type === "mcp_tool_call_end") {
      const invocation =
        p.invocation && typeof p.invocation === "object" && !Array.isArray(p.invocation)
          ? (p.invocation as Record<string, unknown>)
          : {};
      const server = typeof invocation.server === "string" ? invocation.server : "mcp";
      const tool = typeof invocation.tool === "string" ? invocation.tool : "tool";
      const args = invocation.arguments == null ? "" : JSON.stringify(invocation.arguments);
      const title = `Called ${server}.${tool}${args ? `(${args})` : ""}`;
      const result = mcpResultText(p.result);
      const startedAt = p.call_id ? state.calls.get(p.call_id)?.startedAt : null;
      if (p.call_id) {
        state.calls.set(p.call_id, {
          disposition: "hide-output",
          tool,
          startedAt: startedAt ?? ts,
        });
      }
      return [codexActivityMessage(x, `${title}${result ? `\n${result}` : ""}`, startedAt ?? ts)];
    }
    if (p.type === "context_compacted") {
      return [codexMessage(x, "assistant", "tool_use", "Context compacted", ts)];
    }
    if (p.type === "plan_update") {
      return [codexMessage(x, "assistant", "tool_use", planCellText(JSON.stringify(p), p), ts)];
    }
    if (p.type === "error" && p.message?.trim()) {
      return [codexMessage(x, "system", "tool_result", p.message.trim(), ts)];
    }
    // A FAILED turn. Codex records it nowhere else: no assistant message, no
    // standalone `error` event (those are transient stream/compaction hiccups
    // it retries on its own). Two usage-limited sessions on 2026-09-06/07
    // showed nothing at all because this fell through to `[]`. It is emitted
    // in the same shape Claude Code writes an API error — an assistant text
    // turn flagged `apiError` — so `lastAssistantMsg` → `computeStatus` grades
    // it and the client's "API error" label / "Build paused" banner render it.
    if (p.type === "task_complete") {
      const err = p.error;
      if (!err || typeof err !== "object" || Array.isArray(err)) return [];
      const { message, codex_error_info } = err as { message?: unknown; codex_error_info?: unknown };
      const text = typeof message === "string" ? codexTurnErrorText(message) : "";
      if (!text) return [];
      const errorCode =
        typeof codex_error_info === "string" && codex_error_info ? codex_error_info : "other";
      return [{ ...codexMessage(x, "assistant", "text", text, ts), apiError: true, errorCode }];
    }
    if ((p.type === "warning" || p.type === "guardian_warning") && p.message?.trim()) {
      return [codexMessage(x, "system", "tool_result", `Warning\n${p.message.trim()}`, ts)];
    }
    if (p.type === "deprecation_notice") {
      const notice = p as Record<string, unknown>;
      const summary = typeof notice.summary === "string" ? notice.summary.trim() : "";
      const details = typeof p.details === "string" ? p.details.trim() : "";
      const text = [summary, details].filter(Boolean).join("\n");
      return text ? [codexMessage(x, "system", "tool_result", text, ts)] : [];
    }
    if (p.type === "entered_review_mode") {
      const hint = typeof p.user_facing_hint === "string" ? p.user_facing_hint.trim() : "";
      return [
        codexMessage(
          x,
          "system",
          "tool_result",
          `Code review started${hint ? `: ${hint}` : ""}`,
          ts,
        ),
      ];
    }
    if (p.type === "exited_review_mode") {
      return [codexMessage(x, "system", "tool_result", "Code review finished", ts)];
    }
    if (p.type === "turn_aborted") {
      const text =
        "Conversation interrupted - tell the model what to do differently. " +
        "Something went wrong? Hit `/feedback` to report the issue.";
      return [codexMessage(x, "system", "tool_result", text, ts)];
    }
    if (p.type === "sub_agent_activity") {
      const verbs: Record<string, string> = {
        started: "Started",
        interacted: "Interacted with",
        interrupted: "Interrupted",
      };
      const verb = verbs[p.kind ?? ""];
      if (!verb || !p.agent_path) return [];
      const text = `${verb} \`${p.agent_path}\``;
      return [codexMessage(x, "assistant", "tool_use", text, ts)];
    }
    if (p.type === "image_generation_end") {
      const failed = p.status === "failed";
      const detail = p.revised_prompt?.trim() || p.call_id || "";
      const saved = typeof p.saved_path === "string" ? `\nSaved to: ${p.saved_path}` : "";
      const text = `${failed ? "Image generation failed" : "Generated Image:"}${detail ? `\n${detail}` : ""}${saved}`;
      return [codexMessage(x, "assistant", "tool_use", text, ts)];
    }
    return [];
  }
  if (x.type !== "response_item") return null;

  if (p.type === "message") {
    const role = p.role || "assistant";
    if (role === "system" || role === "developer") return [];
    if (role === "user") {
      const text = codexResponseUserText(p);
      return text ? codexUserMessages(x, text, ts) : [];
    }
    const text = codexContentText(p.content).trim();
    return text ? codexAssistantMessages(x, role, text, ts) : [];
  }
  if (p.type === "reasoning") {
    const text = (p.summary ?? [])
      .map((s) => s.text)
      .filter((s): s is string => !!s?.trim())
      .join("\n")
      .trim();
    return text ? [codexMessage(x, "assistant", "thinking", text, ts)] : [];
  }
  if (p.type === "local_shell_call") {
    const action =
      p.action && typeof p.action === "object" && !Array.isArray(p.action)
        ? (p.action as Record<string, unknown>)
        : null;
    const command = Array.isArray(action?.command)
      ? action.command.filter((part): part is string => typeof part === "string").join(" ")
      : "";
    return command ? [codexMessage(x, "assistant", "tool_use", commandCellText(command), ts)] : [];
  }
  if (p.type === "function_call" || p.type === "custom_tool_call") {
    const source = p.type === "custom_tool_call" ? describeInput(p.input) : (p.arguments ?? "");
    if (p.type === "custom_tool_call" && p.name === "exec") {
      const calls = innerCodexToolCalls(source);
      const messages: SessionMsg[] = [];
      let showOutput = false;
      for (const [index, call] of calls.entries()) {
        // Code Mode's MCP wrapper has a different outer call id from the
        // durable mcp_tool_call_end event. Rendering both creates two cells for
        // the one CLI activity, so let the durable event own this block.
        if (call.name.startsWith("mcp__")) continue;
        const nestedX = { ...x, payload: { ...p, call_id: p.call_id } };
        const inferredArgs =
          call.name === "exec_command" && !call.args
            ? (() => {
                const commands = jsStringArrayVariable(source, "cmds");
                return commands.length ? { cmd: commands.join(" && ") } : null;
              })()
            : call.args;
        const message = normalizeToolCall(
          nestedX,
          call.name,
          undefined,
          call.argumentSource,
          inferredArgs,
          ts,
          state,
          index,
        );
        if (message) messages.push(message);
        if (call.name === "exec_command" || call.name === "wait" || call.name === "write_stdin") {
          showOutput = true;
        }
      }
      if (p.call_id) {
        state.calls.set(p.call_id, {
          disposition: showOutput ? "show-output" : "hide-output",
          tool: calls.length === 1 ? calls[0].name : undefined,
          startedAt: ts,
        });
      }
      return messages;
    }
    const args = parseJsonObject(source);
    const message = normalizeToolCall(
      x,
      p.name ?? "tool",
      p.namespace,
      source,
      args,
      ts,
      state,
    );
    return message ? [message] : [];
  }
  if (p.type === "function_call_output" || p.type === "custom_tool_call_output") {
    const info = p.call_id ? state.calls.get(p.call_id) : undefined;
    if (p.call_id) state.calls.delete(p.call_id);
    const imageMessages = codexOutputImages(p.output).map((path, index) =>
      codexMessage(
        x,
        "assistant",
        "text",
        `![${basename(path)}](${path})`,
        ts,
        index + 1,
      ),
    );
    if (info?.disposition === "hide-output") return imageMessages;
    const text = stripCodeModeEnvelope(codexOutputText(p.output));
    if (info?.tool === "wait_agent") {
      let detail = text;
      try {
        const parsed = JSON.parse(text) as { timed_out?: unknown; message?: unknown };
        if (parsed.timed_out === true) detail = "No agents completed yet";
        else if (parsed.timed_out === false) detail = "";
        else if (typeof parsed.message === "string") detail = parsed.message;
      } catch {}
      const result = `Finished waiting${detail ? `\n${detail}` : ""}`;
      return [codexMessage(x, "tool", "tool_result", result, ts), ...imageMessages];
    }
    if (!text) return imageMessages;
    return [codexMessage(x, "tool", "tool_result", text, ts), ...imageMessages];
  }
  // tool_search_* is provider plumbing; web_search_call, image_generation_call,
  // and context_compaction have a corresponding durable event_msg cell.
  return [];
}

export function normalizeLine(line: string): SessionMsg | null {
  return normalizeLineMessages(line)[0] ?? null;
}

export function normalizeLineMessages(
  line: string,
  codexState: CodexNormalizationState = createCodexNormalizationState(),
): SessionMsg[] {
  try {
    return normalizeLineUnsafe(line, codexState);
  } catch {
    return [];
  }
}

function collapseCodexLifecycleMessages(messages: SessionMsg[]): SessionMsg[] {
  const collapsed: SessionMsg[] = [];
  const indexById = new Map<string, number>();
  for (const message of messages) {
    if (!message.id?.startsWith("codex-activity:")) {
      collapsed.push(message);
      continue;
    }
    const existing = indexById.get(message.id);
    if (existing == null) {
      indexById.set(message.id, collapsed.length);
      collapsed.push(message);
    } else {
      // Keep the activity at its original transcript position while replacing
      // the in-progress form with the latest completed/failed form.
      collapsed[existing] = message;
    }
  }
  return collapsed;
}

// Claude Code (2.1.2xx+) records its native message queue in the transcript as
// `queue-operation` lines. A message sent while the agent is mid-turn is
// `enqueue`d and then — instead of running as its own turn — folded into the
// running turn at the next tool boundary and `remove`d with a consumption
// reason. The text is persisted NOWHERE else: not as a user turn, not inside
// the tool_result it rode along with. Before this, an absorbed message vanished
// from every client and the send queue re-typed it as "never picked up" (see
// .claude/diagnosis-queued-messages-absorbed-mid-turn-20260907.md). Synthesise
// the user turn here so every consumer — transcript pages, the live journal,
// sendq's "did it surface?" check, the phone's pending strip — sees it at the
// point it was absorbed. `dequeue` (popped as the next real turn) is followed by
// a genuine user line and is deliberately NOT synthesised. Any reason outside
// this set means "not delivered", so a genuinely dropped message still re-drives.
const QUEUE_CONSUMED_REASONS = new Set([
  "absorbed_mid_turn",
  "delivered_to_agent",
  "delivered_as_tool_result",
]);

export function queueOperationMessage(x: {
  operation?: string;
  reason?: string;
  content?: unknown;
  timestamp?: string;
}): SessionMsg[] {
  if (x.operation !== "remove" || !QUEUE_CONSUMED_REASONS.has(x.reason ?? "")) return [];
  if (typeof x.content !== "string") return [];
  const text = stripHumanPrefix(x.content);
  // Claude Code routes its own poll events (<task-notification>, …) through the
  // same queue; those are plumbing, not conversation (same `<` rule as the
  // title/preview readers).
  const t = text.trim();
  if (!t || t.startsWith("<")) return [];
  const ts = x.timestamp ? Date.parse(x.timestamp) : null;
  // These lines carry no `uuid`; clients dedup on id across stream replays, so
  // derive a stable one from what the line does have.
  const id = `queued:${Number.isFinite(ts) ? ts : 0}:${Bun.hash(x.content).toString(16)}`;
  return [{ id, role: "user", kind: "text", text, ts: Number.isFinite(ts) ? ts : null }];
}

function normalizeLineUnsafe(line: string, codexState: CodexNormalizationState): SessionMsg[] {
  const codex = normalizeCodexLine(line, codexState);
  if (codex) return codex;

  let x: {
    type?: string;
    timestamp?: string;
    uuid?: string;
    isApiErrorMessage?: boolean;
    // Structured error identity Claude Code writes alongside isApiErrorMessage.
    error?: string;
    apiErrorStatus?: number;
    isMeta?: boolean;
    isCompactSummary?: boolean;
    toolUseResult?: unknown;
    message?: { role?: string; content?: unknown };
    // `queue-operation` lines only.
    operation?: string;
    reason?: string;
    content?: unknown;
  };
  try {
    x = JSON.parse(line);
  } catch {
    return [];
  }
  if (x.type === "queue-operation") return queueOperationMessage(x);
  if (x.type !== "assistant" && x.type !== "user" && x.type !== "system")
    return [];
  // Skip system-injected turns. Claude Code stamps `isMeta: true` on the
  // user-role lines it synthesizes — the full body of a launched skill, an
  // expanded slash command, the "Caveat:" preamble, local-command stdout. These
  // aren't conversation; surfacing them dumped the entire SKILL.md into the
  // client as a giant user bubble (and polluted the "last message" preview).
  // The canonical Claude UI hides them; match that.
  if (x.isMeta === true) return [];
  const m = x.message;
  if (!m) return [];
  const ts = x.timestamp ? Date.parse(x.timestamp) : null;
  const id = x.uuid ?? null;
  const role = m.role || x.type;
  // Genuine upstream API-error turn (vs. prose that merely quotes an error).
  const apiError = x.isApiErrorMessage === true ? true : undefined;
  const errorCode = typeof x.error === "string" && x.error ? x.error : undefined;
  const apiErrorStatus = typeof x.apiErrorStatus === "number" ? x.apiErrorStatus : undefined;
  // Claude Code persists its context-compaction handoff as a transcript-only
  // `user` row containing the entire private summary. It is provider machinery,
  // not a message the human sent. Preserve the timeline beat without leaking
  // the summary into a user bubble.
  if (x.type === "user" && x.isCompactSummary === true) {
    return [{ id, role, kind: "thinking", text: COMPACTING_CONVERSATION_TEXT, ts }];
  }
  if (typeof m.content === "string") {
    if (!m.content.trim()) return [];
    const text = role === "user" ? stripHumanPrefix(m.content) : m.content;
    if (role === "user") {
      return userTextSegments(text).map((segment, index) => ({
        id: blockId(id, index),
        role: segment.kind === "human" ? "user" : "system",
        kind: segment.kind === "human"
          ? "text"
          : segment.kind === "thinking"
            ? "thinking"
            : "system_notice",
        text: segment.text,
        ts,
        apiError,
        errorCode,
        apiErrorStatus,
      }));
    }
    return [{ id, role, kind: "text", text, ts, apiError, errorCode, apiErrorStatus }];
  }
  if (Array.isArray(m.content)) {
    const arr = m.content as Array<{
      type?: string;
      text?: string;
      thinking?: string;
      name?: string;
      input?: unknown;
      content?: unknown;
      // tool_use id, and the id a tool_result answers (B11 pairing).
      id?: unknown;
      tool_use_id?: unknown;
      is_error?: unknown;
    }>;
    const msgs: SessionMsg[] = [];
    // If a text block in this turn already references a file path (e.g. a client
    // appended an upload path), skip the duplicate base64 attachment block.
    const hasFilePathInText = arr.some(
      (c) =>
        c.type === "text" &&
        !!c.text &&
        /\/[^\s)]+\.(png|jpe?g|gif|webp|pdf|mov|mp4|m4v|md|txt|csv|json|zip|docx?|xlsx?|pptx?)\b/i.test(
          c.text,
        ),
    );
    arr.forEach((c, idx) => {
      if (c.type === "text" && c.text) {
        const text = role === "user" ? stripHumanPrefix(c.text) : c.text;
        msgs.push({ id: blockId(id, idx), role, kind: "text", text, ts, apiError, errorCode, apiErrorStatus });
        return;
      }
      if (c.type === "thinking") {
        msgs.push({
          id: blockId(id, idx),
          role,
          kind: "thinking",
          text: c.thinking || "(thinking)",
          ts,
        });
        return;
      }
      if (c.type === "tool_use") {
        // A file the agent handed over renders as content, not as a tool call.
        const handoff = c.name === "SendUserFile" ? sendUserFileText(c.input) : null;
        if (handoff) {
          msgs.push({ id: blockId(id, idx), role, kind: "text", text: handoff, ts });
          return;
        }
        // Claude's Agent input contains the entire delegated prompt. That is
        // implementation detail, not transcript content — the child-session UI
        // owns the full lifecycle and transcript. Keep one readable launch beat
        // in the parent without leaking the prompt or opaque child id.
        if (c.name === "Agent") {
          const agentInput = c.input && typeof c.input === "object" && !Array.isArray(c.input)
            ? (c.input as Record<string, unknown>)
            : null;
          const description = typeof agentInput?.description === "string"
            ? agentInput.description.trim()
            : "";
          msgs.push({
            id: blockId(id, idx),
            role,
            kind: "tool_use",
            text: description ? `Started agent · ${description}` : "Started child agent",
            ts,
            ...(typeof c.id === "string" ? { toolUseId: c.id } : {}),
            tool: description ? { name: "Agent", target: description } : { name: "Agent" },
          });
          return;
        }
        const input = describeInput(c.input);
        const name = c.name ?? "tool";
        const target = toolTarget(name, c.input);
        msgs.push({
          id: blockId(id, idx),
          role,
          kind: "tool_use",
          text: input ? `${name}: ${input}` : `${name}`,
          ts,
          ...(typeof c.id === "string" ? { toolUseId: c.id } : {}),
          tool: target ? { name, target } : { name },
        });
        return;
      }
      if (c.type === "tool_result") {
        // The delivery receipt for a SendUserFile call restates paths already
        // shown as attachments — drop it rather than echo them as raw text.
        if (isSendUserFileResult(x.toolUseResult)) return;
        const resultText = extractText(c.content);
        // Async Agent launch receipts explicitly mark themselves as internal
        // metadata and contain agent ids + temp output paths. The child-session
        // panel is the user-facing representation; exposing this block is both
        // noisy and a violation of the producer's own visibility contract.
        if (resultText.startsWith("Async agent launched successfully.")
            && resultText.includes("internal metadata")) return;
        msgs.push({
          id: blockId(id, idx),
          role,
          kind: "tool_result",
          text: resultText || "(result)",
          ts,
          ...(typeof c.tool_use_id === "string" ? { toolUseId: c.tool_use_id } : {}),
          isError: c.is_error === true,
        });
        return;
      }
      // Any attached file (image, PDF/document, …) pasted or sent through the
      // CLI on the box. The transcript stores it as a base64 content block;
      // persist it once to a served location and surface it as a markdown link
      // so every client renders it as a tappable file attachment (fetchable via
      // /api/file). Skipped when a sibling text block already carries the path
      // (avoids a duplicate attachment for clients that upload-then-reference).
      if ((c.type === "image" || c.type === "document" || c.type === "file") && !hasFilePathInText) {
        const blk = c as { source?: { type?: string; data?: string; media_type?: string; path?: string }; name?: string };
        const src = blk.source;
        let path: string | null = null;
        let label: string | null = null;
        if (typeof src?.path === "string" && src.path) {
          path = src.path;
          label = basename(src.path);
        } else if (src?.type === "base64" && src.data) {
          const ext = extForMediaType(src.media_type, c.type);
          const dir = join(tmpdir(), "lfg-uploads");
          const safeId = (id || "blk").replace(/[^a-zA-Z0-9-]/g, "");
          const fp = join(dir, `blk-${safeId}-${idx}.${ext}`);
          try {
            if (!existsSync(fp)) {
              mkdirSync(dir, { recursive: true });
              writeFileSync(fp, Buffer.from(src.data, "base64"));
            }
            path = fp;
            label = typeof blk.name === "string" && blk.name ? blk.name : `attachment.${ext}`;
          } catch {
            path = null;
          }
        }
        if (path) {
          msgs.push({ id: blockId(id, idx), role, kind: "text", text: `[${label || basename(path)}](${path})`, ts });
        }
        return;
      }
    });
    return msgs;
  }
  return [];
}

/**
 * How far back a card preview is worth hunting for a human turn.
 *
 * This `pick` `JSON.parse`s and codex-normalizes every line it sees, so an
 * unbounded walk costs the whole file when there is no human turn to find —
 * exactly the shape of a long autonomous Codex run, whose rollouts here reach
 * 511 MB. One `listResumable` poll over that corpus peaked at 1.2 GB, and the
 * supervisor kills `lfg serve` at 4 GB, taking every /api/events stream with it.
 *
 * 32 MB covers all but a handful of Claude transcripts (2026-09-20: ten of
 * ~10.9k are 35–51 MB) and the recent tail of the huge Codex ones. Past it the
 * row shows no preview line, which is a cosmetic loss on a handful of sessions;
 * the alternative was a host that reads as "disconnected" on the phone every
 * few minutes. Any reader that stops SHORT of EOF must leave the stream by
 * counting bytes, not by trusting the slice to end — see `allUserTurns`.
 */
const LAST_USER_TEXT_SCAN_BYTES = 32 * 1024 * 1024;

// Last genuine user prompt — scan the tail backwards, skipping meta rows and
// command/caveat wrappers (lines starting with "<"). Truncated for the card.
async function lastUserText(path: string): Promise<string | null> {
  return (await lastUserTurn(path))?.text ?? null;
}

export interface LastUserTurn {
  text: string;
  ts: number | null;
}

// The same turn with its timestamp. Absorbed mid-turn messages live only in
// `queue-operation` lines, which this skips, so they never reset a turn's start.
async function lastUserTurn(path: string): Promise<LastUserTurn | null> {
  return scanBack(path, (line): LastUserTurn | null => {
    let x: {
      type?: string;
      timestamp?: string;
      isMeta?: boolean;
      isCompactSummary?: boolean;
      message?: { content?: unknown };
    };
    try {
      x = JSON.parse(line);
    } catch {
      return null;
    }
    const cms = normalizeCodexLine(line, createCodexNormalizationState());
    const codexHuman = cms
      ?.filter((message) => message.role === "user" && message.kind === "text")
      .map((message) => message.text)
      .join("\n\n");
    const parsed = x.timestamp ? Date.parse(x.timestamp) : NaN;
    const ts = Number.isFinite(parsed) ? parsed : null;
    if (codexHuman) {
      const t = stripConversationPrefix(codexHuman).trim().replace(/\s+/g, " ");
      if (t && !t.startsWith("<")) return { text: t.length > 140 ? t.slice(0, 139) + "…" : t, ts };
    }
    if (x.type !== "user" || x.isMeta || x.isCompactSummary) return null;
    let t = extractText(x.message?.content);
    if (!t) return null;
    t = stripHumanPrefix(t.trim().replace(/\s+/g, " "));
    // "[Request interrupted by user…]" is Claude Code's marker, not a turn.
    if (!t || t.startsWith("<") || INTERRUPT_MARKER.test(t)) return null;
    return { text: t.length > 140 ? t.slice(0, 139) + "…" : t, ts };
  }, { maxScanBytes: LAST_USER_TEXT_SCAN_BYTES });
}

export const lastUserTextForTest = (path: string) => lastUserText(path);
export const lastUserTurnForTest = (path: string) => lastUserTurn(path);

/**
 * The last `n` genuine user turns, oldest-first, each truncated to `maxChars`.
 *
 * `lastUserText` answers "what did they say" for a card; this answers "what is
 * this conversation ABOUT NOW", which needs several turns — the subject of a
 * long session drifts, and one turn is as likely to be "yes do that" as to name
 * the topic.
 *
 * The window GROWS, and that is the whole difficulty. Human turns are sparse in
 * an agentic session: measured on this corpus, a 2.4 MB transcript from a busy
 * session had ZERO human turns in its last 192 KB — the tail is all assistant
 * output and tool results, and the human's last message is megabytes back. A
 * fixed window silently returns "nothing to judge" for exactly the long sessions
 * whose titles drift most. So this widens like `scanBack` until it has `n` turns,
 * bounded by `maxBytes` so a huge transcript can't turn one call into a full read.
 */
export async function recentUserTurns(
  path: string,
  n = 6,
  {
    maxChars = 240,
    startBytes = 256 * 1024,
    maxBytes = 4 * 1024 * 1024,
  }: { maxChars?: number; startBytes?: number; maxBytes?: number } = {},
): Promise<string[]> {
  let bytes = Math.min(startBytes, maxBytes);
  let best: string[] = [];
  while (true) {
    let window: Awaited<ReturnType<typeof tail>>;
    try {
      window = await tail(path, bytes);
    } catch {
      return best;
    }
    best = collectUserTurns(window.lines, n, maxChars);
    if (best.length >= n || window.atHead || bytes >= maxBytes) return best;
    bytes = Math.min(bytes * 4, maxBytes);
  }
}

/** Newest-last list of genuine human turns found in `lines`. */
function collectUserTurns(lines: string[], n: number, maxChars: number): string[] {
  const out: string[] = [];
  for (let i = lines.length - 1; i >= 0 && out.length < n; i--) {
    const turn = userTurnFromLine(lines[i], maxChars);
    if (turn) out.push(turn);
  }
  return out.reverse();
}

const INTERRUPT_MARKER = /^\[Request interrupted by user/i;

/** Parse one JSONL row into the genuine user text shared by both title readers. */
function userTurnFromLine(line: string, maxChars: number): string | null {
  // Tool-heavy transcripts can contain multi-megabyte assistant/output rows.
  // Avoid materialising those through JSON.parse when neither transcript format
  // can possibly classify the row as a user message.
  if (!/"(?:type|role)"\s*:\s*"(?:user|user_message|queue-operation)"/.test(line)) return null;
  let x: {
    type?: string;
    isMeta?: boolean;
    isCompactSummary?: boolean;
    toolUseResult?: unknown;
    message?: { content?: unknown };
    operation?: string;
    reason?: string;
    content?: unknown;
    timestamp?: string;
    payload?: {
      type?: string; role?: string; message?: string; content?: unknown;
      internal_chat_message_metadata_passthrough?: unknown;
    };
  };
  try {
    x = JSON.parse(line);
  } catch {
    return null;
  }
  let text: string | null = null;
  if (x.type === "queue-operation") {
    // A message absorbed mid-turn is persisted NOWHERE but this line (see
    // `queueOperationMessage`); it is as much the human's turn as any other.
    const [absorbed] = queueOperationMessage(x);
    text = absorbed ? absorbed.text.trim().replace(/\s+/g, " ") : null;
  } else if (x.type === "event_msg" && x.payload?.type === "user_message") {
    text = x.payload.message
      ? codexHumanText(stripConversationPrefix(x.payload.message))
      : null;
    text = text?.trim().replace(/\s+/g, " ") ?? null;
  } else if (x.type === "response_item" && x.payload?.type === "message" && x.payload.role === "user") {
    const raw = codexResponseUserText(x.payload);
    text = raw ? codexHumanText(raw)?.replace(/\s+/g, " ") ?? null : null;
  } else if (x.type === "user" && !x.isMeta && !x.isCompactSummary) {
    // A tool result is recorded as a `user` turn. `extractText` drops the
    // `tool_result` blocks themselves, but a record can carry a stray text
    // block alongside — so exclude the record outright rather than trusting
    // the content shape. These outnumber real turns by an order of magnitude.
    if (x.toolUseResult !== undefined) return null;
    const raw = extractText(x.message?.content);
    text = raw ? stripHumanPrefix(raw.trim().replace(/\s+/g, " ")) : null;
  }
  // "<" opens the command/caveat wrappers Claude Code injects as user turns
  // (`<command-name>`, `<local-command-stdout>`); they are machinery, not the
  // human, and they'd otherwise dominate the digest of an active session.
  // "[Request interrupted by user…]" is the marker Claude Code writes when the
  // human hits Escape — also machinery. Indexed, it made `interrupted` match 82
  // sessions previewed by the marker (self-audit 2026-09-20).
  if (!text || text.startsWith("<") || INTERRUPT_MARKER.test(text)) return null;
  return text.length > maxChars ? text.slice(0, maxChars - 1) + "…" : text;
}

export type AllUserTurnsResult = {
  /** Genuine user messages found at or after the requested byte offset. */
  turns: string[];
  /** Safe byte offset for the next incremental scan. */
  nextByte: number;
};

/**
 * Read every genuine user turn from a transcript without loading the whole file
 * into memory.
 *
 * The retitler persists the returned `turns` and `nextByte`, then starts the next
 * scan at that byte. This makes the title model conversation-aware while keeping
 * 500 MB Codex transcripts an initial one-time scan rather than a recurring cost.
 * `nextByte` never advances past an incomplete JSON row, so a message observed
 * halfway through an active writer's append is picked up on the next scan.
 */
export async function allUserTurns(
  path: string,
  {
    maxChars = 240,
    startByte = 0,
    maxBytes = Infinity,
    maxTotalChars = Infinity,
  }: {
    maxChars?: number;
    startByte?: number;
    /** Read at most this many bytes from `startByte`; a row cut by the budget is skipped. */
    maxBytes?: number;
    /** Stop reading once the turns in hand total this many characters. */
    maxTotalChars?: number;
  } = {},
): Promise<AllUserTurnsResult> {
  const file = Bun.file(path);
  if (!(await file.exists())) return { turns: [], nextByte: 0 };

  const fileSize = file.size;
  const from = Number.isFinite(startByte) && startByte >= 0 && startByte <= fileSize
    ? Math.floor(startByte)
    : 0;
  if (from === fileSize) return { turns: [], nextByte: from };
  const size = Math.min(fileSize, from + Math.max(0, maxBytes));

  const turns: string[] = [];
  let totalChars = 0;
  let stopped = false;
  const decoder = new TextDecoder();
  let lineParts: Uint8Array[] = [];
  let lineBytes = 0;
  let nextByte = from;

  const lineText = (): string => {
    if (lineParts.length === 0) return "";
    if (lineParts.length === 1) return decoder.decode(lineParts[0]);
    const joined = new Uint8Array(lineBytes);
    let offset = 0;
    for (const part of lineParts) {
      joined.set(part, offset);
      offset += part.byteLength;
    }
    return decoder.decode(joined);
  };

  const consumeCompleteLine = (newlineBytes: number): void => {
    const turn = userTurnFromLine(lineText(), maxChars);
    if (turn) {
      turns.push(turn);
      totalChars += turn.length;
      if (totalChars >= maxTotalChars) stopped = true;
    }
    nextByte += lineBytes + newlineBytes;
    lineParts = [];
    lineBytes = 0;
  };

  // `indexOf` is native; a per-byte JS loop over a multi-GB corpus was the
  // difference between a cold search-index build that yields and one that
  // pins the event loop.
  //
  // The byte budget is enforced by COUNTING, not by trusting the slice to end:
  // on Bun 1.3.14 a `file.slice(0, n).stream()` whose `n` is short of EOF
  // delivers exactly n bytes and then never closes (measured 2026-09-20: every
  // one of 10 hung reads out of 217 was a transcript larger than the cap).
  // Breaking out of the loop, by contrast, returns at once.
  const budget = size - from;
  let consumed = 0;
  scan: for await (const chunk of file.slice(from, size).stream()) {
    consumed += chunk.byteLength;
    let segmentStart = 0;
    let nl = chunk.indexOf(0x0a, segmentStart);
    while (nl >= 0) {
      if (nl > segmentStart) {
        const part = chunk.subarray(segmentStart, nl);
        lineParts.push(part);
        lineBytes += part.byteLength;
      }
      consumeCompleteLine(1);
      if (stopped) break scan;
      segmentStart = nl + 1;
      nl = chunk.indexOf(0x0a, segmentStart);
    }
    if (segmentStart < chunk.byteLength) {
      // Copy before retaining: a stream may hand back a reused buffer.
      const rest = chunk.subarray(segmentStart);
      const kept = new Uint8Array(rest.byteLength);
      kept.set(rest);
      lineParts.push(kept);
      lineBytes += kept.byteLength;
    }
    if (consumed >= budget) break;
  }

  // Closed transcripts are allowed to omit the final newline. Advance only if
  // that final row is valid JSON; an active transcript caught mid-write remains
  // uncheckpointed and will be retried from the start of the partial row.
  // (A read that stopped early has no final row to consider.)
  if (!stopped && lineBytes > 0) {
    const finalLine = lineText();
    try {
      JSON.parse(finalLine);
      const turn = userTurnFromLine(finalLine, maxChars);
      if (turn) turns.push(turn);
      nextByte += lineBytes;
    } catch {}
  }

  return { turns, nextByte };
}

/** Per-turn cut for the search index: long enough that a prompt's subject is in it. */
const INDEX_USER_TURN_MAX_CHARS = 1024;

/**
 * The user's turns as the search index stores them (`IndexEntry.userText`).
 *
 * Bounded three ways, all for the 511 MB Codex rollouts that the tail readers
 * already guard against: at most `LAST_USER_TEXT_SCAN_BYTES` of the head is
 * read, the read stops as soon as `USER_TEXT_MAX_CHARS` of turns are in hand,
 * and the joined text is cut there. Most transcripts hit the char cap long
 * before the byte budget, so a cold index build over the corpus is not a read
 * of the corpus.
 */
async function indexedUserText(path: string): Promise<string> {
  const { turns } = await allUserTurns(path, {
    maxChars: INDEX_USER_TURN_MAX_CHARS,
    maxBytes: LAST_USER_TEXT_SCAN_BYTES,
    maxTotalChars: USER_TEXT_MAX_CHARS,
  });
  return capUserText(turns);
}

// The full (untruncated) text of the last genuine user turn, whitespace-collapsed.
// Used to disambiguate the pane-scraped prompt "context": when the assistant
// preamble's "⏺" bullet has scrolled off, the block above the selector could be
// the preamble OR the user's own scrolled-off prompt — matching it against this
// tells them apart. Returns null when there's no user turn to compare.
export async function lastUserPromptText(path: string): Promise<string | null> {
  return scanBack(path, (line) => {
    let x: {
      type?: string;
      isMeta?: boolean;
      isCompactSummary?: boolean;
      message?: { content?: unknown };
    };
    try {
      x = JSON.parse(line);
    } catch {
      return null;
    }
    const cms = normalizeCodexLine(line, createCodexNormalizationState());
    const codexHuman = cms
      ?.filter((message) => message.role === "user" && message.kind === "text")
      .map((message) => message.text)
      .join("\n\n");
    if (codexHuman) {
      const t = stripConversationPrefix(codexHuman).trim().replace(/\s+/g, " ");
      if (t && !t.startsWith("<")) return t;
    }
    if (x.type !== "user" || x.isMeta || x.isCompactSummary) return null;
    let t = extractText(x.message?.content);
    if (!t) return null;
    t = stripHumanPrefix(t.trim().replace(/\s+/g, " "));
    if (!t || t.startsWith("<")) return null;
    return t;
  });
}

// Collapse a full model id (e.g. "claude-opus-5", "claude-haiku-4-5") to
// the short alias lfg uses everywhere (the same tokens the `/model` command
// and the model picker speak). Returns the raw value if it matches no family.
function modelAlias(id: string | null | undefined): string | null {
  if (!id) return null;
  const m = id.toLowerCase();
  if (m.includes("opus")) return "opus";
  if (m.includes("sonnet")) return "sonnet";
  if (m.includes("haiku")) return "haiku";
  if (m.includes("fable")) return "fable";
  return id;
}

export function managedFieldsForTmuxName(
  tmuxName: string | null | undefined,
  managedByName: Map<string, ManagedSession>,
): { managed: boolean; parentSessionId?: string; purpose?: "task-edit"; taskId?: string } {
  const rec = tmuxName ? managedByName.get(tmuxName) : undefined;
  return {
    managed: !!rec,
    ...(rec?.parentSessionId ? { parentSessionId: rec.parentSessionId } : {}),
    // A scheduled task's edit chat: clients keep it out of the Sessions list.
    ...(rec?.purpose === "task-edit" ? { purpose: rec.purpose, ...(rec.taskId ? { taskId: rec.taskId } : {}) } : {}),
  };
}

// The model of the most recent assistant turn. Claude stamps every assistant
// line with `message.model`, so the tail tells us the *live* model even after a
// mid-session `/model` switch (the launch `--model` arg goes stale). Returns
// null for a session that hasn't produced an assistant turn yet.
// Claude stamps the same lines with the turn's `effort`, and `at` lets a caller
// tell whether the turn predates the current process (see liveLaunchSetting).
type AssistantSettings = { model: string; effort: string | null; at: number | null };

async function lastAssistantSettings(path: string): Promise<AssistantSettings | null> {
  return scanBack(path, (line) => {
    let x: { type?: string; timestamp?: string; effort?: unknown; message?: { model?: string } };
    try {
      x = JSON.parse(line);
    } catch {
      return null;
    }
    if (x.type !== "assistant" || !x.message?.model) return null;
    const at = x.timestamp ? Date.parse(x.timestamp) : NaN;
    return {
      model: x.message.model,
      effort: isEffortLevel(x.effort) ? x.effort : null,
      at: Number.isFinite(at) ? at : null,
    };
  });
}

async function lastAssistantModel(path: string): Promise<string | null> {
  return (await lastAssistantSettings(path))?.model ?? null;
}

/** The exact model id a live Claude process is running, for relaunching it on
 * the same model. Full id rather than the row's alias, so a relaunch never
 * silently moves e.g. `claude-opus-5` onto whatever `opus` now resolves to. */
export async function liveClaudeModelId(s: Pick<Session, "cmd" | "startedAt" | "transcriptPath">): Promise<string | null> {
  const turn = s.transcriptPath ? await lastAssistantSettings(s.transcriptPath).catch(() => null) : null;
  return liveLaunchSetting({
    flag: launchFlag(s.cmd, "--model"),
    transcript: turn?.model && turn.model !== "<synthetic>" ? turn.model : null,
    transcriptAt: turn?.at ?? null,
    processStartedAt: s.startedAt,
  });
}

// The model of the newest persisted Codex turn. Codex stamps a turn_context
// record instead of a per-message model. A native picker change does not update
// this record until another turn starts, so live lists prefer the terminal
// footer and use this as their fallback. Closed sessions use the saved model.
async function lastCodexTurnSettings(path: string): Promise<{ model: string; effort: string | null } | null> {
  return scanBack(path, (line) => {
    let x: {
      type?: string;
      payload?: {
        model?: string;
        effort?: unknown;
        collaboration_mode?: { settings?: { reasoning_effort?: unknown } };
      };
    };
    try {
      x = JSON.parse(line);
    } catch {
      return null;
    }
    if (x.type !== "turn_context" || !x.payload?.model) return null;
    const effort = x.payload.effort ?? x.payload.collaboration_mode?.settings?.reasoning_effort;
    return { model: x.payload.model, effort: isEffortLevel(effort) ? effort : null };
  });
}

export async function lastCodexModel(path: string): Promise<string | null> {
  return (await lastCodexTurnSettings(path))?.model ?? null;
}

// The short model alias (opus/sonnet/…) a now-closed session last ran on, read
// straight from its transcript. Used when auto-resuming a session on a send so
// it relaunches on the same model the conversation was using rather than the
// opus default. null when the transcript has no assistant turn yet.
export async function modelAliasForTranscript(path: string): Promise<string | null> {
  return modelAlias(await lastAssistantModel(path));
}

export async function previewLast(path: string): Promise<SessionMsg | null> {
  return scanBack(path, (line) => {
    const msgs = normalizeLineMessages(line);
    return msgs.length ? msgs[msgs.length - 1] : null;
  });
}

// The newest ASSISTANT turn — what `computeStatus` classifies. Separate from
// `previewLast` (newest message of any role, which is what the list previews)
// because the two answer different questions and conflating them is what let a
// user row erase a session's blocked status. `scanBack` grows its window on a
// miss, so this reaches past a run of user/attachment rows.
async function lastAssistantMsg(path: string): Promise<SessionMsg | null> {
  return scanBack(path, (line) => {
    const msgs = normalizeLineMessages(line);
    for (let i = msgs.length - 1; i >= 0; i--) {
      if (msgs[i].role === "assistant") return msgs[i];
    }
    return null;
  });
}

// Coalesce + briefly cache the session scan. The whole enrichment pass is a
// burst of synchronous `ps`/`lsof`/`tmux` spawns that freeze the single event
// loop; every poll AND every mutating route (send/resume/model) triggers it.
// Without coalescing, an in-flight poll and a concurrent send each launch the
// storm and pile up — the send's HTTP round-trip blows past the client timeout
// and the message appears to hang ("can't send to an idle session"). This
// returns the in-flight promise to concurrent callers and reuses a fresh result
// for a short window, so overlapping requests share one scan.
// How long a COMPLETED scan is served before a new one runs. Measured from the
// moment the scan settles, not the moment it starts: stamping the start meant a
// scan slower than the TTL burned its own cache window, so the cache never once
// served a finished result and a fresh overlapping scan launched every TTL
// forever. On a busy host (49 sessions) that was ~6 concurrent scans, each
// re-running the whole ps/lsof/tmux fan-out and slowing the others.
const LIST_TTL_MS = 1_500;
// Backstop for a scan that never settles (a wedged `tmux`/`lsof` child). Callers
// share an in-flight scan with no TTL — that's what kills the pile-up — so a hang
// would otherwise block every caller forever with no way to retry. Past this, a
// new caller is allowed to start a fresh scan.
const LIST_INFLIGHT_MAX_MS = 15_000;
type ListCacheEntry = {
  startedAt: number;
  /** null while the scan is in flight; set when it settles (ok or error). */
  settledAt: number | null;
  promise: Promise<Session[]>;
};
let listCache: ListCacheEntry | null = null;
// Last successful scan. The enrichment fans out dozens of synchronous
// `Bun.spawnSync` calls (ps/lsof/tmux), and under a spawn storm — many SSE
// pollers + a list request landing on the single event loop at once — spawnSync
// can throw `RangeError: Maximum call stack size exceeded`. At the stack limit
// that error escapes the inner try/catch in spawnText(), so the whole scan
// rejects. Serving the last good result (rather than propagating) keeps the
// list view from flashing a 500 during a transient storm; the next poll, a few
// hundred ms later, almost always succeeds.
let lastGood: Session[] | null = null;
let lastGoodAt = 0;

/** Apply an acknowledged native change to the coalesced scan before replying.
 * Await the existing scan rather than invalidating it and spawning a duplicate
 * process scan. Subsequent scans read the live footer normally. */
export async function noteConfirmedSessionModel(sessionId: string, pid: number, model: string): Promise<void> {
  await noteConfirmedSessionSetting(sessionId, pid, { model });
}

export async function noteConfirmedSessionEffort(sessionId: string, pid: number, effort: string): Promise<void> {
  await noteConfirmedSessionSetting(sessionId, pid, { effort });
}

async function noteConfirmedSessionSetting(
  sessionId: string,
  pid: number,
  patch: Partial<Pick<Session, "model" | "effort">>,
): Promise<void> {
  const update = (sessions: Session[] | null) => {
    for (const session of sessions ?? []) {
      if (session.sessionId === sessionId && session.pid === pid) Object.assign(session, patch);
    }
  };
  if (listCache) update(await listCache.promise);
  update(lastGood);
}

/** How old a finished scan `sharedListSessions` may hand out instead of waiting. */
const SHARED_SCAN_MAX_AGE_MS = 5_000;

/**
 * A recent session-list scan without starting one: the cached scan if it is
 * fresh, else the last finished scan if it is under 5s old (the pump starts a
 * new one every second, so waiting for the one in flight would cost a whole
 * scan), else the scan in flight, else null.
 */
export function sharedListSessions(now = Date.now()): Promise<Session[]> | null {
  if (listCache?.settledAt != null && now - listCache.settledAt < LIST_TTL_MS) return listCache.promise;
  if (lastGood && now - lastGoodAt < SHARED_SCAN_MAX_AGE_MS) return Promise.resolve(lastGood);
  if (listCache?.settledAt == null && listCache && now - listCache.startedAt < LIST_INFLIGHT_MAX_MS) {
    return listCache.promise;
  }
  return null;
}

export function listSessions(): Promise<Session[]> {
  const now = Date.now();
  if (listCache) {
    // In flight → always share it, regardless of TTL. Two scans of the same host
    // can only make each other slower, and the old start-stamped TTL guaranteed
    // exactly that once a scan outran it.
    if (listCache.settledAt == null) {
      if (now - listCache.startedAt < LIST_INFLIGHT_MAX_MS) return listCache.promise;
      // Wedged past the backstop — fall through and start a fresh scan.
    } else if (now - listCache.settledAt < LIST_TTL_MS) {
      // Settled and still fresh → resolved promise, returns immediately.
      return listCache.promise;
    }
  }
  // A rejected scan must not be served stale for the whole TTL — drop the cache
  // so the next caller retries — but don't surface the throw to the client if we
  // have a recent good result to fall back to. The cache holds this guarded
  // promise so overlapping callers share the same fallback.
  const entry = { startedAt: now, settledAt: null } as ListCacheEntry;
  entry.promise = listSessionsUncached()
    .then((sessions) => {
      lastGood = sessions;
      lastGoodAt = Date.now();
      return sessions;
    })
    .catch((e) => {
      if (listCache === entry) listCache = null;
      if (lastGood) return lastGood;
      throw e;
    })
    .finally(() => {
      entry.settledAt = Date.now();
    });
  listCache = entry;
  return entry.promise;
}

async function listSessionsUncached(
  { enrichRunningWork = true }: { enrichRunningWork?: boolean } = {},
): Promise<Session[]> {
  // Drop just-closed sessions up front (see closing.ts): /close kills the
  // process but it lingers for a poll or two, so without this a stopped session
  // flickers back into the list until pgrep stops seeing it.
  // Refresh the ps snapshot off the event loop before anything reads it
  // (listProcs/startTimeMsOf/commOf). Keeps the one per-scan `ps` from
  // blocking HTTP while a cold scan runs under load.
  await primeProcSnapshot();
  const claudeProcs = listClaudeProcs().filter((p) => !isClosing(p.pid));
  const codexProcs = listCodexProcs();
  // Batch-prime every candidate proc's cwd with a single `lsof` so the per-pid
  // cwdOf() calls in the claude + codex enrichment below hit the cache instead
  // of each spawning their own lsof — the largest single contributor to the
  // synchronous spawn storm. Codex pids are cheap to enumerate here (they read
  // the shared ps snapshot, no extra spawn).
  await Promise.all([
    primeCwds([
      ...claudeProcs.map((p) => p.pid),
      ...codexProcs.map((p) => p.pid),
    ]),
    primeOpenCodexRollouts(
      // App-server processes are not rows by themselves, but a writable rollout
      // descriptor is authoritative proof that a desktop frontend owns that
      // thread. Prime them too so those threads can surface as external rows.
      codexProcs.map((p) => p.pid),
    ),
  ]);
  const enriched = await Promise.all(
    claudeProcs.map(async (p) => {
      let cwd: string | null = await cwdOf(p.pid);
      let startedAt: number | null = startTimeMsOf(p.pid);
      // Prefer the authoritative ~/.claude/sessions/<pid>.json; the --resume
      // arg is stale and the newest-unclaimed heuristic can't disambiguate
      // multiple concurrent sessions sharing one cwd.
      const ps = readPidSession(p.pid);
      let sessionId: string | null = ps?.sessionId ?? null;
      // Authoritative = pid→sessionId came from the pidfile, so the live pane
      // we resolve for this pid is *known* to be running this session. The
      // --resume arg and the newest-unclaimed heuristic are guesses: the pane
      // may actually be running a different session (e.g. a long-lived
      // bare-`claude` that has moved on to other work). We only trust the
      // tmux target — for prompt detection and send-keys — when authoritative.
      const authoritative = !!ps?.sessionId;
      if (!sessionId) {
        const sm = p.cmd.match(
          new RegExp(`(?:--resume|-r)\\s+(${UUID.source})`),
        );
        sessionId = sm ? sm[1] : null;
      }
      if (ps?.cwd) cwd = ps.cwd;
      return { ...p, cwd, startedAt, sessionId, authoritative, boundAt: ps?.boundAt ?? null };
    }),
  );

  const claimed = new Set<string>(
    enriched.filter((e) => e.sessionId).map((e) => e.sessionId as string),
  );
  // pid → how that process came by its sessionId, for the collision tiebreak in
  // resolveSessionOwners. Kept as a side map rather than a Session field so the
  // REST payload stays byte-identical for clients.
  const claimByPid = new Map<number, SessionClaim>();
  for (const e of enriched) {
    claimByPid.set(e.pid, { authoritative: e.authoritative, boundAt: e.boundAt });
  }

  const overrides = await readTitleOverrides();
  const assigns = userAssignments();
  const delegatedSessionIds = codexDelegationSessionIds();
  const managedByName = new Map(listManaged().map((m) => [m.tmuxName, m] as const));
  const out: Session[] = [];
  for (const e of enriched) {
    let transcriptPath: string | null = null;
    let sessionId = e.sessionId;
    if (sessionId) {
      transcriptPath = await findTranscriptById(sessionId);
    } else if (e.cwd) {
      const r = await newestUnclaimedInCwd(e.cwd, claimed);
      if (r) {
        transcriptPath = r.path;
        sessionId = r.id;
        claimed.add(r.id);
      }
    }
    let last: SessionMsg | null = null;
    let lastAssistant: SessionMsg | null = null;
    let lastActivityAt: number | null = null;
    let lastUser: string | null = null;
    let lastUserAt: number | null = null;
    let liveModel: string | null = null;
    let lastTurn: AssistantSettings | null = null;
    if (transcriptPath) {
      // lastActivityAt means CONVERSATION activity, so it comes from the last
      // message's timestamp, not the file mtime. The transcript dir is synced
      // between hosts and the sync daemon rewrites mtimes hourly with no
      // content change (see .claude/diagnosis-idle-sessions-show-unread.md),
      // which made idle sessions resurface as Unread and flash busy for 12s.
      // mtime remains the fallback for a transcript with no parseable message.
      let mtimeMs: number | null = null;
      try {
        mtimeMs = statSync(transcriptPath).mtimeMs;
      } catch {}
      last = await previewLast(transcriptPath).catch(() => null);
      lastActivityAt = last?.ts ?? mtimeMs;
      const userTurn = await lastUserTurn(transcriptPath).catch(() => null);
      lastUser = userTurn?.text ?? null;
      lastUserAt = userTurn?.ts ?? null;
      lastTurn = await lastAssistantSettings(transcriptPath).catch(() => null);
      liveModel = lastTurn?.model ?? null;
      lastAssistant = await lastAssistantMsg(transcriptPath).catch(() => null);
    }
    // Prefer the transcript's live model; fall back to the launch `--model` arg
    // (always present on a lfg-managed session, so the badge shows instantly
    // before the first assistant turn). lfg switches model and effort by
    // relaunching with the flag, which writes nothing to the transcript until
    // the next turn — so a transcript older than this process loses to the flag.
    const model = modelAlias(liveLaunchSetting({
      flag: launchFlag(e.cmd, "--model"),
      transcript: liveModel,
      transcriptAt: lastTurn?.at ?? null,
      processStartedAt: e.startedAt,
    }));
    const effort = liveLaunchSetting({
      flag: launchFlag(e.cmd, "--effort"),
      transcript: lastTurn?.effort ?? null,
      transcriptAt: lastTurn?.at ?? null,
      processStartedAt: e.startedAt,
    });
    let health = computeStatus(lastAssistant, liveModel);
    const project = projectName(e.cwd);
    let title = (sessionId && overrides[sessionId]) || null;
    if (!title && transcriptPath) title = await firstPromptTitle(transcriptPath);
    if (!title) title = e.cwd ? basename(e.cwd) : project;
    const tmuxTarget =
      isHeadless(e.cmd) || !e.authoritative ? null : tmuxTargetForPid(e.pid);
    const tmuxName = tmuxTarget ? tmuxTarget.split(":")[0] : null;
    let nativeRetry = false;
    if (transcriptPath && tmuxTarget) {
      const observation = observeClaudePaneNotice(transcriptPath, await capturePaneAsync(tmuxTarget));
      if (observation.active) {
        nativeRetry = true;
        health = computeStatus(observation.active, liveModel);
        last = observation.active;
      }
    }
    const managedFields = managedFieldsForTmuxName(tmuxName, managedByName);
    const transcriptRecent =
      lastActivityAt != null && Date.now() - lastActivityAt < REST_BUSY_WINDOW_MS;
    const delegated = sessionId ? delegatedSessionIds.has(sessionId) : false;
    const paneBusy = sessionId ? lastPaneBusy(sessionId) : null;
    // The agent's own turn boundary beats the pane scrape when it has an opinion
    // (see turn-state.ts — the pane can be spoofed by an agent's own output).
    // Enumeration has already established a live process. The same reader must
    // answer for pane-less processes too, matching the journal and push watcher.
    //
    // `sessionTurnState`, not `transcriptTurnState`: this site used to read the
    // transcript alone while `journal-pump.ts` read hook+transcript, so the REST
    // baseline and the SSE journal derived `busy` from different inputs and could
    // disagree about the same session. It also carries the stall guard, and a
    // guard only one of the two consumers has is not a guard.
    const turn =
      transcriptPath
        ? await sessionTurnState({ sessionId, transcriptPath })
        : null;
    out.push({
      agent: "claude",
      control: sessionControl(tmuxTarget),
      source: sessionSource({
        agent: "claude",
        cmd: e.cmd,
        tmuxTarget,
        managed: managedFields.managed,
      }),
      pid: e.pid,
      cmd: e.cmd,
      cwd: e.cwd,
      project,
      title,
      lastUserText: lastUser,
      lastUserAt,
      sessionId,
      startedAt: e.startedAt,
      transcriptPath,
      lastActivityAt,
      busy: resolveBusy({ verdict: turn, paneBusy: paneBusy ?? transcriptRecent, delegated, nativeRetry }),
      last,
      // A headless `claude -p` (the report runner, or a dispatched agent
      // before it moved to its own tmux session) is a *descendant* of
      // whatever pane lfg runs in, so walking its parent chain resolves to
      // that unrelated pane. It has no TUI to drive — never give it a target.
      // We also withhold the target when the sessionId was *guessed* (no
      // pidfile): the resolved transcript and the live pane can be two
      // different conversations, so a prompt read from / message sent to that
      // pane would hit the wrong session.
      tmuxTarget,
      tmuxName,
      ...managedFields,
      assignedUser: tmuxName ? (assigns[tmuxName] ?? null) : null,
      model,
      effort,
      status: health.status,
      statusReason: health.statusReason,
      statusDetail: health.statusDetail,
    });
  }

  const liveOpenCodexPaths = new Set(
    codexProcs.flatMap((proc) => openCodexRolloutPaths(proc.pid)),
  );
  const codex = await codexThreads(liveOpenCodexPaths);
  const claimedCodex = new Set<string>();
  for (const p of codexProcs) {
    if (isClosing(p.pid)) continue; // just-closed — keep it out of the list
    // `codex app-server` processes (e.g. the one ChatGPT.app runs) are engines
    // driven by some other frontend, not user-facing TUI sessions. Their argv is
    // `codex app-server …` (no resume id, no `--` prompt), so they would
    // otherwise show as bare, transcript-less phantom sessions.
    if (/\bapp-server\b/.test(p.cmd)) continue;

    let cwd: string | null = await cwdOf(p.pid);
    let startedAt: number | null = startTimeMsOf(p.pid);
    const tmuxTarget = tmuxTargetForPid(p.pid);
    const tmuxName = tmuxTarget ? tmuxTarget.split(":")[0] : null;
    const managedRec = tmuxName ? managedByName.get(tmuxName) : undefined;
    const managedCodex = managedRec?.agent === "codex" ? managedRec : undefined;
    const resumeId =
      managedCodex?.sessionId ??
      p.cmd.match(new RegExp(`(?:^|\\s)resume\\s+(${UUID.source})`))?.[1] ??
      null;
    const forkedFromId =
      managedCodex && !managedCodex.sessionId
        ? managedCodex.forkedFrom ?? null
        : p.cmd.match(new RegExp(`(?:^|\\s)fork\\s+(${UUID.source})`))?.[1] ?? null;
    // Codex resume appends to an old rollout, so it MUST bind by the id we
    // already know. Falling through to pickCodexThread would reject that rollout
    // on the createdAt skew guard and make the live session disappear on re-scan.
    let sessionId = resumeId;
    let thread = pickKnownCodexThread(sessionId, codex, claimedCodex);
    // Codex fork mints a new rollout whose session_meta links back to the
    // source id. Bind that exact parent link before any cwd/prompt heuristic;
    // two forks from one parent disambiguate by each pane's spawn time plus the
    // claimed set.
    if (!thread) {
      thread = pickCodexForkThread(
        { forkedFromId, spawnedAt: managedCodex?.createdAt ?? startedAt },
        codex,
        claimedCodex,
      );
      if (thread) {
        sessionId = thread.id;
        if (managedCodex && !managedCodex.sessionId) {
          patchManaged(managedCodex.tmuxName, { sessionId: thread.id });
        }
      }
    }
    // The process's open rollout descriptors are a stronger ownership signal
    // than cwd + launch-time proximity. In particular, a promptless TUI can
    // delay creating its own rollout while an older nearby rollout already
    // exists, and a long-lived TUI can switch sessions without restarting.
    if (!thread) {
      thread = pickOpenCodexThread(
        new Set(openCodexRolloutPaths(p.pid)),
        codex,
        claimedCodex,
      );
      if (thread) {
        sessionId = thread.id;
        if (managedCodex && !managedCodex.sessionId) {
          patchManaged(managedCodex.tmuxName, { sessionId: thread.id });
        }
      }
    }
    const prompt = codexPromptFromCmd(p.cmd);
    if (!thread) {
      thread = pickCodexThread({ cwd, startedAt, prompt }, codex, claimedCodex);
      if (thread) sessionId = thread.id;
    }
    if (thread) {
      claimedCodex.add(thread.id);
      if (thread.cwd) cwd = thread.cwd;
      // Repair bindings saved by older hosts that let an in-process subagent
      // steal this pane. A known child ID is rejected above and the parent's
      // actual open rollout supplies the replacement.
      if (managedCodex && managedCodex.sessionId !== thread.id) {
        patchManaged(managedCodex.tmuxName, { sessionId: thread.id });
      }
    }

    const transcriptPath = thread?.path ?? (sessionId ? await findCodexTranscriptById(sessionId) : null);
    let last: SessionMsg | null = null;
    let lastAssistant: SessionMsg | null = null;
    let lastActivityAt: number | null = null;
    let lastUser: string | null = null;
    let lastUserAt: number | null = null;
    let liveModel: string | null = null;
    let liveEffort: string | null = null;
    if (transcriptPath) {
      // Conversation activity from the last message's ts, mtime only as
      // fallback — same rationale as the claude site above (synced mtimes lie).
      let mtimeMs: number | null = null;
      try {
        mtimeMs = statSync(transcriptPath).mtimeMs;
      } catch {}
      last = await previewLast(transcriptPath).catch(() => null);
      lastActivityAt = last?.ts ?? mtimeMs;
      const userTurn = await lastUserTurn(transcriptPath).catch(() => null);
      lastUser = userTurn?.text ?? null;
      lastUserAt = userTurn?.ts ?? null;
      const turnSettings = await lastCodexTurnSettings(transcriptPath).catch(() => null);
      liveModel = turnSettings?.model ?? null;
      liveEffort = turnSettings?.effort ?? null;
      // Status is graded from the last ASSISTANT turn, same as the claude site:
      // grading `last` (any role) meant sending into a usage-limited codex
      // session put a user row at the tail and erased its "blocked".
      lastAssistant = await lastAssistantMsg(transcriptPath).catch(() => null);
    }
    const project = projectName(cwd);
    let title = (sessionId && overrides[sessionId]) || null;
    if (!title && transcriptPath) title = await firstPromptTitle(transcriptPath);
    if (!title) title = cwd ? basename(cwd) : project;
    const transcriptRecent =
      lastActivityAt != null && Date.now() - lastActivityAt < REST_BUSY_WINDOW_MS;
    const delegated = sessionId ? delegatedSessionIds.has(sessionId) : false;
    const paneBusy = sessionId ? lastPaneBusy(sessionId) : null;
    // Match the journal pump's turn-state stack. In particular, Codex's pane can
    // briefly scrape as idle while its rollout still has an open `task_started`.
    // Letting that raw false become the REST baseline made the iOS client's next
    // poll fight the live journal and flip a genuinely running turn to Idle.
    // A CLI outside tmux has the same lifecycle records; silence is not idle.
    const turn =
      transcriptPath
        ? await sessionTurnState({ sessionId, transcriptPath })
        : null;
    const managedFields = managedFieldsForTmuxName(tmuxName, managedByName);
    const footerPane = tmuxTarget ? await capturePaneAsync(tmuxTarget) : null;
    out.push({
      agent: "codex",
      control: sessionControl(tmuxTarget),
      source: sessionSource({
        agent: "codex",
        cmd: p.cmd,
        tmuxTarget,
        managed: managedFields.managed,
      }),
      pid: p.pid,
      cmd: p.cmd,
      cwd,
      project,
      title,
      lastUserText: lastUser,
      lastUserAt,
      sessionId,
      startedAt,
      transcriptPath,
      lastActivityAt,
      busy: resolveBusy({ verdict: turn, paneBusy: paneBusy ?? transcriptRecent, delegated }),
      last,
      tmuxTarget,
      tmuxName,
      ...managedFields,
      assignedUser: tmuxName ? (assigns[tmuxName] ?? null) : null,
      // The native picker updates its footer immediately, but turn_context
      // retains the previous model until the next user turn. Prefer the live
      // footer so model menus do not revert their checkmark after a switch.
      model: codexModelFromPane(footerPane) ?? liveModel ?? p.cmd.match(/--model\s+(\S+)/)?.[1] ?? null,
      effort: codexEffortFromPane(footerPane) ?? liveEffort,
      ...computeStatus(lastAssistant, null),
    });
  }

  // A Codex app-server is a multi-thread engine, not one user-facing session,
  // so the process itself stays suppressed. Its writable rollout descriptors,
  // however, are the exact threads currently owned by that frontend. Surface
  // one read-only row per such rollout; app-servers with no owned rollout still
  // produce no phantom card.
  const externalCodexClaims = codexAppServerClaims({
    procs: codexProcs,
    threads: codex,
    openPathsByPid: new Map(
      codexProcs.map((proc) => [proc.pid, openCodexRolloutPaths(proc.pid)] as const),
    ),
    claimedIds: claimedCodex,
  });
  for (const { pid, cmd, thread } of externalCodexClaims) {
    claimedCodex.add(thread.id);
    const transcriptPath = thread.path;
    const [last, userTurn, turnSettings, lastAssistant] = await Promise.all([
      previewLast(transcriptPath).catch(() => null),
      lastUserTurn(transcriptPath).catch(() => null),
      lastCodexTurnSettings(transcriptPath).catch(() => null),
      lastAssistantMsg(transcriptPath).catch(() => null),
    ]);
    let mtimeMs: number | null = null;
    try {
      mtimeMs = statSync(transcriptPath).mtimeMs;
    } catch {}
    const lastActivityAt = last?.ts ?? thread.lastRecordAt ?? mtimeMs;
    const cwd = thread.cwd;
    const project = projectName(cwd);
    const title = overrides[thread.id]
      || await firstPromptTitle(transcriptPath)
      || (cwd ? basename(cwd) : project);
    const turn = await sessionTurnState({ sessionId: thread.id, transcriptPath });
    const delegated = delegatedSessionIds.has(thread.id);
    out.push({
      agent: "codex",
      control: "external",
      source: sessionSource({ agent: "codex", cmd, tmuxTarget: null, managed: false }),
      pid,
      cmd,
      cwd,
      project,
      title,
      lastUserText: userTurn?.text ?? null,
      lastUserAt: userTurn?.ts ?? null,
      sessionId: thread.id,
      startedAt: thread.createdAt,
      transcriptPath,
      lastActivityAt,
      busy: resolveBusy({ verdict: turn, paneBusy: false, delegated }),
      last,
      tmuxTarget: null,
      tmuxName: null,
      managed: false,
      assignedUser: null,
      model: turnSettings?.model ?? null,
      effort: turnSettings?.effort ?? null,
      ...computeStatus(lastAssistant, null),
    });
  }

  // Order by start time (stable), not recency: sorting by lastActivityAt made
  // panes reshuffle every time a session became the most-active one. startedAt
  // never changes for a live session, so positions stay put and a new session
  // just appends at the end. sessionId breaks ties deterministically.
  out.sort(
    (a, b) =>
      (a.startedAt ?? 0) - (b.startedAt ?? 0) ||
      (a.sessionId ?? "").localeCompare(b.sessionId ?? ""),
  );
  const deduped = resolveSessionOwners(out, (pid) => claimByPid.get(pid) ?? null);
  // Claude can bind its id after the fork request's wait window. Persist the
  // initial name on discovery too; later scans leave existing titles alone.
  for (const session of deduped) {
    const sourceId = session.tmuxName ? managedByName.get(session.tmuxName)?.forkedFrom : null;
    if (sourceId && session.sessionId && session.sessionId !== sourceId && !overrides[session.sessionId]) {
      try {
        session.title = await seedForkSessionTitle(session.sessionId, sourceId);
      } catch (error) {
        // A title-store failure must not hide every session in this snapshot.
        console.warn(`[fork] could not name ${session.sessionId}: ${error}`);
      }
    }
  }
  // Lease refresh needs only the authoritative live (sessionId, pid) claims.
  // Child-agent/background-process enrichment can walk large live transcripts,
  // so do not put that unrelated work on the resumable-list critical path.
  if (!enrichRunningWork) {
    resolvePaneOwners(deduped);
    return deduped;
  }
  // Claude-transcript work only: codex rollouts can never contain a Claude
  // `Agent` launch or a `backgroundTaskId`, and streaming one through that event
  // filter is not free — a large live rollout measured 858ms per scan on this
  // event loop, enough to starve the pump. Native Codex child agents are read
  // separately from rollout lineage below. Codex background terminals arrive
  // via the pane scrape (`lastPaneBackgroundProcessCount`) instead.
  const scansClaudeTranscript = (session: { agent?: string | null }): boolean =>
    !session.agent?.startsWith("codex");
  const transcriptBackgroundCounts = await claudeBackgroundProcessCounts(
    deduped.flatMap((session) =>
      session.transcriptPath && scansClaudeTranscript(session) ? [session.transcriptPath] : [],
    ),
  );
  const codexSubagentThreads = codex.map(codexSubagentThread);
  const workEnriched = await Promise.all(deduped.map(async (session) => {
    const agents = session.transcriptPath && scansClaudeTranscript(session)
      ? await listSubagentSessions(session.transcriptPath)
      : session.agent === "codex" && session.sessionId
        ? await listCodexSubagentSessions(
            session.sessionId,
            codexSubagentThreads,
          )
        : [];
    const transcriptBackgroundCount = session.transcriptPath
      ? transcriptBackgroundCounts.get(session.transcriptPath) ?? 0
      : 0;
    const paneBackgroundCount = session.sessionId
      ? lastPaneBackgroundProcessCount(session.sessionId) ?? 0
      : 0;
    return withSessionWorkActivity(
      session,
      agents,
      Math.max(transcriptBackgroundCount, paneBackgroundCount),
    );
  }));
  resolvePaneOwners(workEnriched);
  // Separate linked sessions expose a work count, while each row retains its
  // own turn state. Later child turns must not revive a completed parent.
  return withChildSessionActivity(workEnriched);
}

/**
 * One sessionId, one row. Drops every row but the rightful owner when two live
 * processes claim the same session.
 *
 * THIS IS NOT HYPOTHETICAL, and it is not the pane collision `resolvePaneOwners`
 * handles — these are different pids in different panes, each with its own
 * authoritative `~/.claude/sessions/<pid>.json` naming the same sessionId (an
 * in-TUI `/resume` of a session another live process is already on will do it).
 *
 * A duplicate id is corrupting rather than merely untidy, because sessionId is
 * the key for essentially everything downstream: the push watcher's per-session
 * `prior` map, journal delta baselines, unread state, leases, sendq. In the push
 * watcher the two rows overwrite each other's memory every tick, so their
 * differing observations read as a state change — one pane idle at the composer
 * and one pane sitting on an AskUserQuestion produced a "needs input" push every
 * ~12s, forever, for a session nobody had asked anything of.
 *
 * There are two collision shapes and they want OPPOSITE tiebreaks, which is why
 * this takes the claim and not just a timestamp:
 *
 *  - Both claims AUTHORITATIVE (each pid's own pidfile names the id). The later
 *    binding is the live one — a `/resume` takes the session over — so newest
 *    `boundAt` wins. This is the reelly case.
 *  - Claims GUESSED (no readable pidfile yet, so the id came from the `--resume`
 *    arg or newest-unclaimed-in-cwd). `claude --resume X --fork-session` forks
 *    carry X on the command line while genuinely owning a *different* id, so for
 *    the first moments of a fork's life every fork looks like the parent. Here
 *    the OLDEST process is the real owner and the newcomers are the forks, so
 *    oldest `startedAt` wins — and a guess never beats an authoritative claim.
 *
 * Every term is immutable for a given process, so the winner cannot flap between
 * ticks — which matters, since a flapping winner would recreate the exact
 * phantom-transition storm this exists to remove. Exported for tests.
 */
export type SessionClaim = { authoritative: boolean; boundAt: number | null };

export function resolveSessionOwners(
  sessions: Session[],
  claimOf: (pid: number) => SessionClaim | null = () => null,
): Session[] {
  const byId = new Map<string, Session[]>();
  for (const s of sessions) {
    if (!s.sessionId) continue;
    const g = byId.get(s.sessionId);
    if (g) g.push(s);
    else byId.set(s.sessionId, [s]);
  }
  const losers = new Set<Session>();
  for (const [sessionId, group] of byId) {
    if (group.length <= 1) continue;
    // Ranked descending: bigger tuple wins. `startedAt` is NEGATED for guesses so
    // the same "bigger wins" comparison expresses oldest-first for them.
    const rank = (s: Session): [number, number, number] => {
      const claim = claimOf(s.pid);
      return claim?.authoritative
        ? [1, claim.boundAt ?? s.startedAt ?? 0, -s.pid]
        : [0, -(s.startedAt ?? 0), -s.pid];
    };
    const winner = group.reduce((a, b) => {
      const ra = rank(a);
      const rb = rank(b);
      for (let i = 0; i < ra.length; i++) if (rb[i]! !== ra[i]!) return rb[i]! > ra[i]! ? b : a;
      return a;
    });
    console.warn(
      `[sessions] ${group.length} live processes claim session ${sessionId} (pids ${group
        .map((g) => g.pid)
        .join(", ")}) — keeping pid ${winner.pid}`,
    );
    for (const s of group) if (s !== winner) losers.add(s);
  }
  return losers.size ? sessions.filter((s) => !losers.has(s)) : sessions;
}

// One pane, one sendable session. Several pids routinely resolve to the same
// pane — a Claude TUI spawns a transient daemon, bg-pty-host/bg-spare workers,
// and (in branch view) the detached child that actually fronts the pane, all
// descendants of the pane's process.
//
// This used to drop the target from ALL of them rather than guess, which made
// the pane unsendable and 409'd every follow-up with no explanation. Guessing
// is in fact strictly better than refusing: the keys land in whatever the pane
// fronts either way, so the only thing at stake is which row we label sendable
// and which transcript deliver() confirms against — and a wrong guess merely
// leaves the send unconfirmed ("queued") instead of blocking it outright.
//
// The fronted conversation is the one being written to, so rank by transcript
// recency and keep the newest. Workers (no sessionId, no activity) can never
// win. Exported for tests.
export function resolvePaneOwners(sessions: Session[]): void {
  const byTarget = new Map<string, Session[]>();
  for (const s of sessions) {
    if (!s.tmuxTarget) continue;
    const g = byTarget.get(s.tmuxTarget);
    if (g) g.push(s);
    else byTarget.set(s.tmuxTarget, [s]);
  }
  for (const [target, group] of byTarget) {
    if (group.length <= 1) continue;
    // A real conversation has both an id and a transcript that has been written
    // to; the daemon's helper processes have neither.
    const live = group.filter((s) => s.sessionId && s.lastActivityAt != null);
    let winner: Session | undefined;
    if (live.length > 0) {
      winner = live.reduce((a, b) =>
        (b.lastActivityAt ?? 0) > (a.lastActivityAt ?? 0) ? b : a,
      );
    } else {
      // Nothing looks live — fall back to whoever holds the pane's terminal.
      const paneTty = paneTtyForTarget(target);
      winner = group.find((s) => paneTty != null && ttyOf(s.pid) === paneTty);
    }
    console.warn(
      `[sessions] ${group.length} sessions map to pane ${target} (pids ${group
        .map((g) => g.pid)
        .join(", ")}) — fronting ${winner ? `pid ${winner.pid}` : "none"}`,
    );
    for (const s of group) if (s !== winner) s.tmuxTarget = null;
  }
}

// `claude -p` / `--print` runs headless (no TUI). pgrep gives us the full
// argv, so match the flag as a whole token.
function isHeadless(cmd: string): boolean {
  return /(^|\s)(-p|--print)(\s|$)/.test(cmd);
}

export async function resolveTranscript(sessionId: string): Promise<string | null> {
  if (!UUID.test(sessionId)) return null;
  return (await findTranscriptById(sessionId)) ?? findCodexTranscriptById(sessionId);
}

// The cwd a claude transcript was recorded in. Every claude JSONL line carries a
// top-level `cwd`, so the first parseable line tells us where to relaunch a
// resumed session. Read only the head — the cwd is stable for the whole file.
export async function cwdForTranscript(path: string): Promise<string | null> {
  try {
    const text = await Bun.file(path).slice(0, 64 * 1024).text();
    for (const line of text.split("\n")) {
      if (!line.trim()) continue;
      try {
        const x = JSON.parse(line) as {
          type?: string;
          cwd?: string;
          payload?: { cwd?: string };
        };
        if (typeof x.cwd === "string" && x.cwd) return x.cwd;
        if (x.type === "session_meta" && typeof x.payload?.cwd === "string" && x.payload.cwd)
          return x.payload.cwd;
      } catch {}
    }
  } catch {}
  return null;
}

export type ResumableSession = {
  agent: "claude" | "codex";
  sessionId: string;
  cwd: string | null;
  project: string;
  title: string;
  lastActivityAt: number | null;
  /**
   * The row's preview line. On the plain resumable page, the last genuine user
   * turn. On a SEARCH page, the turn the hit was found in when the match came
   * from the user's turns rather than the title/preview — clients match on
   * this field, and the user gets to see why the row is there.
   */
  lastUserText: string | null;
  /**
   * The model this conversation last ran on, read off its transcript in the same
   * shape a LIVE row reports (claude → short alias, codex → the raw id). null
   * when the transcript has no assistant turn to read it from.
   *
   * Optional because `searchResumable` builds its rows from the search index,
   * which does not carry a model: indexing one would mean a backward scan of
   * every transcript in the corpus (5,318 files) on the single Bun event loop,
   * where `listResumable` pays it only for the page it enriches.
   */
  model?: string | null;
  /**
   * Server-computed session state, alongside `busy` and `status`: this transcript
   * has no live process **on this host**. `listResumable` establishes it by
   * excluding the live-session ids, so it is a derivation, not a constant.
   *
   * Scope matters, and it is not the server's to widen: `~/.claude/projects` is
   * SYNCED between hosts and a server has no peer awareness (hosts are
   * client-side config), so host B enumerates host A's transcripts and would
   * call A's *running* session closed. Only a client, which polls every host,
   * can drop that phantom — see `MultiHost.reconcileResumable`. Read this field
   * as "closed here", and let the client's cross-host merge decide "closed".
   */
  closed: true;
  /**
   * When THIS host last saw the session running (ms), from its ran-here ledger;
   * null if it never did. Every host lists every closed transcript, so clients
   * give the row to the host with the latest answer: a fork or tool switch from
   * it then runs where the session came from. Per host by design — see
   * `ran-here.ts`. Optional: older hosts omit it.
   */
  lastRunHereAt?: number | null;
};

export type ResumablePage = {
  sessions: ResumableSession[];
  nextBefore: number | null;
  /** B12: every closed session the list pages through (first page only; null
   * until the background count lands). See `src/resumable-total.ts`. */
  total?: number | null;
};

// B12: the closed count per hidden-folder set, counted in the background (one
// lease read per transcript is too much for every request).
const resumableTotals = createTotalCache(async (key) => {
  const exclude: string[] = JSON.parse(key);
  if (exclude.length > 0) {
    const entries = matchingEntries(await refreshSearchIndex(), [], null).filter((e) => !hidesCwd(e.cwd, exclude));
    return countClosed(entries.map((e) => ({ id: e.sessionId, path: e.path })), anyFreshAt);
  }
  const candidates = await collectResumableCandidates();
  return countClosed(candidates.map((c) => ({ id: c.id, path: c.path })), anyFreshAt);
});

// Recently-active claude sessions that are NOT currently live — the closed /
// rebooted-away conversations a user can bring back with `claude --resume`.
// pgrep-based listSessions() only ever shows running procs, so after the box
// reboots (tmux server + every claude proc gone) the live list is empty even
// though all the transcripts survive on disk. This reads those transcripts so
// the UI can offer to resume one. Newest first, cursor-paged — enriching every
// historical transcript in a single response would be needlessly slow.
export type ResumableCandidate = {
  agent: "claude" | "codex";
  id: string;
  path: string;
  mtime: number;
  cwdHint?: string | null;
  firstUserText?: string | null;
};

/**
 * Make every session this host can currently see hold a current lease.
 *
 * This is the precondition behind the ONE definition of closed: nothing holds a
 * fresh lease. There is no second liveness input — no caller-supplied live-id
 * set, no local process check. Without refreshing leases here the invariant "a
 * live session is never returned as closed" would depend on a 30s background
 * loop having already run, and the failure direction is the bad one: hiding a
 * live agent and offering a resume that would double-spawn.
 *
 * Neither caller is hot (they back the resumable page and search, not the
 * session list), so an enumeration plus N stat-sized lease ops is the right
 * price for removing a whole class of disagreement.
 */
export function mayRefreshLiveLease(
  sessionId: string | null,
  pid: number,
  closing: (pid: number) => boolean = isClosing,
): boolean {
  return !!sessionId && !closing(pid);
}

async function refreshLeasesForLiveSessions(mark: (step: string) => void = () => {}): Promise<void> {
  try {
    // Reuse the shared session-list scan when there is a fresh or in-flight
    // one. In the server the journal pump lists sessions every second and the
    // cache lives 1.5s, so this returns at once or joins the scan already
    // running; a session that started in the last couple of seconds may be
    // missed, and the client drops closed rows that are live on any host
    // anyway. A private scan here cost ~1.6s in-process and 5-10s on the busy
    // server, on every closed-list page (2026-10-16). With no shared scan (a
    // cold process, tests), fall back to a lightweight private scan rather than
    // starting the full enrichment one.
    const shared = sharedListSessions();
    const live = shared ? await shared : await listSessionsUncached({ enrichRunningWork: false });
    mark(shared ? "scan-shared" : "scan-private");
    // All at once, not one after another: each lease is a few small awaits,
    // and on the busy server every await queues behind the pump, so 27 serial
    // refreshes took 1.2-3.6 s where the same work takes 0.2 s alone.
    await Promise.all(
      live.map((s) =>
        // listSessions is briefly cached. A close can tombstone the pid after the
        // cached row was produced but before resumable search refreshes leases.
        // Re-check at the side effect boundary or that stale row recreates the
        // lease releaseLease just removed, hiding the newly closed session for the
        // full 90-second freshness window.
        mayRefreshLiveLease(s.sessionId, s.pid) ? ensureLease(s.sessionId!, s.pid).catch(() => false) : Promise.resolve(false),
      ),
    );
  } catch {
    // Enumeration failed: fall through and read whatever leases exist. A stale
    // lease is still fresh for up to LEASE_FRESH_MS, so a transient failure
    // cannot flip a running session to closed.
  }
}

/**
 * Every transcript on this host as an unenriched candidate, newest first.
 *
 * Cheap by construction — a readdir plus one stat per file — so callers only pay
 * the title/cwd read cost for the rows they actually return. A synced transcript
 * can exist under more than one encoded project directory; sessionId is
 * authoritative and the newest copy wins, so pagination never returns the same
 * conversation twice.
 */
export async function collectResumableCandidates(): Promise<ResumableCandidate[]> {
  let dirs: string[] = [];
  const projectsDir = claudeProjectsDir();
  try {
    dirs = await readdir(projectsDir);
  } catch {}
  const byId = new Map<string, ResumableCandidate>();
  for (const d of dirs) {
    if (isChatProviderDirectory(d)) continue;
    let files: string[];
    try {
      files = await readdir(join(projectsDir, d));
    } catch {
      continue;
    }
    for (const f of files) {
      if (!f.endsWith(".jsonl")) continue;
      const id = f.replace(/\.jsonl$/, "");
      // Whole-name UUID match, not UUID.test: a Syncthing conflict copy
      // ("<uuid>.sync-conflict-<stamp>.jsonl") contains a UUID substring but is
      // a duplicate of the real transcript and can't be `--resume`d by its name.
      if (!UUID_EXACT.test(id) || isChatProviderSession(id)) continue;
      const path = join(projectsDir, d, f);
      let mtime = 0;
      try {
        mtime = statSync(path).mtimeMs;
      } catch {
        continue;
      }
      const prev = byId.get(id);
      if (!prev || mtime > prev.mtime) byId.set(id, { agent: "claude", id, path, mtime });
    }
  }
  for (const thread of await codexThreads()) {
    if (!UUID_EXACT.test(thread.id)) continue;
    const mtime = thread.updatedAt ?? thread.createdAt ?? 0;
    const prev = byId.get(thread.id);
    if (!prev || mtime > prev.mtime) {
      byId.set(thread.id, {
        agent: "codex",
        id: thread.id,
        path: thread.path,
        mtime,
        cwdHint: thread.cwd,
        firstUserText: thread.firstUserText,
      });
    }
  }
  const candidates = [...byId.values()];
  candidates.sort((a, b) => b.mtime - a.mtime);
  return candidates;
}

/**
 * The model a closed session last ran on, in the same shape `listSessions`
 * reports for a live row: claude collapses to a short alias (`opus`), codex
 * keeps its raw id (`gpt-5.6-sol`) because there is no alias family for it.
 * Mirrors the live derivation at the `model:` field of `listSessions`.
 */
async function modelForCandidate(c: ResumableCandidate): Promise<string | null> {
  if (c.agent === "codex") return lastCodexModel(c.path).catch(() => null);
  return modelAliasForTranscript(c.path).catch(() => null);
}

/** Read a candidate's searchable/displayable metadata off its transcript. */
async function enrichCandidate(
  c: ResumableCandidate,
  overrides: Record<string, string>,
): Promise<ResumableSession> {
  const cwd = c.cwdHint ?? (await cwdForTranscript(c.path).catch(() => null));
  let title = overrides[c.id] || null;
  if (!title) title = await firstPromptTitle(c.path).catch(() => null);
  if (!title) title = c.firstUserText?.slice(0, TITLE_MAX) ?? null;
  if (!title) title = cwd ? basename(cwd) : "—";
  return {
    agent: c.agent,
    sessionId: c.id,
    cwd,
    project: projectName(cwd),
    title,
    lastActivityAt: c.mtime,
    lastUserText: await lastUserText(c.path).catch(() => null),
    model: await modelForCandidate(c),
    // Earned, not assumed: nothing holds a fresh lease on this session.
    closed: true,
    lastRunHereAt: ranHereAt(c.id),
  };
}

export async function listResumable(
  opts: {
    limit?: number;
    before?: number | null;
    exclude?: string[];
    /** Filled with [step, ms since start] for the response's Server-Timing header. */
    marks?: [string, number][];
  } = {},
): Promise<ResumablePage> {
  const t0 = performance.now();
  const mark = (step: string) => opts.marks?.push([step, performance.now() - t0]);
  const limit = Math.max(1, Math.min(100, opts.limit ?? 30));
  const exclude = normalizeExcludes(opts.exclude);
  await refreshLeasesForLiveSessions(mark);
  mark("leases");
  const before = typeof opts.before === "number" && Number.isFinite(opts.before) ? opts.before : null;
  const total = before == null ? resumableTotals.get(JSON.stringify(exclude)) : undefined;
  // Excluding by cwd needs a cwd for every candidate BEFORE the page fills, and
  // candidates are deliberately unenriched (readdir + stat, no reads). The
  // search index already carries cwd for the whole corpus and refreshes
  // incrementally, so the exclude path pages over it — filter BEFORE paginate,
  // which is the entire point: filtering the page after the fact starves the
  // list when one churny population (gbrain autopilot) owns the newest-mtime
  // window. Only the surviving rows pay enrichment, same as the plain path.
  if (exclude.length > 0) {
    const overrides = await readTitleOverrides();
    const index = applyTitleOverrides(await refreshSearchIndex(), overrides);
    const entries = matchingEntries(index, [], before).filter((e) => !hidesCwd(e.cwd, exclude));
    mark("candidates");
    const page: IndexEntry[] = [];
    let nextBefore: number | null = null;
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i];
      if (await anyFreshAt(e.sessionId, e.path)) continue;
      page.push(e);
      if (page.length >= limit) {
        nextBefore = entries.length > i + 1 ? e.mtime : null;
        break;
      }
    }
    mark("fill");
    const out: ResumableSession[] = [];
    for (const e of page)
      out.push(
        await enrichCandidate(
          { agent: e.agent, id: e.sessionId, path: e.path, mtime: e.mtime, cwdHint: e.cwd },
          overrides,
        ),
      );
    mark("enrich");
    return { sessions: out, nextBefore, ...(total !== undefined ? { total } : {}) };
  }
  const candidates = (await collectResumableCandidates()).filter(
    (c) => before == null || c.mtime < before,
  );
  mark("candidates");
  const page: ResumableCandidate[] = [];
  let nextBefore: number | null = null;
  for (let i = 0; i < candidates.length; i++) {
    const c = candidates[i];
    // THE definition of closed: nothing holds a fresh lease on this session.
    // Was `foreignFreshAt` — a peer-only question that relied on `exclude` to
    // cover local liveness. `ensureLease` now writes a lease for every session
    // this host enumerates, so local and remote are the same fact and get the
    // same question.
    if (await anyFreshAt(c.id, c.path)) continue;
    page.push(c);
    if (page.length >= limit) {
      nextBefore = candidates.length > i + 1 ? c.mtime : null;
      break;
    }
  }
  mark("fill");
  const overrides = await readTitleOverrides();
  const out: ResumableSession[] = [];
  for (const c of page) out.push(await enrichCandidate(c, overrides));
  mark("enrich");
  return { sessions: out, nextBefore, ...(total !== undefined ? { total } : {}) };
}

// ---------------------------------------------------------------------------
// Search across EVERY session, not just the page the client has loaded.
// ---------------------------------------------------------------------------
//
// `listResumable` enriches only the newest `limit` transcripts, which is why the
// client's search could only ever see what it had already paged in. Search needs
// the searchable fields for the whole corpus, so it keeps a metadata index
// (`src/session-index.ts`) and refreshes it incrementally: a stat pass over
// every transcript, then a read of only the ones whose (path, mtime) changed.
//
// Measured on the real corpus (5,318 transcripts, 1.4 GB): enumerate 10 ms, full
// cold build 431 ms at concurrency 24, steady-state refresh a stat pass plus a
// handful of reads. That is cheap enough to run inline on a search request —
// which is deliberate. A background `setInterval` over a growing collection is
// exactly the fan-out this repo bans on the single Bun event loop.

// Exported for tests: `PATHS.data` is resolved when `config.ts` is first
// imported, so a test that recomputes this path from its own env can disagree
// with the module under test depending on file load order.
export const SEARCH_INDEX_PATH = join(PATHS.data, "session-search-index.json");
export const CONTENT_INDEX_PATH = join(PATHS.data, "session-content.sqlite");
let contentIndex: SessionContentIndex | null = null;
let contentRefreshInFlight: Promise<void> | null = null;
let contentFreshUntil = 0;
let stopContentWatcher: (() => void) | null = null;
let transcriptSearchSyncInFlight: Promise<void> | null = null;
const rankedPager = new RankedSearchPager();

function contentStore(): SessionContentIndex {
  return contentIndex ??= new SessionContentIndex(CONTENT_INDEX_PATH);
}

export function searchProse(line: string, state: unknown) {
  // A Claude tool result may include a stray text block alongside its
  // `tool_result` block. The whole row is machinery, even if normalized as text.
  if (line.includes('"toolUseResult"')) return [];
  return normalizeLineMessages(line, state as CodexNormalizationState)
    .filter((message) =>
      (message.role === "user" || message.role === "assistant") &&
      message.kind === "text" && !message.apiError &&
      !!message.text.trim() &&
      !(message.role === "user" &&
        (message.text.trimStart().startsWith("<") || INTERRUPT_MARKER.test(message.text.trim()))) &&
      !/^!\[[^\]]*\]\([^)]*\)$/.test(message.text.trim()))
    .map((message) => ({ role: message.role as "user" | "assistant", text: message.text, ts: message.ts }));
}

async function reconcileContentIndex(entries: IndexEntry[], forcedPaths: ReadonlySet<string> = new Set()): Promise<void> {
  if (forcedPaths.size === 0 && Date.now() < contentFreshUntil) return;
  if (contentRefreshInFlight) {
    await contentRefreshInFlight;
    if (forcedPaths.size > 0) {
      contentFreshUntil = 0;
      return reconcileContentIndex(entries, forcedPaths);
    }
    return;
  }
  const run = contentStore().reconcile(entries.map((entry) => ({
    sessionId: entry.sessionId, path: entry.path, mtime: entry.mtime,
  })), searchProse, createCodexNormalizationState, forcedPaths).then(() => {
    contentFreshUntil = Date.now() + searchIndexTtlMs;
  });
  contentRefreshInFlight = run;
  try { await run; }
  finally { if (contentRefreshInFlight === run) contentRefreshInFlight = null; }
}

/** Watch for fresh transcripts, and periodically repair missed filesystem events. */
export function startTranscriptSearchSync(): () => void {
  if (stopContentWatcher) return stopContentWatcher;
  stopContentWatcher = watchTranscriptRoots(
    [claudeProjectsDir(), codexSessionsDir()],
    async (changedPaths) => {
      const run = (async () => {
        searchIndexFreshUntil = 0;
        contentFreshUntil = 0;
        await reconcileContentIndex(await refreshSearchIndex(), changedPaths);
      })();
      transcriptSearchSyncInFlight = run;
      try { await run; }
      finally { if (transcriptSearchSyncInFlight === run) transcriptSearchSyncInFlight = null; }
    },
  );
  return () => { stopContentWatcher?.(); stopContentWatcher = null; };
}

export function transcriptSearchSyncing(): boolean {
  return transcriptSearchSyncInFlight != null;
}

/** Fresh ranked search, or a stable continuation of its first-page snapshot. */
export async function rankedSearchResumable(opts: {
  q: string; limit?: number; cursor?: string | null; exclude?: string[];
}): Promise<{ sessions: ReturnType<typeof rankSessions>; nextCursor: string | null } | null> {
  const q = opts.q.trim();
  const limit = Math.max(1, Math.min(100, opts.limit ?? 30));
  const exclude = normalizeExcludes(opts.exclude);
  const excludeKey = JSON.stringify(exclude);
  if (opts.cursor) return rankedPager.next(opts.cursor, q, excludeKey, limit);
  if (!q) return { sessions: [], nextCursor: null };
  await refreshLeasesForLiveSessions();
  const overrides = await readTitleOverrides();
  const entries = applyTitleOverrides(await refreshSearchIndex(), overrides);
  await reconcileContentIndex(entries);
  const hits = contentStore().hits(queryTerms(q));
  const ranked = rankSessions(entries, hits, q, (cwd) => hidesCwd(cwd, exclude));
  const pathById = new Map(entries.map((entry) => [entry.sessionId, entry.path]));
  const closed: Array<(typeof ranked)[number] & { lastRunHereAt: number | null }> = [];
  for (const row of ranked) {
    const path = pathById.get(row.sessionId);
    if (path && !(await anyFreshAt(row.sessionId, path)))
      closed.push({ ...row, lastRunHereAt: ranHereAt(row.sessionId) });
  }
  return rankedPager.first(q, excludeKey, closed, limit);
}
/** How many transcripts to enrich at once. Bounded so a cold build yields. */
const SEARCH_ENRICH_CONCURRENCY = 24;

/**
 * How long a just-refreshed index is served without re-checking the disk.
 *
 * Search is typed, so one query is a BURST of requests, and the enumeration is
 * not free even when nothing changed: `codexThreads()` reads the head of every
 * rollout file, measured at ~170 ms on the real corpus. Paying that per
 * keystroke would stall the single Bun event loop that serves all HTTP. Results
 * being up to this stale is invisible — a session that ended two seconds ago is
 * still in the live list.
 *
 * Zero under `bun test` so fixtures written mid-test are seen immediately.
 */
let searchIndexTtlMs = process.env.NODE_ENV === "test" ? 0 : 3_000;

let searchIndexCache: IndexEntry[] | null = null;
let searchIndexFreshUntil = 0;
let searchRefreshInFlight: Promise<IndexEntry[]> | null = null;

async function loadSearchIndex(): Promise<IndexEntry[]> {
  if (searchIndexCache) return searchIndexCache;
  try {
    const f = Bun.file(SEARCH_INDEX_PATH);
    searchIndexCache = (await f.exists()) ? parseIndexFile(await f.json()) : [];
  } catch {
    // A truncated or half-written index costs one rebuild, never a failed search.
    searchIndexCache = [];
  }
  return searchIndexCache;
}

async function persistSearchIndex(entries: IndexEntry[]): Promise<void> {
  try {
    await Bun.write(SEARCH_INDEX_PATH, JSON.stringify(serializeIndex(entries)));
  } catch {
    // Persisting is an optimization; an unwritable data dir must not fail a search.
  }
}

/**
 * Bring the index up to date with the transcripts on disk and return it.
 *
 * Coalesced: concurrent searches (a client types four characters) share one
 * refresh rather than each walking the corpus.
 */
async function refreshSearchIndex(): Promise<IndexEntry[]> {
  if (searchIndexCache && Date.now() < searchIndexFreshUntil) return searchIndexCache;
  if (searchRefreshInFlight) return searchRefreshInFlight;
  const run = (async () => {
    const prev = await loadSearchIndex();
    const candidates = await collectResumableCandidates();
    const plan = planRefresh(
      prev,
      candidates.map((c) => ({ agent: c.agent, sessionId: c.id, path: c.path, mtime: c.mtime })),
    );
    if (plan.stale.length === 0 && plan.dropped === 0) {
      searchIndexFreshUntil = Date.now() + searchIndexTtlMs;
      return prev;
    }

    const byId = new Map(candidates.map((c) => [c.id, c]));
    const enriched: IndexEntry[] = [];
    // No title overrides here: they live in their own file and change without
    // touching the transcript, so baking one in would freeze a renamed session's
    // old title into the index. They are overlaid at query time instead.
    const noOverrides: Record<string, string> = {};
    let next = 0;
    await Promise.all(
      Array.from({ length: Math.min(SEARCH_ENRICH_CONCURRENCY, plan.stale.length) }, async () => {
        while (next < plan.stale.length) {
          const item = plan.stale[next++];
          const candidate = byId.get(item.sessionId);
          if (!candidate) continue;
          try {
            const s = await enrichCandidate(candidate, noOverrides);
            enriched.push({
              agent: item.agent,
              sessionId: item.sessionId,
              path: item.path,
              mtime: item.mtime,
              cwd: s.cwd,
              project: s.project,
              title: s.title,
              lastUserText: s.lastUserText,
              userText: await indexedUserText(candidate.path).catch(() => ""),
            });
          } catch {
            // A transcript that vanished mid-refresh (Syncthing churn) simply
            // doesn't enter the index; the next refresh picks it up if it returns.
          }
        }
      }),
    );

    const merged = [...plan.reuse, ...enriched];
    searchIndexCache = merged;
    searchIndexFreshUntil = Date.now() + searchIndexTtlMs;
    await persistSearchIndex(merged);
    return merged;
  })();
  searchRefreshInFlight = run;
  try {
    return await run;
  } finally {
    if (searchRefreshInFlight === run) searchRefreshInFlight = null;
  }
}

/**
 * Closed sessions matching `q`, drawn from the entire corpus, newest first and
 * cursor-paged exactly like `listResumable` — same page shape, same `before` /
 * `nextBefore` contract, same "closed = nothing holds a fresh lease" rule. The
 * client can therefore feed the result through the same cross-host reconcile.
 */
export async function searchResumable(
  opts: { q: string; limit?: number; before?: number | null; exclude?: string[] },
): Promise<ResumablePage> {
  const limit = Math.max(1, Math.min(100, opts.limit ?? 30));
  const exclude = normalizeExcludes(opts.exclude);
  const before =
    typeof opts.before === "number" && Number.isFinite(opts.before) ? opts.before : null;
  const terms = queryTerms(opts.q ?? "");
  if (terms.length === 0) return listResumable({ limit, before, exclude });

  await refreshLeasesForLiveSessions();
  const overrides = await readTitleOverrides();
  const index = applyTitleOverrides(await refreshSearchIndex(), overrides);
  const matches = matchingEntries(index, terms, before).filter((e) => !hidesCwd(e.cwd, exclude));

  const page: IndexEntry[] = [];
  let nextBefore: number | null = null;
  for (let i = 0; i < matches.length; i++) {
    const m = matches[i];
    if (await anyFreshAt(m.sessionId, m.path)) continue;
    page.push(m);
    if (page.length >= limit) {
      nextBefore = matches.length > i + 1 ? m.mtime : null;
      break;
    }
  }

  return {
    sessions: page.map((m) => ({
      agent: m.agent,
      sessionId: m.sessionId,
      cwd: m.cwd,
      project: m.project,
      title: m.title,
      lastActivityAt: m.mtime,
      // On a search page this is the PREVIEW for the hit: the real last turn
      // when the row matched on a field it carries, else the turn the match
      // was found in. See `searchPreview`.
      lastUserText: searchPreview(m, terms),
      closed: true,
      lastRunHereAt: ranHereAt(m.sessionId),
    })),
    nextBefore,
  };
}

/** Test seam: drop the in-process index so the next search rereads from disk. */
export function resetSearchIndexCacheForTests(): void {
  searchIndexCache = null;
  searchIndexFreshUntil = 0;
  searchRefreshInFlight = null;
}

export function resetContentIndexForTests(): void {
  contentIndex?.close();
  contentIndex = null;
  contentFreshUntil = 0;
  contentRefreshInFlight = null;
}

/** Test seam: exercise the burst-coalescing window, which is 0 under `bun test`. */
export function setSearchIndexTtlForTests(ms: number): void {
  searchIndexTtlMs = ms;
  searchIndexFreshUntil = 0;
}

/**
 * Normalize a whole JSONL transcript without ever holding it in memory at once.
 *
 * The bounded tail path can afford `slice().text()`; an unbounded read cannot.
 * One string of a 511 MB Codex rollout, plus the line array `split` makes from
 * it, peaked at ~2 GB of RSS for a page of 220 messages — two concurrent calls
 * put the host over its 4 GB ceiling, and every ceiling kill drops all
 * `/api/events` streams. Streaming keeps peak at O(chunk + kept messages);
 * the messages themselves are what the caller asked for.
 */
async function streamNormalizedMessages(
  file: ReturnType<typeof Bun.file>,
  codexState: CodexNormalizationState,
): Promise<SessionMsg[]> {
  const msgs: SessionMsg[] = [];
  const decoder = new TextDecoder();
  // Carry BYTES, not a string. Appending each chunk to a `carry` string and
  // scanning it re-flattens a growing rope on every chunk: measured on the
  // 511 MB rollout that was slower AND hungrier than reading the whole file.
  // Rows here average ~137 KB, so a line routinely spans several chunks.
  let pending: Uint8Array[] = [];
  let pendingLen = 0;

  const take = (line: string) => {
    if (line) msgs.push(...normalizeLineMessages(line, codexState));
  };

  // Join the carried head of a record to its tail and decode the whole row at
  // once. A UTF-8 scalar can never straddle the `\n` these are split on, so
  // every other subarray is safe to decode on its own, uncopied.
  const joinPending = (tail: Uint8Array): string => {
    const buf = new Uint8Array(pendingLen + tail.length);
    let at = 0;
    for (const part of pending) {
      buf.set(part, at);
      at += part.length;
    }
    buf.set(tail, at);
    pending = [];
    pendingLen = 0;
    return decoder.decode(buf);
  };

  for await (const chunk of file.stream()) {
    let from = 0;
    let nl = chunk.indexOf(0x0a, from);
    while (nl >= 0) {
      const body = chunk.subarray(from, nl);
      take(pendingLen > 0 ? joinPending(body) : decoder.decode(body));
      from = nl + 1;
      nl = chunk.indexOf(0x0a, from);
    }
    if (from < chunk.length) {
      // Copy before retaining: a stream may hand back a reused buffer.
      const rest = chunk.subarray(from);
      const kept = new Uint8Array(rest.length);
      kept.set(rest);
      pending.push(kept);
      pendingLen += kept.length;
    }
  }
  // A transcript whose final row has no trailing newline still has that row.
  if (pendingLen > 0) take(joinPending(new Uint8Array(0)));
  return msgs;
}

// Recent normalized messages for an initial render (tail of the file).
export async function recentMessages(
  path: string,
  limit = 40,
  opts: { maxBytes?: number | null } = {},
): Promise<SessionMsg[]> {
  const file = Bun.file(path);
  const size = file.size;
  const maxBytes = opts.maxBytes === undefined ? 256 * 1024 : opts.maxBytes;
  if (maxBytes == null) {
    const msgs = await streamNormalizedMessages(file, createCodexNormalizationState());
    const collapsed = mergeClaudeNotices(path, collapseCodexLifecycleMessages(msgs));
    return limit > 0 ? collapsed.slice(-limit) : collapsed;
  }
  const start = Math.max(0, size - maxBytes);
  const text = await file.slice(start).text();
  const lines = text.split("\n").filter(Boolean);
  const msgs: SessionMsg[] = [];
  const codexState = createCodexNormalizationState();
  // A tail window normally excludes the rollout's opening session_meta row.
  // Seed it from the header so CLI-relative paths stay relative even when the
  // patch itself is served from deep in a long transcript.
  if (start > 0) {
    const header = await file.slice(0, Math.min(size, 64 * 1024)).text();
    const firstLine = header.split("\n", 1)[0];
    if (firstLine) normalizeLineMessages(firstLine, codexState);
  }
  for (const l of lines) {
    msgs.push(...normalizeLineMessages(l, codexState));
  }
  const collapsed = mergeClaudeNotices(path, collapseCodexLifecycleMessages(msgs));
  return limit > 0 ? collapsed.slice(-limit) : collapsed;
}

// Messages from the first `maxBytes` bytes of a transcript. Used for forked
// sessions before Claude materializes the fork's own file: if the byte cap cuts
// through a JSONL row, drop that trailing partial row rather than trying to parse
// a corrupt message or leaking source turns written after the fork point.
export async function snapshotMessages(
  path: string,
  limit = 40,
  opts: { maxBytes: number | null },
): Promise<SessionMsg[]> {
  const file = Bun.file(path);
  const size = file.size;
  const cap = opts.maxBytes == null ? size : Math.max(0, Math.min(size, Math.floor(opts.maxBytes)));
  let text = await file.slice(0, cap).text();
  if (cap < size && text && !text.endsWith("\n")) {
    const lastNewline = text.lastIndexOf("\n");
    text = lastNewline >= 0 ? text.slice(0, lastNewline + 1) : "";
  }
  const msgs: SessionMsg[] = [];
  const codexState = createCodexNormalizationState();
  for (const l of text.split("\n").filter(Boolean)) {
    msgs.push(...normalizeLineMessages(l, codexState));
  }
  const collapsed = collapseCodexLifecycleMessages(msgs);
  return limit > 0 ? collapsed.slice(-limit) : collapsed;
}

export type CodexForkHistoryBase = {
  threadId: string;
  endByteOffset: number;
};

/**
 * Codex stores a fork as a small rollout plus an immutable byte-range reference
 * to its source rollout. The TUI/model understands that reference natively, but
 * a plain JSONL reader does not. Expose the reference so HTTP transcript reads
 * can render the same inherited conversation the resumed model receives.
 */
export async function codexForkHistoryBase(
  path: string,
): Promise<CodexForkHistoryBase | null> {
  try {
    const first = (await Bun.file(path).slice(0, 128 * 1024).text()).split("\n", 1)[0];
    if (!first) return null;
    const row = JSON.parse(first) as {
      type?: unknown;
      payload?: {
        history_base?: { thread_id?: unknown; end_byte_offset?: unknown };
      };
    };
    const base = row.type === "session_meta" ? row.payload?.history_base : null;
    if (!base || typeof base.thread_id !== "string" || !UUID.test(base.thread_id)
        || typeof base.end_byte_offset !== "number" || !Number.isFinite(base.end_byte_offset)
        || base.end_byte_offset < 0) return null;
    return {
      threadId: base.thread_id,
      endByteOffset: Math.floor(base.end_byte_offset),
    };
  } catch {
    return null;
  }
}

// A prompt read straight from the transcript's structured AskUserQuestion
// tool_use block. Shape-compatible with tmux.ts's PanePrompt (question +
// numbered options) so the SSE prompt event and the client render it
// identically — the extra fields are additive and safely ignored by older
// clients.
export type PendingPrompt = {
  // Always "transcript" here — lets a consumer tell a structured prompt apart
  // from a pane-scraped one for debugging/telemetry.
  source: "transcript";
  question: string;
  header?: string;
  multiSelect?: boolean;
  // Position in a multi-question call ("2 of 3"); absent for a single question.
  step?: { index: number; total: number };
  options: Array<{
    index: number; // 1-based — matches the digit you'd press in the TUI
    label: string;
    selected: boolean;
    description?: string;
  }>;
};

// Detect an AskUserQuestion that is still waiting for the user, read from the
// transcript's structured tool_use block rather than scraped from the tmux
// pane. This is dramatically more reliable: AskUserQuestion with option
// previews renders a side-by-side box layout (and multi-select / wrapped
// descriptions) that the pane parser mangles — or misses entirely, because in
// the preview layout no option line carries the `❯` cursor the scraper keys
// off, so no prompt surfaces at all. The transcript carries the exact question
// text and option labels with no ANSI or box-art.
//
// Scoped to AskUserQuestion on purpose: ExitPlanMode and permission/trust
// dialogs scrape cleanly (simple contiguous selectors with a live cursor) and
// their option set is TUI-generated — not in the transcript — so the pane stays
// the right source for those.
export async function pendingToolPrompt(
  path: string,
): Promise<PendingPrompt | null> {
  return (await pendingToolQuestions(path))?.[0] ?? null;
}

// Every question of the pending AskUserQuestion call, in order. Claude shows
// them one at a time; `questionOnScreen` picks the one the pane is on.
export async function pendingToolQuestions(
  path: string,
): Promise<PendingPrompt[] | null> {
  // Tail only, and deliberately NOT scanBack: this walks *forward* pairing
  // tool_use ids with their tool_results, so it needs a contiguous window in
  // order rather than a newest-first scan. 128KB comfortably spans the last
  // tool_use plus any tool_results after it, and a pending prompt is always
  // near the end.
  const { lines: promptLines } = await tail(path, 128 * 1024);
  // Walk forward tracking open AskUserQuestion tool_use ids; an id clears when
  // its tool_result lands. Whatever is still open at the end is unanswered.
  const open = new Map<string, unknown>();
  for (const l of promptLines) {
    let x: { message?: { content?: unknown } };
    try {
      x = JSON.parse(l);
    } catch {
      continue;
    }
    const content = x?.message?.content;
    if (!Array.isArray(content)) continue;
    for (const c of content as Array<Record<string, unknown>>) {
      if (c?.type === "tool_use" && c?.name === "AskUserQuestion") {
        if (typeof c.id === "string") open.set(c.id, c.input);
      } else if (c?.type === "tool_result" && typeof c?.tool_use_id === "string") {
        open.delete(c.tool_use_id);
      }
    }
  }
  if (!open.size) return null;
  // The most-recently-opened still-pending question is the live one.
  const input = [...open.values()].pop() as
    | { questions?: Array<Record<string, unknown>> }
    | undefined;
  // AskUserQuestion can bundle several questions, surfaced one at a time.
  const raw = Array.isArray(input?.questions) ? input.questions : [];
  const questions: PendingPrompt[] = [];
  for (const q of raw) {
    const options = Array.isArray(q?.options) ? q.options : null;
    if (!q || !options || !options.length) return null; // a shape we don't know
    questions.push({
      source: "transcript",
      question: typeof q.question === "string" ? q.question : "",
      header: typeof q.header === "string" ? q.header : undefined,
      multiSelect: !!q.multiSelect,
      ...(raw.length > 1 ? { step: { index: questions.length + 1, total: raw.length } } : {}),
      options: (options as Array<Record<string, unknown>>).map((o, i) => ({
        index: i + 1,
        label: typeof o?.label === "string" ? o.label : String(o ?? ""),
        selected: false,
        description: typeof o?.description === "string" ? o.description : undefined,
      })),
    });
  }
  return questions.length ? questions : null;
}

// Which question of a pending multi-question call the pane is showing. The
// transcript holds all of them, but answering one moves Claude's selector to
// the next, so "the first" was right only until the first answer: after it the
// phone kept showing question 1 while a tap answered question 2.
//
// Match the pane's question text first, then its tab position. Returns null on
// Claude's "Review your answers" step, which is not a question: the pane scrape
// describes that screen. With no readable pane, the first question is the best
// guess, as before.
export function questionOnScreen(
  questions: PendingPrompt[],
  screen: { question?: string; step?: { index: number; total: number }; review?: boolean } | null,
): PendingPrompt | null {
  if (questions.length <= 1 || !screen) return questions[0] ?? null;
  if (screen.review) return null;
  const norm = (s: string) => s.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, " ").trim();
  const shown = norm(screen.question ?? "");
  if (shown) {
    const exact = questions.find((q) => norm(q.question) === shown);
    if (exact) return exact;
    const partial = questions.find((q) => {
      const n = norm(q.question);
      return n && (n.startsWith(shown) || shown.startsWith(n));
    });
    if (partial) return partial;
  }
  const at = screen.step && screen.step.total === questions.length ? screen.step.index - 1 : -1;
  return questions[at] ?? questions[0];
}

// The newest tool call in the transcript that has no result yet: while Claude
// shows a permission dialog, this is the call it is asking about (B4). Unlike
// AskUserQuestion and ExitPlanMode, an ordinary tool call IS written before the
// dialog appears, so its exact input is on disk.
export async function pendingToolUse(
  path: string,
): Promise<{ name: string; input: Record<string, unknown> } | null> {
  const { lines } = await tail(path, 128 * 1024);
  const open = new Map<string, { name: string; input: Record<string, unknown> }>();
  for (const l of lines) {
    let x: { message?: { content?: unknown } };
    try {
      x = JSON.parse(l);
    } catch {
      continue;
    }
    const content = x?.message?.content;
    if (!Array.isArray(content)) continue;
    for (const c of content as Array<Record<string, unknown>>) {
      if (c?.type === "tool_use" && typeof c.id === "string" && typeof c.name === "string") {
        const input = c.input && typeof c.input === "object" ? (c.input as Record<string, unknown>) : {};
        open.set(c.id, { name: c.name, input });
      } else if (c?.type === "tool_result" && typeof c?.tool_use_id === "string") {
        open.delete(c.tool_use_id);
      }
    }
  }
  return [...open.values()].pop() ?? null;
}

export function byteBoundedPageStart<T>(
  items: T[],
  countBoundedStart: number,
  end: number,
  maxBytes: number | null | undefined,
): number {
  if (maxBytes == null || !Number.isFinite(maxBytes) || countBoundedStart >= end) {
    return countBoundedStart;
  }

  const budget = Math.max(0, Math.floor(maxBytes));
  let start = end;
  let encodedBytes = 2; // JSON array brackets.
  for (let index = end - 1; index >= countBoundedStart; index--) {
    const itemBytes = Buffer.byteLength(JSON.stringify(items[index]) ?? "null");
    const separatorBytes = start < end ? 1 : 0;
    if (start < end && encodedBytes + separatorBytes + itemBytes > budget) break;
    start = index;
    encodedBytes += separatorBytes + itemBytes;
    // Always return one item, even when it alone exceeds the budget. Otherwise
    // an unusually large tool result would leave the cursor unable to advance.
    if (encodedBytes > budget) break;
  }
  return start;
}

export async function messagePage(
  path: string,
  opts: { before?: number | null; limit?: number; maxBytes?: number | null } = {},
): Promise<{
  messages: SessionMsg[];
  nextBefore: number | null;
  total: number;
}> {
  const all = await recentMessages(path, 0, { maxBytes: null });
  const limit = Math.max(1, Math.min(500, opts.limit ?? 220));
  const rawEnd = opts.before ?? all.length;
  const end = Math.max(0, Math.min(all.length, rawEnd));
  const countBoundedStart = Math.max(0, end - limit);
  const start = byteBoundedPageStart(all, countBoundedStart, end, opts.maxBytes);
  return {
    messages: all.slice(start, end),
    nextBefore: start > 0 ? start : null,
    total: all.length,
  };
}
