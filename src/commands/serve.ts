import { CuaContainerRuntime, loadCuaContainers } from '../cua-container.ts';
import type { CuaStream } from '../cua-stream.ts';
import { CuaMCP } from "../cua-mcp.ts";
import { ChatSessions, ChatError } from "../chat-sessions.ts";
import { NativeClaudeRunner } from "../chat-native.ts";
import { chatRoutes } from "../chat-api.ts";
import {ChatJobs} from '../chat-jobs.ts';
import {chatJobRoutes} from '../chat-job-api.ts';
import { messageRoutes } from "../cua-message.ts";
import { BrowserSignInHub, signInHTTP, allowsSignInAdapter } from "../browser-sign-in.ts";
import { claudePaneNotice } from "../claude-system-notices.ts";
import { phoneSignInPrompt, type SignInPrompt } from "../phone-sign-in-requests.ts";
import { classifyPanePrompt, permissionFromToolUse, type PromptDetails } from "../prompt-kind.ts";
import { readdir, realpath, stat } from "node:fs/promises";
import { statSync, mkdirSync, type Dirent, existsSync } from "node:fs";
import { tmpdir, homedir } from "node:os";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { PATHS } from "../config.ts";
import { prepareHandoff } from "../handoff.ts";
import { switchCodexEffort, switchCodexModel } from "../codex-model-switch.ts";
import { effortSwitchBlocker, launchFlag, validateEffortForAgent } from "../session-effort.ts";
import { panePromptSuppressed } from "../pane-drive.ts";
import { hostInfo } from "../hostinfo.ts";
import { accountUsage, claudeAccountUsage } from "../account-usage.ts";
import { currentModelCatalog, configuredCodexModel, isSafeModelId, catalogEfforts } from "../model-catalog.ts";
import { claudeModelSwitchBlocker } from "../claude-model-switch.ts";
import { Journal } from "../journal.ts";
import { journalEventStream } from "../events-stream.ts";
import { startJournalPump } from "../journal-pump.ts";
import { codexDelegationSessionIds, notePaneBusy } from "../activity.ts";
import {
  AGENTS_DIR,
  listAgents,
  loadAgent,
  writeAgent,
} from "../agents/registry.ts";
import {
  parseActions,
  readActionsSidecar,
  reportPathFor,
  runAgent,
  type ActionRow,
} from "../agents/runner.ts";
import { executeAction, executeActionsCombined, dispatchSendFixAgent } from "../actions/index.ts";
import {
  listAutoAgents,
  getAutoAgent,
  saveAutoAgent,
  deleteAutoAgent,
  isRunning,
  listFindings,
  updateFinding,
} from "../auto/store.ts";
import { runAutoAgent } from "../auto/runner.ts";
import { startAutoScheduler } from "../auto/scheduler.ts";
import { TaskError, TaskStore } from "../scheduled-tasks.ts";
import { cachedTaskOrigins, withTaskOrigin } from "../task-origin.ts";
import { scheduledTaskRoutes, tagEditChats, taskRuntime, taskRunSystemPrompt, type TaskApiCall } from "../scheduled-task-api.ts";
import { startAutopilot } from "../autopilot/tick.ts";
import {
  listSessions,
  codexSubagentsForParent,
  resolveCodexSubagentTranscript,
  noteConfirmedSessionModel,
  noteConfirmedSessionEffort,
  liveClaudeModelId,
  resolveTranscript,
  previewLast,
  recentMessages,
  snapshotMessages,
  codexForkHistoryBase,
  messagePage,
  byteBoundedPageStart,
  normalizeLineMessages,
  setSessionTitle,
  seedForkSessionTitle,
  sessionIdForPid,
  pendingToolQuestions,
  questionOnScreen,
  pendingToolUse,
  lastUserPromptText,
  listResumable,
  searchResumable,
  rankedSearchResumable,
  startTranscriptSearchSync,
  transcriptSearchSyncing,
  cwdForTranscript,
  modelAliasForTranscript,
  externalResumeError,
  type Session,
  type PendingPrompt,
} from "../sessions.ts";
import {
  capturePaneAsync,
  parsePrompt,
  type PanePrompt,
  answerPrompt,
  answerPromptWithText,
  dismissPrompt,
  tmuxInterrupt,
  tmuxKillPane,
  tmuxKillSession,
  spawnManagedSession,
  relaunchSessionWithModel,
  spawnManagedCodexSession,
  dismissCodexUpdatePrompt,
  panePidForSession,
  isBusy,
  tmuxSetRemainOnExit,
  awaitCodexBootstrap,
} from "../tmux.ts";
import { addManaged, forkLineageForSession, normalizeParentSessionId, patchManaged, removeManaged } from "../managed.ts";
import { PtyBridge, restoreTermWindowAutoSize, termSessionName } from "../pty.ts";
import { accessConfigFromEnv, authorizeTunnelledRequest, cachedJwks } from "../access-jwt.ts";
import { iphonePreviewRoutes } from "../iphone-preview.ts";
import { forkCodexThreadViaAppServer } from "../codex-app-server.ts";
import { TermScroll } from "../term-scroll.ts";
import { capturePaneScroll, capturePaneEscaped, paneWidth, ensureFolderTrusted } from "../tmux.ts";
import { rootDir, inboxDir, setInbox, createDir, expandUserPath } from "../dirs.ts";
import { detectUrls } from "../links.ts";
import { decodeFilenameHeader, storedUploadName } from "../upload-names.ts";
import { RENDITION_CACHE_CONTROL, isRenditionCandidate, renditionFor, renditionWidth } from "../file-thumbs.ts";
import { listSubagentSessions, resolveSubagentTranscript } from "../subagents.ts";
import type { Server, ServerWebSocket } from "bun";

/// Ceiling on a single client attachment. The server is one Bun event loop
/// serving every session (see .claude/CLAUDE.md) and the whole body is buffered
/// into memory here, so an unbounded upload is a host-wide stall, not just a
/// slow request. 64 MB comfortably covers a phone screen recording.
const MAX_UPLOAD_BYTES = 64 * 1024 * 1024;
import { closeAll, defaultCloseDeps, interruptAndConfirm, markClosed } from "../closing.ts";
import { interruptBaseline, noteConfirmedInterrupt } from "../interrupt-marks.ts";
import { logOp } from "../ops-log.ts";
import { assignUser, userRoster } from "../users.ts";
import { acquireLease, ensureLease, foreignFresh, releaseLease } from "../leases.ts";
import { noteRunningHere } from "../ran-here.ts";
import { aggregatorConfig, aggregatorRequest } from "../push/fleet-slice.ts";
import { registerDevice, unregisterDevice, deviceCount, listDevices, pruneStaleDevices } from "../push/store.ts";
import { upsertLiveActivityToken } from "../push/liveactivity-store.ts";
import { ensureBroadcastChannel } from "../push/broadcast.ts";
import { apnsConfigFromEnv, sendApns } from "../push/apns.ts";
import { SessionNotifications, sessionNotificationRoutes } from "../session-notifications.ts";
import { chatNotificationInstructions } from "../session-notification-instructions.ts";
import {
  startPushWatcher,
  pushConfigured,
  pushWatcherEnabled,
  noteFleetActivityEnded,
  noteFleetActivityStarted,
  CANONICAL_SERVE_PORT,
} from "../push/watcher.ts";
import {
  BrowserFrameStore,
  publishBrowserFrame,
} from "../browser-preview.ts";

// Where the user keeps the repos lfg can launch agents into. Scanned for git
// repos at runtime; defaults to ~/repos. The lfg repo itself (PATHS.root) is
// always offered as a target since it is present and trusted.
const REPOS_ROOT = process.env.LFG_REPOS_ROOT ?? join(homedir(), "repos");
const SELF_REPO = process.env.LFG_REPO?.trim() || PATHS.root;

function transcriptFamily(path: string): "claude" | "codex" | null {
  const claudeRoot = process.env.LFG_CLAUDE_PROJECTS_DIR ?? join(homedir(), ".claude", "projects");
  const codexRoot = join(process.env.HOME ?? homedir(), ".codex", "sessions");
  if (path.startsWith(`${claudeRoot}/`) || path.includes("/.claude/projects/")) return "claude";
  if (path.startsWith(`${codexRoot}/`) || path.includes("/.codex/sessions/")) return "codex";
  return null;
}

// Reply to a Claude relaunch only once the NEW process owns the session row.
// `respawn-pane -k` signals the old claude, which takes seconds to shut down;
// until then it still owns the row, and just after it the new process may not
// have written its pidfile, so the row briefly vanishes. A client refreshing on
// our reply read either state and kept it until its next poll (measured: the
// menu showed the old effort ~15 s after the change). Bounded, so a process
// ignoring the signal can't hang the reply.
async function awaitRelaunched(sessionId: string, oldPid: number, timeoutMs = 10_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!defaultCloseDeps.alive(oldPid)) {
      const row = (await listSessions()).find((s) => s.sessionId === sessionId);
      if (row && row.pid !== oldPid && row.tmuxTarget) return;
    }
    await Bun.sleep(250);
  }
}

function validateModelForAgent(agent: "claude" | "codex", model: string | undefined): string | null {
  if (!model) return null;
  // Both CLIs own versioned/account-scoped catalogs. Binding this validation to
  // an LFG release made every provider launch require a server patch. The argv
  // is array-spawned and Claude's in-place switch is a local slash command, so
  // enforce the strict shared token grammar here and let the installed CLI be
  // authoritative about availability.
  if (!isSafeModelId(model)) return `invalid ${agent} model name`;
  return null;
}
import {
  enqueueMessage,
  listQueue,
  retryMessage,
  clearResolved,
  reconcileQueued,
  getMessage,
  retractMessage,
  sendNow,
  startQueuePump,
  setSendqJournal,
  setSendqStore,
  getMessageByClientId,
  recordImmediateMessage,
} from "../sendq.ts";
import { SendqStore } from "../sendq-store.ts";

// Relaunch a closed claude session via `claude --resume <id>` in a fresh managed
// tmux pane, preserving the full conversation. Shared by the explicit
// /api/sessions/resume endpoint and the auto-resume-on-send path (a send to a
// session whose pane was reaped while idle — box reboot, host restart, manual
// close). Claude continues into a NEW sessionId/transcript, which we resolve
// from the pidfile (like /new) and hand back so the client can re-point at it.
type ResumeOutcome =
  | { ok: true; tmuxName: string; cwd: string; newId: string | null; agent: "claude" | "codex"; alreadyLive?: boolean }
  | { ok: false; status: number; error: string; liveOn?: string };

/**
 * The "is a PEER still on this session?" veto behind resume. A fresh lease
 * written by another host normally blocks a resume here (the session would run
 * twice). `force` is the client's assertion that the peer is unreachable —
 * only the client can observe that: from this host, "peer is down" and "peer is
 * fine but the phone can't reach it" both look like a fresh synced lease. With
 * `force` the veto is skipped and logged; the claude resume mints a NEW id on
 * this host, so the peer's copy and this one never share a session id, and the
 * client closes the peer's orphaned pane when that host next comes back.
 */
export async function foreignLeaseVeto(sessionId: string, force = false): Promise<ResumeOutcome | null> {
  const liveOn = await foreignFresh(sessionId);
  if (!liveOn) return null;
  if (force) {
    console.log(`[resume] ${sessionId} forced over fresh lease held by ${liveOn} (client reports that host unreachable)`);
    return null;
  }
  return { ok: false, status: 409, error: "session is live on another host", liveOn };
}

/**
 * Pre-flight for "Move to host": does THIS host hold the synced transcript a
 * transfer would resume from, and how far behind is it? The client asks the
 * TARGET before it touches the source — closing the source and only then
 * discovering the target has no copy (sync lag, Syncthing not running, a cwd
 * that exists on one Mac only) left the user with a dead session for nothing.
 * `found: false` is a 200, not a 404: a 404 means an older server without this
 * route, which the client treats as "unknown, proceed as before".
 */
export type TranscriptStatus =
  | { found: false }
  | {
      found: true;
      agent: "claude" | "codex" | null;
      cwd: string | null;
      cwdExists: boolean;
      bytes: number;
      mtimeMs: number | null;
      /** Last message timestamp (not mtime — the sync daemon rewrites mtimes). */
      lastActivityAt: number | null;
    };

export async function transcriptStatus(
  sessionId: string,
  resolve: (sid: string) => Promise<string | null> = resolveTranscript,
): Promise<TranscriptStatus> {
  const path = await resolve(sessionId);
  if (!path) return { found: false };
  let bytes = 0;
  let mtimeMs: number | null = null;
  try {
    const st = statSync(path);
    bytes = st.size;
    mtimeMs = st.mtimeMs;
  } catch {
    return { found: false };
  }
  const cwd = await cwdForTranscript(path);
  const cwdExists = !!cwd && existsSync(cwd);
  const last = await previewLast(path).catch(() => null);
  return {
    found: true,
    agent: transcriptFamily(path),
    cwd,
    cwdExists,
    bytes,
    mtimeMs,
    lastActivityAt: last?.ts ?? mtimeMs,
  };
}

async function resumeClosedSession(opts: {
  sessionId: string;
  model?: string;
  user?: string;
  prompt?: string;
  /** Skip the foreign-lease veto: the caller has observed the lease holder is unreachable. */
  force?: boolean;
}): Promise<ResumeOutcome> {
  const sessionId = opts.sessionId.trim();
  if (!sessionId) return { ok: false, status: 400, error: "sessionId required" };
  // Already running? Don't double-spawn — point the caller at the live one.
  const live = (await listSessions()).find((s) => s.sessionId === sessionId);
  if (live && (live.agent === "claude" || live.agent === "codex")) {
    const ownershipError = externalResumeError(live);
    if (ownershipError) return { ok: false, status: 409, error: ownershipError };
    const modelError = validateModelForAgent(live.agent, opts.model);
    if (modelError) return { ok: false, status: 400, error: modelError };
    return {
      ok: true,
      tmuxName: live.tmuxName ?? "",
      cwd: live.cwd ?? "",
      newId: sessionId,
      agent: live.agent,
      alreadyLive: true,
    };
  }
  const veto = await foreignLeaseVeto(sessionId, opts.force === true);
  if (veto) return veto;
  const transcript = await resolveTranscript(sessionId);
  if (!transcript) return { ok: false, status: 404, error: "no transcript found for that session" };
  const agent = transcriptFamily(transcript);
  if (!agent) return { ok: false, status: 400, error: "only claude and codex sessions can be resumed" };
  const modelError = validateModelForAgent(agent, opts.model);
  if (modelError) return { ok: false, status: 400, error: modelError };
  const cwd = (await cwdForTranscript(transcript)) ?? SELF_REPO;
  if (agent === "codex") {
    const tmuxName = `lfg-${randomBytes(3).toString("hex")}`;
    const spawnStartedAt = Date.now();
    const r = spawnManagedCodexSession({ name: tmuxName, cwd, resume: sessionId, prompt: opts.prompt });
    if (!r.ok) return { ok: false, status: 502, error: r.error || "failed to resume session" };
    // `tmux new-session` exiting 0 only proves the pane was created. Codex can
    // still die during its own bootstrap — a thread written by a newer codex
    // than this one fails `thread/resume` ~3s in — and a bare pane takes its
    // stderr with it, so the old code reported ok, recorded the message as
    // delivered, and the session simply vanished. Keep the pane on screen for
    // a watch window and read the `Error:` line back if it dies.
    tmuxSetRemainOnExit(tmuxName, true);
    // Codex resume is id-stable. Persist that intended id immediately so every
    // later listSessions()/refreshWatchSet pass binds this pane by known id
    // instead of the create-path skew heuristic.
    addManaged({ tmuxName, cwd, createdAt: spawnStartedAt, agent: "codex", sessionId });
    if (opts.user) assignUser(tmuxName, opts.user);
    const failure = await awaitCodexBootstrap({
      name: tmuxName,
      watchMs: CODEX_RESUME_WATCH_MS,
      pollMs: CODEX_RESUME_WATCH_POLL_MS,
      onPid: (pid) => acquireLease(sessionId, pid),
    });
    if (failure) {
      // Row first, then pane: a listSessions() between the two must not see a
      // managed row with no pane behind it.
      removeManaged(tmuxName);
      assignUser(tmuxName, null);
      tmuxKillSession(tmuxName);
      await releaseLease(sessionId);
      console.log(`[resume] codex ${sessionId} died during bootstrap: ${failure}`);
      return { ok: false, status: 502, error: `codex could not resume this session: ${failure}` };
    }
    tmuxSetRemainOnExit(tmuxName, false);
    return { ok: true, tmuxName, cwd, newId: sessionId, agent: "codex" };
  }
  // Relaunch on the model the conversation was last using (read from the
  // transcript) so a resume doesn't silently bump the session to opus.
  const model = opts.model === "" ? undefined : opts.model || (await modelAliasForTranscript(transcript)) || undefined;
  const tmuxName = `lfg-${randomBytes(3).toString("hex")}`;
  const r = spawnManagedSession({ name: tmuxName, cwd, model, resume: sessionId, prompt: opts.prompt });
  if (!r.ok) return { ok: false, status: 502, error: r.error || "failed to resume session" };
  addManaged({ tmuxName, cwd, createdAt: Date.now(), agent: "claude" });
  if (opts.user) assignUser(tmuxName, opts.user);
  // Claude resumes into a fresh sessionId/transcript — wait for the pidfile.
  let newId: string | null = null;
  let newPid: number | null = null;
  for (let i = 0; i < 12 && !newId; i++) {
    await new Promise((res) => setTimeout(res, 500));
    const pid = panePidForSession(tmuxName);
    if (pid) {
      newPid = pid;
      newId = sessionIdForPid(pid);
    }
  }
  if (newId && newPid) await acquireLease(newId, newPid);
  return { ok: true, tmuxName, cwd, newId, agent: "claude" };
}

// Fork a claude session into a new branch via `claude --resume <id>
// --fork-session`. Unlike resume, this NEVER dedupes against a live session —
// forking a running conversation is the whole point (branch off whatever's
// flushed to the transcript, leaving the source untouched). Claude mints a new
// sessionId/transcript for the branch, which we resolve from the pidfile and
// hand back so the client can deep-link into the fork.
type ForkOutcome =
  | { ok: true; tmuxName: string; cwd: string; newId: string | null; agent: "claude" | "codex" }
  | { ok: false; status: number; error: string; liveOn?: string };

async function forkSession(opts: {
  sessionId: string;
  model?: string;
  user?: string;
}): Promise<ForkOutcome> {
  const sessionId = opts.sessionId.trim();
  if (!sessionId) return { ok: false, status: 400, error: "sessionId required" };
  const liveOn = await foreignFresh(sessionId);
  if (liveOn)
    return { ok: false, status: 409, error: "session is live on another host", liveOn };
  const transcript = await resolveTranscript(sessionId);
  if (!transcript) return { ok: false, status: 404, error: "no transcript found for that session" };
  const agent = transcriptFamily(transcript);
  if (!agent) return { ok: false, status: 400, error: "only claude and codex sessions can be forked" };
  const modelError = validateModelForAgent(agent, opts.model);
  if (modelError) return { ok: false, status: 400, error: modelError };
  const cwd = (await cwdForTranscript(transcript)) ?? SELF_REPO;
  if (agent === "codex") {
    const model = opts.model === "" ? await configuredCodexModel(cwd) : opts.model;
    if (model === null) return { ok: false, status: 503, error: "Could not read the Codex default. Try again." };
    const live = (await listSessions()).find((session) => session.sessionId === sessionId);
    if (live?.control === "external") {
      let newId: string;
      try {
        newId = await forkCodexThreadViaAppServer({ threadId: sessionId, cwd, model });
        console.log(`[fork] codex external ${sessionId} → ${newId}`);
      } catch (error) {
        return {
          ok: false,
          status: 502,
          error: error instanceof Error ? error.message : "Codex could not fork the desktop session",
        };
      }
      const tmuxName = `lfg-${randomBytes(3).toString("hex")}`;
      const spawnStartedAt = Date.now();
      const r = spawnManagedCodexSession({ name: tmuxName, cwd, resume: newId });
      if (!r.ok) return { ok: false, status: 502, error: r.error || "failed to open forked session" };
      tmuxSetRemainOnExit(tmuxName, true);
      addManaged({
        tmuxName,
        cwd,
        createdAt: spawnStartedAt,
        agent: "codex",
        sessionId: newId,
        forkedFrom: sessionId,
      });
      if (opts.user) assignUser(tmuxName, opts.user);
      const failure = await awaitCodexBootstrap({
        name: tmuxName,
        watchMs: CODEX_RESUME_WATCH_MS,
        pollMs: CODEX_RESUME_WATCH_POLL_MS,
        onPid: (pid) => acquireLease(newId, pid),
      });
      if (failure) {
        removeManaged(tmuxName);
        assignUser(tmuxName, null);
        tmuxKillSession(tmuxName);
        await releaseLease(newId);
        console.log(`[fork] codex external ${newId} failed to open: ${failure}`);
        return { ok: false, status: 502, error: `Codex could not open the fork: ${failure}` };
      }
      tmuxSetRemainOnExit(tmuxName, false);
      return { ok: true, tmuxName, cwd, newId, agent: "codex" };
    }
    const tmuxName = `lfg-${randomBytes(3).toString("hex")}`;
    const spawnStartedAt = Date.now();
    const r = spawnManagedCodexSession({
      name: tmuxName,
      cwd,
      model,
      resume: sessionId,
      fork: true,
    });
    if (!r.ok) return { ok: false, status: 502, error: r.error || "failed to fork session" };
    // The new id is not known until Codex writes session_meta, but the parent
    // link is exact. Store it before polling so listSessions binds by
    // forked_from_id during the initial wait and on future re-scans.
    addManaged({ tmuxName, cwd, createdAt: spawnStartedAt, agent: "codex", forkedFrom: sessionId });
    if (opts.user) assignUser(tmuxName, opts.user);
    let newId: string | null = null;
    let newPid: number | null = null;
    for (let i = 0; i < CODEX_CREATE_SESSION_BIND_POLLS && !newId; i++) {
      await new Promise((res) => setTimeout(res, CREATE_SESSION_BIND_POLL_MS));
      dismissCodexUpdatePrompt(`${tmuxName}:0.0`);
      const liveFork = (await listSessions()).find((s) => s.tmuxName === tmuxName);
      newId = liveFork?.sessionId ?? null;
      if (newId) newPid = panePidForSession(tmuxName);
    }
    if (!newId) {
      // A branch the client cannot address is not a successful fork. Tear down
      // only the tmux session this request created and remove its managed row so
      // it cannot linger as a blank/null-id card.
      tmuxKillSession(tmuxName);
      removeManaged(tmuxName);
      return {
        ok: false,
        status: 504,
        error: "Codex fork started but did not produce a session ID",
      };
    }
    patchManaged(tmuxName, { sessionId: newId });
    if (newPid) await acquireLease(newId, newPid);
    return { ok: true, tmuxName, cwd, newId, agent: "codex" };
  }
  // Branch on the model the conversation was last using, unless overridden.
  const model = opts.model === "" ? undefined : opts.model || (await modelAliasForTranscript(transcript)) || undefined;
  const forkSourceBytes = statSync(transcript).size;
  const tmuxName = `lfg-${randomBytes(3).toString("hex")}`;
  const r = spawnManagedSession({ name: tmuxName, cwd, model, resume: sessionId, fork: true });
  if (!r.ok) return { ok: false, status: 502, error: r.error || "failed to fork session" };
  addManaged({ tmuxName, cwd, createdAt: Date.now(), agent: "claude", forkedFrom: sessionId, forkSourceBytes });
  if (opts.user) assignUser(tmuxName, opts.user);
  // The fork gets a fresh sessionId/transcript — wait for the pidfile.
  let newId: string | null = null;
  let newPid: number | null = null;
  for (let i = 0; i < 12 && !newId; i++) {
    await new Promise((res) => setTimeout(res, 500));
    const pid = panePidForSession(tmuxName);
    if (pid) {
      newPid = pid;
      newId = sessionIdForPid(pid);
    }
  }
  if (newId) {
    patchManaged(tmuxName, { sessionId: newId, forkedFrom: sessionId, forkSourceBytes });
    if (newPid) await acquireLease(newId, newPid);
  }
  return { ok: true, tmuxName, cwd, newId, agent: "claude" };
}

const PORT = Number(process.env.LFG_PORT ?? CANONICAL_SERVE_PORT);
// Bind to loopback by default — the UI is meant to be reached over Tailscale
// (via `tailscale serve`), never the public internet. Override LFG_HOST only
// if you understand the exposure.
const HOST = process.env.LFG_HOST ?? "127.0.0.1";
const CREATE_SESSION_BIND_POLL_MS = 500;
const DEFAULT_CREATE_SESSION_BIND_POLLS = 12;
const CODEX_CREATE_SESSION_BIND_POLLS = 28;
// Cap on how long a codex RESUME watches its pane for a bootstrap death. The
// watch normally ends much earlier — the moment the composer renders — so
// this only bounds a pane that stays blank (a huge rollout still loading).
// The 18MB thread of 2026-09-06 took >6s to fail under load; a 6s cap let
// that death slip past and the resume reported ok.
const CODEX_RESUME_WATCH_MS = 30_000;
const CODEX_RESUME_WATCH_POLL_MS = 250;
const CODEX_CREATE_FALLBACK_WINDOW_MS =
  CODEX_CREATE_SESSION_BIND_POLLS * CREATE_SESSION_BIND_POLL_MS;
const UUID_RE = /[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/;

// ---------- legacy: pre-agents flat reports ----------

async function listLegacyReports() {
  const dir = join(PATHS.data, "reports");
  let files: string[];
  try {
    files = await readdir(dir);
  } catch {
    return [];
  }
  const entries = await Promise.all(
    files
      .filter((f) => f.endsWith(".md") && /^\d{4}-\d{2}-\d{2}\.md$/.test(f))
      .map(async (f) => {
        const s = await stat(join(dir, f));
        return { date: f.replace(/\.md$/, ""), bytes: s.size, mtime: s.mtimeMs };
      }),
  );
  return entries.sort((a, b) => b.date.localeCompare(a.date));
}

async function readLegacyReport(date: string): Promise<string | null> {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) return null;
  const f = Bun.file(join(PATHS.data, "reports", `${date}.md`));
  return (await f.exists()) ? await f.text() : null;
}

async function listRepos() {
  let root: string;
  try {
    root = await realpath(REPOS_ROOT);
  } catch {
    root = REPOS_ROOT;
  }
  const repos: Array<{ name: string; cwd: string }> = [];
  const addRepo = async (name: string, cwd: string) => {
    if (repos.some((r) => r.cwd === cwd)) return;
    try {
      await stat(join(cwd, ".git"));
      repos.push({ name, cwd });
    } catch {}
  };
  let entries: Dirent[] = [];
  try {
    entries = await readdir(root, { withFileTypes: true });
  } catch {}
  for (const entry of entries) {
    if (!entry.isDirectory() || entry.name.startsWith(".")) continue;
    await addRepo(entry.name, join(root, entry.name));
  }
  // Always offer the lfg repo itself as a target — it is present and trusted.
  await addRepo("lfg", SELF_REPO);
  repos.sort((a, b) => a.name.localeCompare(b.name));
  return repos;
}

// ---------- agent reports ----------

async function listAgentReports(agent: string) {
  const dir = join(PATHS.data, "reports", agent);
  let files: string[];
  try {
    files = await readdir(dir);
  } catch {
    return [];
  }
  const entries = await Promise.all(
    files
      .filter((f) => /^\d{4}-\d{2}-\d{2}\.md$/.test(f))
      .map(async (f) => {
        const s = await stat(join(dir, f));
        return { date: f.replace(/\.md$/, ""), bytes: s.size, mtime: s.mtimeMs };
      }),
  );
  return entries.sort((a, b) => b.date.localeCompare(a.date));
}

async function readAgentReport(agent: string, date: string) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) return null;
  if (!/^[a-z0-9_-]+$/.test(agent)) return null;
  const f = Bun.file(reportPathFor(agent, date));
  if (!(await f.exists())) return null;
  const raw = await f.text();
  const parsed = parseActions(agent, date, raw).map((p) => p.id);
  const sidecar = await readActionsSidecar(agent, date);
  const byId = new Map(sidecar.map((s) => [s.id, s] as const));
  const actions = parsed
    .map((id) => byId.get(id))
    .filter((r): r is ActionRow => !!r);
  return { date, raw, actions };
}

// ---------- run lifecycle ----------

type RunState = {
  id: string;
  agent: string;
  date: string;
  startedAt: number;
  status: "running" | "done" | "failed";
  logs: string[];
  result?: unknown;
  error?: string;
  subscribers: Set<(ev: { line?: string; final?: RunState }) => void>;
};

const RUNS = new Map<string, RunState>();
const RUN_TTL_MS = 60 * 60 * 1000;

function evictOldRuns() {
  const cutoff = Date.now() - RUN_TTL_MS;
  for (const [k, v] of RUNS) if (v.startedAt < cutoff && v.status !== "running") RUNS.delete(k);
}

function emit(state: RunState, ev: { line?: string; final?: RunState }) {
  for (const s of state.subscribers) {
    try {
      s(ev);
    } catch {}
  }
}

async function startRun(agent: string): Promise<RunState> {
  evictOldRuns();
  const id = randomBytes(6).toString("hex");
  const state: RunState = {
    id,
    agent,
    date: new Date().toISOString().slice(0, 10),
    startedAt: Date.now(),
    status: "running",
    logs: [],
    subscribers: new Set(),
  };
  RUNS.set(id, state);

  runAgent(agent, {
    onLog: (line) => {
      state.logs.push(line);
      emit(state, { line });
    },
  })
    .then((r) => {
      state.status = "done";
      state.result = r;
      emit(state, { final: state });
    })
    .catch((e) => {
      state.status = "failed";
      state.error = e instanceof Error ? e.message : String(e);
      emit(state, { final: state });
    });

  return state;
}

// ---------- HTTP helpers ----------


function json(obj: unknown, init?: ResponseInit) {
  return new Response(JSON.stringify(obj), {
    headers: { "Content-Type": "application/json" },
    ...init,
  });
}

/**
 * Gzip JSON responses when the client asks for it. Nothing on the phone's path
 * compresses otherwise — Bun doesn't, and Tailscale Serve proxies bytes as-is —
 * so a 256KiB history page crossed a relayed cellular link at full size. That
 * transfer, not server work, was the dominant remaining cost of opening a
 * transcript (bug 009 follow-up). URLSession/browsers decompress transparently;
 * clients that don't send Accept-Encoding: gzip (plain curl, the CLI) keep
 * getting identity bytes. Streaming responses (SSE, files, browser frames) pass
 * through untouched via the content-type gate.
 */
const GZIP_MIN_BYTES = 1024;
export async function compressJsonResponse(req: Request, res: Response): Promise<Response> {
  try {
    const type = res.headers.get("content-type") ?? "";
    if (!type.toLowerCase().includes("application/json")) return res;
    if (res.headers.has("content-encoding") || res.body == null) return res;
    if (!/\bgzip\b/i.test(req.headers.get("accept-encoding") ?? "")) return res;
    const raw = new Uint8Array(await res.arrayBuffer());
    if (raw.byteLength < GZIP_MIN_BYTES) {
      return new Response(raw, { status: res.status, headers: res.headers });
    }
    const headers = new Headers(res.headers);
    headers.set("Content-Encoding", "gzip");
    headers.delete("Content-Length");
    headers.set("Vary", "Accept-Encoding");
    return new Response(Bun.gzipSync(raw), { status: res.status, headers });
  } catch {
    // Body already consumed or any other surprise — the uncompressed answer is
    // always a correct one.
    return res;
  }
}

function err(status: number, message: string, extra?: Record<string, unknown>) {
  return json({ error: message, ...(extra ?? {}) }, { status });
}

type CodexCreateFallbackCandidate = {
  id: string;
  cwd: string | null;
  createdAt: number | null;
};

export function pickSingleCodexCreateFallbackCandidate(args: {
  cwd: string;
  spawnedAt: number;
  candidates: CodexCreateFallbackCandidate[];
  claimedIds?: Set<string>;
}): CodexCreateFallbackCandidate | null {
  const maxCreatedAt = args.spawnedAt + CODEX_CREATE_FALLBACK_WINDOW_MS;
  const matches = args.candidates.filter(
    (candidate) =>
      candidate.cwd === args.cwd &&
      candidate.createdAt != null &&
      candidate.createdAt >= args.spawnedAt &&
      candidate.createdAt <= maxCreatedAt &&
      !args.claimedIds?.has(candidate.id),
  );
  return matches.length === 1 ? matches[0] : null;
}

function codexSessionsDir(): string {
  return join(process.env.HOME ?? homedir(), ".codex", "sessions");
}

async function codexCreateFallbackCandidates(): Promise<CodexCreateFallbackCandidate[]> {
  const out: CodexCreateFallbackCandidate[] = [];
  let years: string[];
  try {
    years = await readdir(codexSessionsDir());
  } catch {
    return out;
  }
  for (const year of years) {
    let months: string[];
    try {
      months = await readdir(join(codexSessionsDir(), year));
    } catch {
      continue;
    }
    for (const month of months) {
      let days: string[];
      try {
        days = await readdir(join(codexSessionsDir(), year, month));
      } catch {
        continue;
      }
      for (const day of days) {
        let files: string[];
        try {
          files = await readdir(join(codexSessionsDir(), year, month, day));
        } catch {
          continue;
        }
        for (const file of files) {
          if (!file.endsWith(".jsonl")) continue;
          const path = join(codexSessionsDir(), year, month, day, file);
          try {
            const first = (await Bun.file(path).slice(0, 128 * 1024).text()).split("\n")[0];
            if (!first) continue;
            const row = JSON.parse(first) as {
              type?: string;
              payload?: { id?: string; cwd?: string; timestamp?: string };
            };
            const id = row.payload?.id ?? path.match(UUID_RE)?.[0] ?? null;
            if (row.type !== "session_meta" || !id) continue;
            const createdAt = row.payload?.timestamp ? Date.parse(row.payload.timestamp) : NaN;
            out.push({
              id,
              cwd: row.payload?.cwd ?? null,
              createdAt: Number.isFinite(createdAt) ? createdAt : null,
            });
          } catch {}
        }
      }
    }
  }
  return out;
}

async function messagePageFromSnapshot(
  path: string,
  opts: {
    before?: number | null;
    limit?: number;
    sourceMaxBytes: number | null;
    pageMaxBytes?: number | null;
  },
): Promise<{
  messages: Awaited<ReturnType<typeof snapshotMessages>>;
  nextBefore: number | null;
  total: number;
}> {
  const all = await snapshotMessages(path, 0, { maxBytes: opts.sourceMaxBytes });
  const limit = Math.max(1, Math.min(500, opts.limit ?? 220));
  const rawEnd = opts.before ?? all.length;
  const end = Math.max(0, Math.min(all.length, rawEnd));
  const countBoundedStart = Math.max(0, end - limit);
  const start = byteBoundedPageStart(all, countBoundedStart, end, opts.pageMaxBytes);
  return {
    messages: all.slice(start, end),
    nextBefore: start > 0 ? start : null,
    total: all.length,
  };
}

function messagePageFromMessages(
  all: Awaited<ReturnType<typeof snapshotMessages>>,
  opts: { before?: number | null; limit?: number; pageMaxBytes?: number | null },
): {
  messages: Awaited<ReturnType<typeof snapshotMessages>>;
  nextBefore: number | null;
  total: number;
} {
  const limit = Math.max(1, Math.min(500, opts.limit ?? 220));
  const rawEnd = opts.before ?? all.length;
  const end = Math.max(0, Math.min(all.length, rawEnd));
  const countBoundedStart = Math.max(0, end - limit);
  const start = byteBoundedPageStart(all, countBoundedStart, end, opts.pageMaxBytes);
  return {
    messages: all.slice(start, end),
    nextBefore: start > 0 ? start : null,
    total: all.length,
  };
}

async function materializedCodexForkMessages(
  path: string,
): Promise<Awaited<ReturnType<typeof snapshotMessages>> | null> {
  const base = await codexForkHistoryBase(path);
  if (!base) return null;
  const source = await resolveTranscript(base.threadId);
  if (!source || source === path) return null;
  const [inherited, branch] = await Promise.all([
    snapshotMessages(source, 0, { maxBytes: base.endByteOffset }),
    recentMessages(path, 0, { maxBytes: null }),
  ]);
  return [...inherited, ...branch];
}

function backwardPageMaxBytes(url: URL): number | null {
  const raw = parseInt(url.searchParams.get("maxBytes") ?? "", 10);
  return Number.isFinite(raw)
    ? Math.max(16 * 1024, Math.min(1024 * 1024, raw))
    : null;
}

// The readings of `?path=` worth trying, best first.
//
// `URLSearchParams` decodes a query value the `application/x-www-form-urlencoded`
// way, where a bare `+` means a space. A file path is not form data, and `+` is
// legal in a query, so Foundation's `URLComponents` hands it over unescaped —
// which silently renamed `…-t+3.5s.jpg` to `…-t 3.5s.jpg` and 404'd it. Decode
// the raw query value the URI way (`decodeURIComponent`, which leaves `+`
// alone) and prefer that, keeping the form reading as a fallback so a client
// that really did mean a space still resolves.
export function filePathCandidates(url: URL): string[] {
  const form = url.searchParams.get("path");
  if (form == null) return [];
  const out = [form];
  const rawQuery = url.search.startsWith("?") ? url.search.slice(1) : url.search;
  for (const pair of rawQuery.split("&")) {
    const eq = pair.indexOf("=");
    if (eq < 0 || pair.slice(0, eq) !== "path") continue;
    try {
      const literal = decodeURIComponent(pair.slice(eq + 1));
      if (literal !== form) out.unshift(literal);
    } catch {
      // A malformed escape sequence — the form reading is all we have.
    }
    break;
  }
  return out;
}

export async function messagesResponseForSession(sid: string, url: URL): Promise<Response> {
  let tp = await resolveTranscript(sid);
  let forkPending = false;
  let forkSourceBytes: number | null = null;
  if (!tp) {
    const lineage = forkLineageForSession(sid);
    if (!lineage?.forkedFrom) return err(404, "session transcript not found");
    tp = await resolveTranscript(lineage.forkedFrom);
    if (!tp) return err(404, "session transcript not found");
    forkPending = true;
    forkSourceBytes = lineage.forkSourceBytes ?? null;
  }
  const materializedFork = forkPending ? null : await materializedCodexForkMessages(tp);

  if (url.searchParams.get("page") === "backward") {
    const rawLimit = parseInt(url.searchParams.get("limit") ?? "220", 10);
    const rawBefore = url.searchParams.get("before");
    const before =
      rawBefore == null ? null : Math.max(0, parseInt(rawBefore, 10) || 0);
    const pageMaxBytes = backwardPageMaxBytes(url);
    const page = materializedFork
      ? messagePageFromMessages(materializedFork, {
          before,
          limit: Number.isFinite(rawLimit) ? rawLimit : 220,
          pageMaxBytes,
        })
      : forkPending
      ? await messagePageFromSnapshot(tp, {
          before,
          limit: Number.isFinite(rawLimit) ? rawLimit : 220,
          sourceMaxBytes: forkSourceBytes,
          pageMaxBytes,
        })
      : await messagePage(tp, {
          before,
          limit: Number.isFinite(rawLimit) ? rawLimit : 220,
          maxBytes: pageMaxBytes,
        });
    return json({
      id: sid,
      total: page.total,
      nextBefore: page.nextBefore,
      messages: page.messages,
      ...(forkPending ? { forkPending: true } : {}),
      ...(materializedFork ? { forkedHistory: true } : {}),
    });
  }

  const full = url.searchParams.get("full") === "1";
  const rawLimit = parseInt(url.searchParams.get("limit") ?? (full ? "0" : "30"), 10);
  const lim = full
    ? Math.max(0, Math.min(20000, Number.isFinite(rawLimit) ? rawLimit : 0))
    : Math.min(200, Math.max(1, Number.isFinite(rawLimit) ? rawLimit : 30));
  const messages = materializedFork
    ? (lim > 0 ? materializedFork.slice(-lim) : materializedFork)
    : forkPending
    ? await snapshotMessages(tp, lim, { maxBytes: forkSourceBytes })
    : await recentMessages(tp, lim, { maxBytes: full ? null : undefined });
  return json({
    id: sid,
    messages,
    ...(forkPending ? { forkPending: true } : {}),
    ...(materializedFork ? { forkedHistory: true } : {}),
  });
}

export async function subagentsResponseForSession(
  sid: string,
  resolve: (sid: string) => Promise<string | null> = resolveTranscript,
): Promise<Response> {
  const parentTranscript = await resolve(sid);
  if (!parentTranscript) return err(404, "session transcript not found");
  if (transcriptFamily(parentTranscript) === "codex") {
    // Reuse the coalesced live-session scan when possible: it has already read
    // Codex rollout lineage and lifecycle for the list row. Closed parents fall
    // back to a direct lineage scan so their child history remains inspectable.
    const live = (await listSessions()).find((session) => session.sessionId === sid);
    const agents = live?.childAgents ?? await codexSubagentsForParent(sid);
    return json({ id: sid, agents });
  }
  return json({ id: sid, agents: await listSubagentSessions(parentTranscript) });
}

export async function subagentMessagesResponseForSession(
  sid: string,
  agentId: string,
  url: URL,
  resolve: (sid: string) => Promise<string | null> = resolveTranscript,
): Promise<Response> {
  const parentTranscript = await resolve(sid);
  if (!parentTranscript) return err(404, "session transcript not found");
  const childTranscript = transcriptFamily(parentTranscript) === "codex"
    ? await resolveCodexSubagentTranscript(sid, agentId)
    : resolveSubagentTranscript(parentTranscript, agentId);
  if (!childTranscript) return err(404, "child agent transcript not found");

  if (url.searchParams.get("page") === "backward") {
    const rawLimit = parseInt(url.searchParams.get("limit") ?? "220", 10);
    const rawBefore = url.searchParams.get("before");
    const before = rawBefore == null ? null : Math.max(0, parseInt(rawBefore, 10) || 0);
    const pageMaxBytes = backwardPageMaxBytes(url);
    const page = await messagePage(childTranscript, {
      before,
      limit: Number.isFinite(rawLimit) ? rawLimit : 220,
      maxBytes: pageMaxBytes,
    });
    return json({
      id: agentId,
      parentId: sid,
      total: page.total,
      nextBefore: page.nextBefore,
      messages: page.messages,
    });
  }

  const full = url.searchParams.get("full") === "1";
  const rawLimit = parseInt(url.searchParams.get("limit") ?? (full ? "0" : "40"), 10);
  const limit = full
    ? Math.max(0, Math.min(20_000, Number.isFinite(rawLimit) ? rawLimit : 0))
    : Math.min(500, Math.max(1, Number.isFinite(rawLimit) ? rawLimit : 40));
  const messages = await recentMessages(childTranscript, limit, {
    maxBytes: full ? null : undefined,
  });
  return json({ id: agentId, parentId: sid, messages });
}

export type LiveStreamPane = { sid: string; tp: string; target: string | null };

export async function liveStreamInitialState(
  ids: string[],
  deps: {
    listSessions?: () => Promise<Session[]>;
    resolveTranscript?: (sid: string) => Promise<string | null>;
    forkLineageForSession?: (sid: string) => unknown;
  } = {},
): Promise<{ panes: LiveStreamPane[]; pending: Set<string>; sessions: Session[] }> {
  const listSessionsFn = deps.listSessions ?? listSessions;
  const resolveTranscriptFn = deps.resolveTranscript ?? resolveTranscript;
  const forkLineageForSessionFn = deps.forkLineageForSession ?? forkLineageForSession;
  const sessions = await listSessionsFn();
  const pending = new Set<string>();
  const panes = (
    await Promise.all(
      ids.map(async (sid) => {
        const tp = await resolveTranscriptFn(sid);
        if (!tp) {
          if (forkLineageForSessionFn(sid)) pending.add(sid);
          return null;
        }
        const target = sessions.find((s) => s.sessionId === sid)?.tmuxTarget ?? null;
        return { sid, tp, target };
      }),
    )
  ).filter((p): p is LiveStreamPane => !!p);
  return { panes, pending, sessions };
}

export async function attachPendingForkTranscripts(args: {
  pending: Set<string>;
  panes: LiveStreamPane[];
  sessions: Session[];
  offsets: Map<string, number>;
  send: (s: string) => void;
  pollOne?: (p: LiveStreamPane) => void | Promise<void>;
  queueOne?: (p: { sid: string }) => void | Promise<void>;
  listSessions?: () => Promise<Session[]>;
  resolveTranscript?: (sid: string) => Promise<string | null>;
}): Promise<number> {
  if (!args.pending.size) return 0;
  const resolveTranscriptFn = args.resolveTranscript ?? resolveTranscript;
  let sessions = args.sessions;
  if (args.listSessions) {
    sessions = await args.listSessions().catch(() => args.sessions);
  }
  let attached = 0;
  for (const sid of [...args.pending]) {
    const tp = await resolveTranscriptFn(sid);
    if (!tp) continue;
    const target = sessions.find((s) => s.sessionId === sid)?.tmuxTarget
      ?? args.sessions.find((s) => s.sessionId === sid)?.tmuxTarget
      ?? null;
    const pane = { sid, tp, target };
    args.pending.delete(sid);
    args.panes.push(pane);
    args.offsets.set(sid, Bun.file(tp).size);
    args.send(`event: reset\ndata: ${JSON.stringify({ sid })}\n\n`);
    await args.pollOne?.(pane);
    await args.queueOne?.(pane);
    attached++;
  }
  return attached;
}

// Compact, spoken-summary-friendly snapshot of every live session, injected into
// the voice orchestrator's spawn prompt so its FIRST reply can be a proactive
// status briefing with no tool-call round-trip. Each session is classified:
//   BLOCKED  — sitting on a permission / plan / trust selector (needs the user NOW)
//   WORKING  — mid-turn
//   IDLE     — not busy, no pending prompt
// Blocked sessions carry the prompt question + option labels so she can name what
// the user has to decide. Built BEFORE the voice session is spawned, so it never
// lists itself.
async function voiceStatusSnapshot(): Promise<string> {
  let sessions;
  try {
    sessions = await listSessions();
  } catch {
    return "(session list unavailable)";
  }
  if (!sessions.length) return "(no sessions running)";
  const now = Date.now();
  const ago = (t: number | null): string => {
    if (!t) return "";
    const s = Math.max(0, Math.round((now - t) / 1000));
    if (s < 60) return `${s}s ago`;
    const m = Math.round(s / 60);
    if (m < 60) return `${m}m ago`;
    return `${Math.round(m / 60)}h ago`;
  };
  const clip = (t: string, n: number) => {
    const c = t.replace(/\s+/g, " ").trim();
    return c.length > n ? c.slice(0, n - 1).trimEnd() + "…" : c;
  };
  const lines: string[] = [];
  for (const s of sessions) {
    // Titles are often the whole kickoff prompt — clip hard so a line reads as a
    // label, not a paragraph.
    const name = clip(s.title || s.tmuxName || s.sessionId?.slice(0, 8) || "session", 60);
    const who = s.assignedUser ? ` [${s.assignedUser}]` : "";
    let status = "IDLE";
    let detail = "";
    if (s.tmuxTarget) {
      const pane = await capturePaneAsync(s.tmuxTarget);
      const tp = s.sessionId ? await resolveTranscript(s.sessionId) : null;
      const prompt = await resolveSessionPrompt(tp, panePromptSuppressed(s.tmuxTarget) ? null : pane);
      if (prompt) {
        status = "BLOCKED";
        const opts = prompt.options
          .map((o) => o.label)
          .filter(Boolean)
          .slice(0, 4)
          .join(" / ");
        detail = ` — needs an answer: "${clip(prompt.question, 100)}"${opts ? ` (${opts})` : ""}`;
      } else if (pane && isBusy(pane)) {
        status = "WORKING";
      }
    }
    // Skip "last ask" when it just restates the (clipped) title — common for the
    // agent sessions whose title IS their first prompt.
    const last = clip(s.lastUserText || "", 100);
    const redundant = last && name.replace(/…$/, "").startsWith(last.slice(0, 30));
    const lastBit = last && !redundant ? ` last ask: "${last}"` : "";
    const when = ago(s.lastActivityAt);
    lines.push(`- ${name}${who}: ${status}${detail}.${lastBit}${when ? ` (${when})` : ""}`);
  }
  return lines.join("\n");
}

// Best available interactive prompt for a session. Prefers a structured
// AskUserQuestion read from the transcript (exact text, survives the preview /
// multi-select / wrapped layouts the pane scraper can't follow), and falls back
// to the pane-scraped selector for prompts that only live in the TUI —
// permission, plan-approval (ExitPlanMode) and trust dialogs. Both shapes share
// { question, options:[{index,label,selected}] }, so the SSE `prompt` event and
// the client render either identically.
export async function resolveSessionPrompt(
  tp: string | null,
  pane: string | null,
  // A waiting phone sign-in request for this session, already looked up by the
  // caller (`phoneSignInPrompt`). It is the LAST resort on purpose: if the
  // agent's waiting `browser-sign-in request` call is itself sitting on a
  // permission dialog, that dialog is what needs answering first.
  signIn: SignInPrompt | null = null,
): Promise<(PanePrompt & PromptDetails) | (PendingPrompt & { kind: "question" }) | SignInPrompt | null> {
  // Native retry mode cannot accept a stale transcript question. The status
  // banner and error row explain the wait; it isn't an unanswered selector.
  if (claudePaneNotice(pane)) return null;
  if (tp) {
    const questions = await pendingToolQuestions(tp);
    if (questions) {
      // A multi-question call shows one question at a time: return the one on
      // the pane, or fall through to the pane scrape on Claude's review step.
      const screen = questions.length > 1 && pane ? parsePrompt(pane) : null;
      const pending = questionOnScreen(questions, screen && {
        question: screen.question,
        step: screen.step,
        review: !!screen.detail && /^Review your answers$/i.test(screen.question),
      });
      if (pending) return { ...pending, kind: "question" };
    }
  }
  if (pane) {
    // Pass the last user turn so the pane scraper can tell a scrolled-off assistant
    // preamble apart from the user's own scrolled-off prompt when surfacing context.
    const lastUser = tp ? await lastUserPromptText(tp).catch(() => null) : null;
    const scraped = parsePrompt(pane, lastUser ?? undefined);
    if (scraped) return { ...scraped, ...(await promptDetails(pane, scraped, tp)) };
  }
  return signIn;
}

// B4: what the needs-input panel shows for this selector. The pane says what
// kind it is; the transcript's pending call gives a permission's exact command,
// and the plan file Claude wrote gives the whole plan (a long plan is taller
// than the pane).
async function promptDetails(pane: string, scraped: PanePrompt, tp: string | null): Promise<PromptDetails> {
  const details = classifyPanePrompt(pane, scraped);
  if (details.kind === "permission" && tp) {
    const call = await pendingToolUse(tp).catch(() => null);
    if (call) {
      const fromTranscript = permissionFromToolUse(call.name, call.input);
      if (fromTranscript.command) details.permission = fromTranscript;
    }
  }
  if (details.kind === "plan" && details.plan?.file) {
    const path = details.plan.file.replace(/^~(?=\/)/, homedir());
    if (path.startsWith(join(homedir(), ".claude", "plans") + "/")) {
      const text = await Bun.file(path).text().catch(() => null);
      if (text?.trim()) details.plan = { text: text.trim().slice(0, 32 * 1024), file: path };
    }
  }
  return details;
}

function sseHeaders(): Record<string, string> {
  return {
    "Content-Type": "text/event-stream",
    "Cache-Control": "no-cache, no-transform",
    Connection: "keep-alive",
    "X-Accel-Buffering": "no",
  };
}

// ---------- server ----------

// Per-socket state for the browser terminal: which tmux session it attaches to
// and the initial geometry the client reported at connect time.
type TermSocketData = { sessionName: string; cols: number; rows: number; browserSignIn?: boolean; cuaStream?: CuaStream };

// Live PTY bridges keyed by their websocket, so message/close handlers can find
// the bridge to write to / tear down.
const termBridges = new WeakMap<object, PtyBridge>();
const termScrolls = new WeakMap<object, TermScroll>();
// A shell reached through the tunnel must prove Access let it in, not just rely
// on the edge policy being right (see src/access-jwt.ts). Read once at startup.
const termAccess = accessConfigFromEnv();
const termAccessKeys = cachedJwks();
const iphonePreviewHTTP = iphonePreviewRoutes();

// Parse a terminal dimension from a query param, clamped to a sane range so a
// bogus value can't allocate an absurd pty winsize.
function clampDim(raw: string | null, fallback: number): number {
  const n = parseInt(raw ?? "", 10);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(1, Math.min(500, n));
}

function startLeaseHeartbeat(): () => void {
  let stopped = false;
  let timer: ReturnType<typeof setTimeout> | null = null;
  const loop = async () => {
    if (stopped) return;
    try {
      const sessions = await listSessions();
      for (const s of sessions) {
        if (stopped) return;
        // ensure, not renew: `renewLease` no-ops unless the lease is already
        // ours, so sessions lfg ADOPTED rather than spawned never got one (7 of
        // 16 on this machine). That is fatal once `closed` means "no fresh
        // lease" — a leaseless running session would read as ended. Driving it
        // from enumeration removes the "remember to acquire" step entirely.
        if (s.sessionId) await ensureLease(s.sessionId, s.pid);
      }
      // The lease vanishes when a session ends; this host-local record is what
      // later says the closed row belongs here (see ran-here.ts). A claude row
      // counts only when its own pidfile names the id: a bare `claude` with no
      // readable pidfile is bound by guess (newest transcript in its cwd), and
      // a synced transcript from the other Mac is exactly what that guess picks.
      await noteRunningHere(
        sessions.flatMap((s) =>
          s.sessionId && (s.agent !== "claude" || sessionIdForPid(s.pid) === s.sessionId) ? [s.sessionId] : [],
        ),
      );
    } catch {}
    if (!stopped) timer = setTimeout(loop, 30_000);
  };
  timer = setTimeout(loop, 1_000);
  return () => {
    stopped = true;
    if (timer) clearTimeout(timer);
  };
}

export async function cmdServe(options: {
  /** Isolated acceptance servers expose the real routes without fleet workers. */
  backgroundTasks?: boolean;
  browserSignInHistoryPath?: string;
} = {}) {
  const backgroundTasks = options.backgroundTasks !== false;
  const taskStore = new TaskStore(join(PATHS.data, "scheduled-tasks.json"));
  // Which task started a session, for the repeat icon on list rows.
  const taskOrigins = cachedTaskOrigins(() => taskStore.read());
  const taskCall: TaskApiCall = async (path, body) => {
    const response = await handleHttp(new Request(`http://127.0.0.1:${PORT}${path}`, {
      method: body === undefined ? "GET" : "POST",
      ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
    }), server);
    if (!response) throw new Error("No response from session API");
    const data = await response.json() as any;
    if (!response.ok) throw new TaskError(data.error ?? `Session API returned ${response.status}`, response.status);
    return data;
  };
  const scheduledTasks = taskRuntime(taskStore, taskCall);
  const taskRoutes = scheduledTaskRoutes(taskStore, scheduledTasks, taskCall, { root: PATHS.root, port: PORT, defaultCwd: SELF_REPO });
  // Event journal + the one global session pump: the single live-delivery path.
  // The per-connection pumps behind /api/live/stream and /api/sessions/:id/stream
  // are gone along with the web client that was their last consumer, so live
  // delivery costs O(sessions) rather than O(connections x sessions), and a
  // busy/prompt fix lands in one place instead of two. See src/journal.ts.
  const journalPath = join(PATHS.data, "journal.db");
  const journal = Journal.open(journalPath);
  const chats = new ChatSessions(join(PATHS.data, "chat-sessions"), new NativeClaudeRunner(), {
    emit: (sid, type, payload) => { journal.append(sid, type, payload); },
    jobMcpURL: id=>`http://127.0.0.1:${PORT}/api/scheduled-tasks/mcp/${id}`,
    notificationInstructions: chatNotificationInstructions,
    beforeDelete: async id=>{
      try{await taskStore.cancelForChat(id);}
      catch(error){if(error instanceof TaskError)throw new ChatError(error.message,error.status);throw error;}
    },
  });
  await chats.ready;
  const chatJobs=new ChatJobs(taskStore,chats,{scheduler:scheduledTasks,migrateFrom:join(PATHS.data,'chat-jobs.json'),push:{devices:listDevices,hostId:()=>hostInfo().hostId,retire:unregisterDevice,send:async(device,payload)=>{if(!pushWatcherEnabled(PORT))return {ok:false,status:503,reason:'Push delivery is disabled for this host port.'};const cfg=apnsConfigFromEnv();return cfg?sendApns(device,payload,cfg):{ok:false,status:503,reason:'Push is not configured on this host.'};}}});
  await chatJobs.ready;
  // Every alert goes to every stored token; dev and simulator builds leave dead ones
  // behind. Prune tokens unseen for 60 days at start-up and every 6 hours.
  if (pushWatcherEnabled(PORT)) {
    const pruneDevices = () => { void pruneStaleDevices().then(n => { if (n) console.log(`[push] pruned ${n} device token(s) not seen for 60 days`); }).catch(() => {}); };
    pruneDevices();
    setInterval(pruneDevices, 6 * 3600_000).unref?.();
  }
  const jobAPI=chatJobRoutes(chatJobs,taskRoutes,chats);
  const stopChats = () => { void scheduledTasks.close().then(()=>chats.close()).finally(() => process.exit(0)); };
  process.once("SIGTERM", stopChats);
  process.once("SIGINT", stopChats);
  const chatAPI = chatRoutes(chats);
  const rawSessions = async () => [...await listSessions(), ...await chats.sessions()];
  const notifications = new SessionNotifications(join(PATHS.data, "session-notifications.json"), {
    sessions: rawSessions,
    emit: (sid, notification) => { journal.append(sid, "notification", { sid, notification }); },
    devices: listDevices,
    send: async (device, payload) => {
      if (!backgroundTasks || !pushWatcherEnabled(PORT)) return { ok: false, status: 503, reason: "Push delivery is disabled for this host port." };
      const cfg = apnsConfigFromEnv();
      return cfg ? sendApns(device, { ...payload, hostId: hostInfo().hostId, seq: journal.head() }, cfg)
        : { ok: false, status: 503, reason: "Push is not configured on this host." };
    },
  });
  await notifications.ready;
  const notificationAPI = sessionNotificationRoutes(notifications);
  const allSessions = async () => (await rawSessions()).map(session => {
    const notification = session.sessionId ? notifications.latest(session.sessionId) : undefined;
    return { ...session, notification,
      completionNotification: session.sessionId ? notifications.latestCompletion(session.sessionId) : undefined,
    };
  });
  const browserFrames = new BrowserFrameStore();
  const browserSignIn = new BrowserSignInHub(undefined, {historyPath: options.browserSignInHistoryPath ?? join(homedir(), ".lfg", "phone-sign-in-history.json")});
  setSendqJournal(journal);
  setSendqStore(SendqStore.open(journalPath));
  // A waiting phone sign-in request is a question to the user, so it rides the
  // same `prompt` primitive as AskUserQuestion: journal delta, REST snapshot,
  // push watcher, Live Activity row, and the client's needs-input grouping all
  // follow from this one lookup.
  const signInPrompt = (sid: string) => phoneSignInPrompt(browserSignIn.requests, sid);
  if (backgroundTasks) startJournalPump(journal, {
    resolvePrompt: (tp, pane, sid) => resolveSessionPrompt(tp, pane, signInPrompt(sid)),
    browserFrames,
  });
  if (backgroundTasks) startLeaseHeartbeat();
  // A scratch server on a spare port shares this host's `~/.lfg` token store, so
  // letting it run a watcher means real pushes to a real phone from a throwaway
  // process — and two watchers fighting over one Live Activity.
  const ensurePushWatcher = () => {
    if (!backgroundTasks || !pushWatcherEnabled(PORT)) return;
    startPushWatcher((l) => console.log(l), {
      sessions: allSessions,
      head: () => journal.head(),
      hostId: () => hostInfo().hostId,
      hostName: () => hostInfo().hostName,
      signInPrompt,
      completionNotification: sid => notifications.latestCompletion(sid),
    });
  };

  const cua = new CuaMCP();
  const cuaContainers = await loadCuaContainers(cua);
  const cuaRoutes = messageRoutes(cua, join(PATHS.data, "cua-messages"), (req, cuaStream) => server.upgrade(req, { data: { cuaStream, sessionName: "", cols: 0, rows: 0 } }), cuaContainers, { runtime: cuaContainers ?? new CuaContainerRuntime() });
  cuaRoutes.startIdleCleanup();

  const server = Bun.serve({
    port: PORT,
    hostname: HOST,
    idleTimeout: 240,
    websocket: {
      // The browser terminal: each socket owns a PTY attached to a persistent
      // tmux shell session. Input arrives as binary frames (raw keystrokes);
      // text frames are JSON control messages (resize). Output is streamed back
      // as binary frames — the full raw VT byte stream a faithful renderer wants.
      idleTimeout: 600,
      open(ws: ServerWebSocket<TermSocketData>) {
        if (ws.data.cuaStream) { ws.data.cuaStream.open(ws); return; }
        if (ws.data.browserSignIn) { browserSignIn.open(ws); return; }
        try {
          const { sessionName, cols, rows } = ws.data;
          restoreTermWindowAutoSize(sessionName);
          const bridge = new PtyBridge(
            ["tmux", "new-session", "-A", "-s", sessionName],
            { cols, rows, cwd: homedir() },
          );
          bridge.onData((chunk) => {
            try {
              ws.send(chunk);
            } catch {}
          });
          bridge.onExit(() => {
            try {
              ws.close();
            } catch {}
          });
          termBridges.set(ws, bridge);
          termScrolls.set(ws, new TermScroll(sessionName));
        } catch (e) {
          try {
            ws.send(`\r\n[lfg] failed to open terminal: ${(e as Error).message}\r\n`);
            ws.close();
          } catch {}
        }
      },
      message(ws: ServerWebSocket<TermSocketData>, message) {
        if (ws.data.cuaStream) { ws.data.cuaStream.message(message); return; }
        if (ws.data.browserSignIn) { browserSignIn.message(ws, message); return; }
        const bridge = termBridges.get(ws);
        if (!bridge) return;
        if (typeof message === "string") {
          // Control channel (resize). Anything unparseable is ignored.
          try {
            const ctrl = JSON.parse(message) as {
              t?: string;
              cols?: number;
              rows?: number;
              lines?: number;
            };
            if (ctrl.t === "resize" && ctrl.cols && ctrl.rows)
              bridge.resize(ctrl.cols, ctrl.rows);
            // Touch scrolling through tmux history (src/term-scroll.ts).
            if (ctrl.t === "scroll" && typeof ctrl.lines === "number")
              void termScrolls.get(ws)?.scroll(ctrl.lines);
          } catch {}
          return;
        }
        // Binary frame = raw keystrokes. Routed through the scroller so a
        // keystroke after scrolling leaves copy-mode first, in order.
        const bytes = new Uint8Array(message as Uint8Array);
        const scroll = termScrolls.get(ws);
        if (scroll) scroll.input(() => bridge.write(bytes));
        else bridge.write(bytes);
      },
      close(ws: ServerWebSocket<TermSocketData>) {
        if (ws.data.cuaStream) { ws.data.cuaStream.close(); return; }
        if (ws.data.browserSignIn) { browserSignIn.close(ws); return; }
        const bridge = termBridges.get(ws);
        termBridges.delete(ws);
        termScrolls.delete(ws);
        // Tears down our attach client; the tmux session itself persists so the
        // shell (and any in-flight OAuth / long command) survives a reconnect.
        bridge?.close();
      },
    },
    // Backstop for any uncaught throw in fetch(). Without this Bun returns a
    // bare, unstructured 500 (the flakey list-view 500s traced to a spawn-storm
    // RangeError escaping listSessions()). Return structured JSON instead so the
    // client sees a real error shape, and log it for diagnosis.
    error(e: Error) {
      console.error(`[serve] unhandled fetch error: ${e?.stack ?? e}`);
      return new Response(JSON.stringify({ error: "internal error" }), {
        status: 500,
        headers: { "Content-Type": "application/json" },
      });
    },
    async fetch(req, server) {
      const res = await handleHttp(req, server);
      return res instanceof Response ? compressJsonResponse(req, res) : res;
    },
  });

  // The whole HTTP surface, unchanged — hoisted so the `fetch` above can gzip
  // every JSON response at one boundary instead of at 100 call sites.
  async function handleHttp(
    req: Request,
    server: Server<TermSocketData>,
  ): Promise<Response | undefined> {
      const url = new URL(req.url);
      const path = url.pathname;

      const notificationResponse = await notificationAPI(req);
      if (notificationResponse) return notificationResponse;

      const jobResponse=await jobAPI(req);
      if(jobResponse)return jobResponse;

      const chatResponse = await chatAPI(req);
      if (chatResponse) return chatResponse;

      if (path.startsWith("/api/message/")) return await cuaRoutes(req);

      if (path.startsWith("/api/iphone-preview/")) return iphonePreviewHTTP(req);

      if (path.startsWith("/api/scheduled-tasks")) return (await taskRoutes(req)) ?? err(404, "not found");

      if (path === "/api/browser-sign-in/adapter") {
        if (req.method !== "GET" || !allowsSignInAdapter(req)) return err(403, "Local browser adapter required");
        const ok = server.upgrade(req, { data: { browserSignIn: true, sessionName: "", cols: 0, rows: 0 } });
        return ok ? undefined : err(400, "Expected a websocket upgrade");
      }
      if (path.startsWith("/api/browser-sign-in/")) return signInHTTP(req, browserSignIn);

      // TEMPORARY (2026-08-07): memory-leak instrumentation. Splits the growth
      // between the JS heap, external/ArrayBuffer bytes, and everything else, so
      // a retention leak can be told apart from native/fragmentation growth.
      // Remove once the leak in the 2026-08-07 freeze investigation is closed.
      if (path === "/api/debug/mem" && req.method === "GET") {
        const mu = process.memoryUsage();
        return json({
          at: Date.now(),
          uptimeSec: Math.round(process.uptime()),
          rssMB: +(mu.rss / 1048576).toFixed(1),
          heapTotalMB: +(mu.heapTotal / 1048576).toFixed(1),
          heapUsedMB: +(mu.heapUsed / 1048576).toFixed(1),
          externalMB: +(mu.external / 1048576).toFixed(1),
          arrayBuffersMB: +((mu as { arrayBuffers?: number }).arrayBuffers ?? 0) / 1048576,
          journalListeners: journal.listenerCount(),
          journalHead: journal.head(),
          browserFrames: browserFrames.debugStats(),
          runs: RUNS.size,
        });
      }

      // Latest browser screenshot for a session. Metadata rides the durable SSE
      // journal; the potentially-large bytes stay process-local and are fetched
      // only by a detail screen that is actually showing the preview.
      if (path === "/api/browser/frame" && req.method === "GET") {
        const sessionId = url.searchParams.get("sessionId");
        if (!sessionId) return err(400, "sessionId query param required");
        return browserFrames.response(sessionId, url.searchParams.get("frameId"));
      }

      if (path === "/api/browser/frame/meta" && req.method === "GET") {
        const sessionId = url.searchParams.get("sessionId");
        if (!sessionId) return err(400, "sessionId query param required");
        return browserFrames.metadataResponse(sessionId);
      }

      // Prototype seam for visible end-to-end verification. Production frames
      // enter through transcript extraction above; this endpoint exercises the
      // identical journal + image-fetch path with a known screenshot.
      if (path === "/api/browser/frame" && req.method === "POST") {
        const sessionId = url.searchParams.get("sessionId");
        if (!sessionId) return err(400, "sessionId query param required");
        const contentType = (req.headers.get("content-type") ?? "").split(";")[0];
        const data = new Uint8Array(await req.arrayBuffer());
        const meta = publishBrowserFrame(journal, browserFrames, sessionId, {
          data,
          contentType,
          source: "prototype",
        });
        if (!meta) return err(400, "unsupported, empty, oversized, or duplicate frame");
        return json(meta, { status: 201 });
      }

      // ---- browser terminal (websocket upgrade) ----
      if (path === "/api/term" || path === "/api/term/scan") {
        const access = await authorizeTunnelledRequest(req, termAccess, termAccessKeys);
        if (!access.ok) {
          console.warn(`[term] refused tunnelled ${path}: ${access.reason}`);
          return err(403, "terminal requires a verified Cloudflare Access session");
        }
      }
      if (path === "/api/term") {
        const sessionName = termSessionName(url.searchParams.get("session") || "main");
        const cols = clampDim(url.searchParams.get("cols"), 80);
        const rows = clampDim(url.searchParams.get("rows"), 24);
        const ok = server.upgrade(req, {
          data: { sessionName, cols, rows },
        });
        if (ok) return undefined; // upgraded — Bun takes over the socket
        return err(400, "expected a websocket upgrade");
      }

      // Detect links in the terminal for the tappable-chip UI. A long URL is
      // wrapped across rows in the rendered terminal (and often hard-wrapped by
      // the app, so tmux -J can't help). We reconstruct full URLs from the pane
      // by stitching full-width rows, and also read any OSC 8 hyperlink targets.
      if (path === "/api/term/scan" && req.method === "GET") {
        const target = termSessionName(url.searchParams.get("session") || "main");
        const plain = capturePaneScroll(target);
        if (plain == null) return json({ urls: [] });
        const urls = detectUrls({
          plain,
          escaped: capturePaneEscaped(target) ?? undefined,
          width: paneWidth(target) ?? 80,
        });
        return json({ urls });
      }


      // ---- voice TTS proxy: forward to the self-hosted SuperTonic service on
      // the control-plane box. The token + upstream URL live server-side (.env)
      // so the browser never sees them; the client just plays the returned WAV.
      if (path === "/api/voice/tts" && req.method === "POST") {
        const up = process.env.TTS_UPSTREAM;
        const tok = process.env.TTS_TOKEN;
        if (!up || !tok) return err(503, "tts not configured");
        const body = (await req.json().catch(() => null)) as {
          text?: string;
          voice?: string;
        } | null;
        const text = body?.text?.trim();
        if (!text) return err(400, "expected { text }");
        try {
          const r = await fetch(`${up}/tts`, {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              Authorization: `Bearer ${tok}`,
            },
            body: JSON.stringify({ text, voice: body?.voice || "F1" }),
            signal: AbortSignal.timeout(30000),
          });
          if (!r.ok) return err(502, `tts upstream ${r.status}`);
          return new Response(r.body, {
            headers: { "Content-Type": "audio/wav", "Cache-Control": "no-store" },
          });
        } catch {
          return err(502, "tts upstream unreachable");
        }
      }

      // ---- voice STT proxy: forward uploaded WAV audio to the self-hosted
      // faster-whisper service; returns { text }. Keeps the device thin (no
      // local Whisper model).
      if (path === "/api/voice/stt" && req.method === "POST") {
        const up = process.env.TTS_UPSTREAM;
        const tok = process.env.TTS_TOKEN;
        if (!up || !tok) return err(503, "stt not configured");
        const audio = await req.arrayBuffer();
        if (!audio.byteLength) return err(400, "empty audio");
        try {
          const r = await fetch(`${up}/stt`, {
            method: "POST",
            headers: {
              "Content-Type": "application/octet-stream",
              Authorization: `Bearer ${tok}`,
            },
            body: audio,
            signal: AbortSignal.timeout(30000),
          });
          if (!r.ok) return err(502, `stt upstream ${r.status}`);
          return new Response(r.body, { headers: { "Content-Type": "application/json" } });
        } catch {
          return err(502, "stt upstream unreachable");
        }
      }

      // ---- voice speaker-ID proxy: forward uploaded WAV to the upstream
      // /identify (resemblyzer) and return { embedding }. The client compares
      // the embedding (cosine) against its enrolled refs in localStorage to gate
      // barge-ins to known speakers — keeps refs on-device, box stays stateless.
      if (path === "/api/voice/identify" && req.method === "POST") {
        const up = process.env.TTS_UPSTREAM;
        const tok = process.env.TTS_TOKEN;
        if (!up || !tok) return err(503, "identify not configured");
        const audio = await req.arrayBuffer();
        if (!audio.byteLength) return err(400, "empty audio");
        try {
          const r = await fetch(`${up}/identify`, {
            method: "POST",
            headers: {
              "Content-Type": "application/octet-stream",
              Authorization: `Bearer ${tok}`,
            },
            body: audio,
            signal: AbortSignal.timeout(30000),
          });
          if (!r.ok) return err(502, `identify upstream ${r.status}`);
          return new Response(r.body, { headers: { "Content-Type": "application/json" } });
        } catch {
          return err(502, "identify upstream unreachable");
        }
      }

      // ---- extension backend proxy (optional, config-driven) ----
      // A same-origin reverse proxy for runtime UI extensions that must call a
      // private backend WITHOUT shipping its token to the browser. Fully driven
      // by env (no defaults, no hardcoded hosts) — builds that set nothing get
      // no proxy:
      //   LFG_PROXY_PREFIX    path prefix to match (e.g. "/_ext")
      //   LFG_PROXY_UPSTREAM  upstream origin to forward to
      //   LFG_PROXY_TOKEN     bearer token injected server-side
      //   LFG_PROXY_ALLOW     comma-sep allowed upstream path prefixes (empty = all)
      const proxyPrefix = process.env.LFG_PROXY_PREFIX;
      if (proxyPrefix && path.startsWith(proxyPrefix + "/")) {
        const upstream = (process.env.LFG_PROXY_UPSTREAM || "").replace(/\/$/, "");
        const tok = process.env.LFG_PROXY_TOKEN || "";
        if (!upstream || !tok) return err(503, "proxy not configured");
        const upstreamPath = path.slice(proxyPrefix.length);
        const allow = (process.env.LFG_PROXY_ALLOW || "")
          .split(",")
          .map((s) => s.trim())
          .filter(Boolean);
        if (allow.length && !allow.some((p) => upstreamPath.startsWith(p))) {
          return err(403, "forbidden path");
        }
        try {
          const r = await fetch(`${upstream}${upstreamPath}${url.search}`, {
            method: req.method,
            headers: {
              "Content-Type": req.headers.get("content-type") || "application/json",
              Authorization: `Bearer ${tok}`,
            },
            body: req.method === "GET" || req.method === "HEAD" ? undefined : await req.text(),
            signal: AbortSignal.timeout(30000),
          });
          return new Response(r.body, {
            status: r.status,
            headers: {
              "Content-Type": r.headers.get("content-type") || "application/json",
              "Cache-Control": "no-store",
            },
          });
        } catch {
          return err(502, "proxy upstream unreachable");
        }
      }

      // ---- legacy flat reports (for back-compat with old UI bookmarks) ----
      if (path === "/api/reports") return json({ reports: await listLegacyReports() });
      {
        const m = path.match(/^\/api\/reports\/(\d{4}-\d{2}-\d{2})$/);
        if (m) {
          const raw = await readLegacyReport(m[1]);
          if (raw === null) return err(404, "not found");
          return json({ date: m[1], raw });
        }
      }

      // ---- agents ----
      if (path === "/api/agents") {
        const agents = await listAgents();
        const out = await Promise.all(
          agents.map(async (a) => {
            const reps = await listAgentReports(a.name);
            return {
              name: a.name,
              title: a.frontmatter.title ?? a.name,
              enabled: a.frontmatter.enabled !== false,
              inputCount: a.frontmatter.inputs?.length ?? 0,
              lastReport: reps[0]
                ? { date: reps[0].date, bytes: reps[0].bytes, mtime: reps[0].mtime }
                : null,
            };
          }),
        );
        return json({ agents: out });
      }

      {
        const m = path.match(/^\/api\/agents\/([a-z0-9_-]+)$/);
        if (m) {
          const name = m[1];
          if (req.method === "GET") {
            try {
              const a = await loadAgent(name);
              return json({
                name: a.name,
                filePath: a.filePath,
                frontmatter: a.frontmatter,
                body: a.body,
                raw: a.raw,
              });
            } catch (e) {
              return err(404, e instanceof Error ? e.message : String(e));
            }
          }
          if (req.method === "PUT") {
            const body = (await req.json().catch(() => null)) as { content?: unknown } | null;
            if (!body || typeof body.content !== "string")
              return err(400, "expected { content: string }");
            try {
              const a = await writeAgent(name, body.content);
              return json({ ok: true, name: a.name });
            } catch (e) {
              return err(400, e instanceof Error ? e.message : String(e));
            }
          }
          return err(405, "method not allowed");
        }
      }

      {
        const m = path.match(/^\/api\/agents\/([a-z0-9_-]+)\/reports$/);
        if (m) {
          const reps = await listAgentReports(m[1]);
          return json({ agent: m[1], reports: reps });
        }
      }

      {
        const m = path.match(
          /^\/api\/agents\/([a-z0-9_-]+)\/reports\/(\d{4}-\d{2}-\d{2})$/,
        );
        if (m) {
          const r = await readAgentReport(m[1], m[2]);
          if (!r) return err(404, "not found");
          return json(r);
        }
      }

      // ---- auto agents (streamlined: prompt + schedule → findings) ----
      if (path === "/api/auto/agents") {
        if (req.method === "GET") {
          const agents = await listAutoAgents();
          return json({
            agents: agents.map((a) => ({ ...a, running: isRunning(a.id) })),
            tz: process.env.LFG_SCHED_TZ ?? "Asia/Hong_Kong",
          });
        }
        if (req.method === "POST") {
          const b = (await req.json().catch(() => null)) as {
            id?: string;
            name?: string;
            prompt?: string;
            schedule?: string;
            enabled?: boolean;
            cwd?: string;
            tools?: string[];
          } | null;
          if (!b?.name || !b?.prompt || !b?.schedule) {
            return err(400, "name, prompt and schedule are required");
          }
          const agent = await saveAutoAgent({
            id: b.id,
            name: b.name,
            prompt: b.prompt,
            schedule: b.schedule,
            enabled: b.enabled !== false,
            cwd: b.cwd,
            tools: Array.isArray(b.tools) ? b.tools : undefined,
          });
          return json({ agent });
        }
      }
      {
        const m = path.match(/^\/api\/auto\/agents\/([a-z0-9_-]+)$/);
        if (m && req.method === "DELETE") {
          await deleteAutoAgent(m[1]);
          return json({ ok: true });
        }
      }
      {
        const m = path.match(/^\/api\/auto\/agents\/([a-z0-9_-]+)\/run$/);
        if (m && req.method === "POST") {
          const agent = await getAutoAgent(m[1]);
          if (!agent) return err(404, "unknown auto agent");
          // fire-and-forget; the finding surfaces via the findings poll
          void runAutoAgent(agent, (l) => console.log(l)).catch((e) =>
            console.error("[auto] manual run failed:", e),
          );
          return json({ ok: true });
        }
      }
      if (path === "/api/auto/findings" && req.method === "GET") {
        const status = url.searchParams.get("status") || undefined;
        return json({ findings: await listFindings(status) });
      }
      {
        const m = path.match(/^\/api\/auto\/findings\/([0-9a-f]+)$/);
        if (m && req.method === "POST") {
          const b = (await req.json().catch(() => null)) as {
            status?: "open" | "dismissed" | "session" | "read";
            sessionId?: string;
          } | null;
          const patch: { status?: "open" | "dismissed" | "session" | "read"; sessionId?: string } = {};
          if (b?.status) patch.status = b.status;
          if (b?.sessionId) patch.sessionId = b.sessionId;
          const f = await updateFinding(m[1], patch);
          if (!f) return err(404, "unknown finding");
          return json({ finding: f });
        }
      }

      // ---- runs ----
      {
        const m = path.match(/^\/api\/agents\/([a-z0-9_-]+)\/run$/);
        if (m && req.method === "POST") {
          try {
            await loadAgent(m[1]);
          } catch (e) {
            return err(404, e instanceof Error ? e.message : String(e));
          }
          const state = await startRun(m[1]);
          return json({ runId: state.id, agent: state.agent, date: state.date });
        }
      }

      {
        const m = path.match(/^\/api\/agents\/([a-z0-9_-]+)\/runs\/([0-9a-f]+)$/);
        if (m) {
          const state = RUNS.get(m[2]);
          if (!state) return err(404, "run not found");
          if (req.headers.get("accept")?.includes("text/event-stream")) {
            const stream = new ReadableStream({
              start(controller) {
                const send = (ev: { line?: string; final?: RunState }) => {
                  if (ev.line) {
                    controller.enqueue(
                      `event: log\ndata: ${JSON.stringify(ev.line)}\n\n`,
                    );
                  }
                  if (ev.final) {
                    controller.enqueue(
                      `event: ${ev.final.status}\ndata: ${JSON.stringify({
                        status: ev.final.status,
                        result: ev.final.result,
                        error: ev.final.error,
                      })}\n\n`,
                    );
                    controller.close();
                  }
                };
                for (const l of state.logs) send({ line: l });
                if (state.status !== "running") {
                  send({ final: state });
                  return;
                }
                state.subscribers.add(send);
              },
              cancel() {
                // sub gets evicted with the run eventually
              },
            });
            return new Response(stream, { headers: sseHeaders() });
          }
          // plain JSON status
          return json({
            id: state.id,
            agent: state.agent,
            status: state.status,
            logs: state.logs,
            result: state.result,
            error: state.error,
          });
        }
      }

      // ---- actions ----
      {
        const m = path.match(
          /^\/api\/actions\/([a-z0-9_-]+)\/(\d{4}-\d{2}-\d{2})$/,
        );
        if (m && req.method === "GET") {
          const rows = await readActionsSidecar(m[1], m[2]);
          return json({ agent: m[1], date: m[2], actions: rows });
        }
      }

      if (path === "/api/actions/execute" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as {
          agent?: string;
          date?: string;
          id?: string;
          force?: boolean;
        } | null;
        if (!body?.agent || !body.date || !body.id)
          return err(400, "expected { agent, date, id }");
        try {
          const r = await executeAction(body.agent, body.date, body.id, {
            force: !!body.force,
          });
          return json(r);
        } catch (e) {
          return err(400, e instanceof Error ? e.message : String(e));
        }
      }

      // Run several selected actions inside ONE agent session (one worktree),
      // instead of one dispatched agent per action.
      if (path === "/api/actions/execute-combined" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as {
          agent?: string;
          date?: string;
          ids?: string[];
          force?: boolean;
        } | null;
        if (!body?.agent || !body.date || !Array.isArray(body.ids) || body.ids.length === 0)
          return err(400, "expected { agent, date, ids: string[] }");
        try {
          const r = await executeActionsCombined(body.agent, body.date, body.ids, {
            force: !!body.force,
          });
          return json(r);
        } catch (e) {
          return err(400, e instanceof Error ? e.message : String(e));
        }
      }

      // ---- multi-user (session tagging) ----
      if (path === "/api/users") {
        return json({ users: userRoster() });
      }

      // ---- host identity (multi-host) ----
      // The iOS client fans out to every configured host and uses this to label
      // sessions by machine and dedupe a host reached via two URLs.
      if (path === "/api/info") {
        return json(hostInfo());
      }

      // ---- keepalive ----
      // Tiny 200 the client pings every ~10s per live host: keeps carrier-NAT
      // mappings on the phone's cellular path warm (idle UDP bindings expire in
      // ~30s and their expiry is what forces Tailscale re-punch flaps), doubles
      // as an RTT sample, and detects a dead path in both directions fast.
      if (path === "/api/ping") {
        return json({ ok: true, seq: journal.head(), ts: Date.now() });
      }

      // ---- journaled event page (cursor-resumable, non-streaming) ----
      // GET /api/events/page?since=<seq>&limit=<n>. Mirrors /api/events replay
      // semantics for background wakes where iOS has a short fetch window and
      // wants one bounded JSON page instead of holding an SSE stream.
      if (path === "/api/events/page") {
        const since = Number(url.searchParams.get("since") ?? "0");
        const cursor = Number.isFinite(since) && since >= 0 ? Math.floor(since) : 0;
        const rawLimit = Number(url.searchParams.get("limit") ?? "200");
        const limit = Math.max(
          1,
          Math.min(1000, Number.isFinite(rawLimit) ? Math.floor(rawLimit) : 200),
        );
        const head = journal.head();
        if (!journal.canServe(cursor)) {
          console.log(`[events] page since=${cursor} limit=${limit} head=${head} served=0`);
          return json({ events: [], head, canServe: false });
        }
        const events = journal.since(cursor, limit);
        console.log(
          `[events] page since=${cursor} limit=${limit} head=${head} served=${events.length}`,
        );
        return json({ events, head, canServe: true });
      }

      // ---- journaled event stream (cursor-resumable) ----
      // GET /api/events?since=<seq>. Replays every journaled event after the
      // client's cursor, then streams live — one stream covers ALL sessions on
      // this host (no ids= selection, so nothing ever needs rebuilding when
      // sessions open/close/transfer). SSE `id:` carries the seq; the client
      // persists the last-applied seq per host and resumes losslessly. An
      // unserviceable cursor (predates retention, or from a previous journal
      // lifetime) gets `event: resync` — the client full-refreshes via REST and
      // resets its cursor to the accompanying head.
      if (path === "/api/events") {
        const since = Number(url.searchParams.get("since") ?? "0");
        const cursor = Number.isFinite(since) && since >= 0 ? Math.floor(since) : 0;
        // One line per connect: low-volume, and the observable that proves
        // cursor-resume behavior in the field (client's since vs our head).
        console.log(`[events] connect since=${cursor} head=${journal.head()}`);
        const stream = journalEventStream(journal, cursor);
        return new Response(stream, { headers: sseHeaders() });
      }

      // ---- running claude sessions ----
      if (path === "/api/repos") {
        return json({ repos: await listRepos() });
      }

      if (path === "/api/models" && req.method === "GET") {
        return json(await currentModelCatalog(url.searchParams.get("refresh") === "1"));
      }

      // Directories for new sessions: scanned repos + the root and inbox
      // fallbacks. Create a new directory or reconfigure the inbox.
      if (path === "/api/dirs") {
        return json({ root: rootDir(), inbox: inboxDir(), repos: await listRepos() });
      }
      if (path === "/api/dirs/new" && req.method === "POST") {
        const b = (await req.json().catch(() => null)) as { name?: string } | null;
        if (!b?.name?.trim()) return err(400, "name required");
        const dir = createDir(b.name);
        if (!dir) return err(400, "invalid directory name");
        ensureFolderTrusted(dir.cwd);
        return json({ ok: true, ...dir });
      }
      if (path === "/api/dirs/inbox" && req.method === "POST") {
        const b = (await req.json().catch(() => null)) as { path?: string } | null;
        if (!b?.path?.trim()) return err(400, "path required");
        const inbox = setInbox(b.path);
        ensureFolderTrusted(inbox);
        return json({ ok: true, inbox });
      }

      // Serve an agent-produced file (image/video/pdf/md/…) by absolute path so
      // the client can render it inline. Scoped to a few roots and hardened
      // against traversal via realpath containment. Read-only GET. Same
      // unauthenticated-behind-Tailscale posture as the rest of the API (the
      // terminal already grants full shell, so this adds no new exposure).
      if (path === "/api/file") {
        // `URLSearchParams` applies FORM decoding, so a literal `+` in a
        // filename arrives here as a space — and `+` is legal in a query, so
        // Foundation's URLComponents never escaped it. Screenshot names carry
        // `+` routinely (`…-t+3.5s.jpg`) and every one 404'd. Read the raw
        // query too and try the literal reading first; the form reading stays
        // as a fallback so a client that really does mean a space still works.
        const candidates = filePathCandidates(url);
        if (!candidates.length) return err(400, "path query param required");
        // Roots the client may fetch from. homedir() already covers ~everything
        // under the user's home; the temp dirs are added because codex (unlike
        // Claude Code, which is instructed to write into cwd/home) saves
        // screenshots to /tmp and $TMPDIR/.../T and presents those paths in its
        // messages — without these they render as file cards that 404 on tap.
        // Adding /tmp is strictly less exposure than the already-served homedir.
        const rootCandidates = [
          REPOS_ROOT,
          SELF_REPO,
          homedir(),
          tmpdir(), // $TMPDIR — on macOS /var/folders/.../T
          "/tmp",
          "/private/tmp", // macOS /tmp realpaths here
        ];
        const roots = await Promise.all(
          rootCandidates.map(async (r) => {
            try { return await realpath(r); } catch { return r; }
          }),
        );
        // Resolve each reading of the query in turn and serve the first that is
        // both inside a root and actually on disk. Containment is re-checked per
        // candidate, so the fallback can never widen what is reachable.
        let real: string | null = null;
        let outsideRoots = false;
        for (const candidate of candidates) {
          // Agents write `~/dev/…` in their handoff prose as often as an
          // absolute path. Only the host knows what `~` is, so expand it here —
          // a client that tried would either guess or (worse) treat it as
          // relative and join it to the session cwd, a path that cannot exist.
          const requested = candidate.startsWith("~") ? expandUserPath(candidate) : candidate;
          let resolved: string;
          try {
            resolved = await realpath(requested);
          } catch {
            continue;
          }
          if (!roots.some((r) => resolved === r || resolved.startsWith(r + "/"))) {
            outsideRoots = true;
            continue;
          }
          if (!(await Bun.file(resolved).exists())) continue;
          real = resolved;
          break;
        }
        if (real == null)
          return outsideRoots ? err(403, "path outside allowed roots") : err(404, "file not found");
        const original = Bun.file(real);
        // `w=<px>`: serve a cached downscaled JPEG rendition instead of the
        // original raster (see file-thumbs.ts — the phone path can be 50 KB/s,
        // and a 9 MB screenshot is 228 KB at 1200 px). Falls back to the
        // original bytes whenever a rendition can't be made.
        let f = original;
        let contentType = original.type || "application/octet-stream";
        let cacheControl = "private, max-age=60";
        let etag: string | null = null;
        const width = renditionWidth(url.searchParams.get("w"));
        if (width && isRenditionCandidate(real)) {
          const rendition = await renditionFor(real, width);
          if (rendition) {
            if (req.headers.get("if-none-match") === rendition.etag) {
              return new Response(null, {
                status: 304,
                headers: { ETag: rendition.etag, "Cache-Control": RENDITION_CACHE_CONTROL },
              });
            }
            f = Bun.file(rendition.path);
            contentType = rendition.type;
            cacheControl = RENDITION_CACHE_CONTROL;
            etag = rendition.etag;
          }
        }
        const size = f.size;
        const baseHeaders: Record<string, string> = {
          "Content-Type": contentType,
          "Cache-Control": cacheControl,
          ...(etag ? { ETag: etag } : {}),
          // iOS AVPlayer streams remote video with Range requests and refuses
          // to play a source that answers 200-with-the-whole-file. Advertise
          // range support so it issues a 206-based progressive load.
          "Accept-Ranges": "bytes",
        };
        // Honor a single byte-range (bytes=start-end | bytes=start- | bytes=-suffix).
        const rangeHeader = req.headers.get("range");
        const m = rangeHeader && /^bytes=(\d*)-(\d*)$/.exec(rangeHeader.trim());
        if (m) {
          let start = m[1] === "" ? NaN : parseInt(m[1], 10);
          let end = m[2] === "" ? NaN : parseInt(m[2], 10);
          if (Number.isNaN(start)) {
            // suffix range: last N bytes
            start = Math.max(0, size - end);
            end = size - 1;
          } else if (Number.isNaN(end)) {
            end = size - 1;
          }
          if (start < 0 || start >= size || start > end) {
            return new Response(null, {
              status: 416,
              headers: { "Content-Range": `bytes */${size}`, "Accept-Ranges": "bytes" },
            });
          }
          end = Math.min(end, size - 1);
          return new Response(f.slice(start, end + 1), {
            status: 206,
            headers: {
              ...baseHeaders,
              "Content-Range": `bytes ${start}-${end}/${size}`,
              "Content-Length": String(end - start + 1),
            },
          });
        }
        return new Response(f, { headers: baseHeaders });
      }

      if (path === "/api/sessions") {
        // Carry the pump's current prompt on the row. The journal event is a
        // DELTA — a client whose cursor starts at the head (fresh launch, new
        // install, pruned journal) never receives a prompt asserted before it
        // connected, and would show a parked session as plain "Running" with no
        // panel and no preamble (the turn isn't in the transcript yet either).
        // Reading the pump's last durable statement costs one indexed row per
        // session; re-scraping panes here would not be affordable.
        const sessions = await allSessions();
        const origins = await taskOrigins();
        return json({
          sessions: sessions.map((s) =>
            withTaskOrigin(s.sessionId ? { ...s, prompt: journal.latestPrompt(s.sessionId) } : s, origins),
          ),
        });
      }

      // Compact current-state contract for lightweight clients such as the
      // macOS menu-bar window. Prompt state already belongs to the one global
      // journal pump; reading its latest durable value avoids re-scraping every
      // tmux pane once per connected client.
      if (path === "/api/session-states") {
        const sessions = await listSessions();
        return json({
          needsInputSessionIds: sessions.flatMap((session) =>
            session.sessionId && journal.promptPresent(session.sessionId)
              ? [session.sessionId]
              : [],
          ),
        });
      }

      if (path === "/api/account-usage" && req.method === "GET") {
        return json(await accountUsage(), { headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
      }

      // Compatibility for older clients, using the same current credentials
      // and account-scoped cache as the new account usage screen.
      if (path === "/api/claude/usage") {
        const usage = await claudeAccountUsage();
        const legacyWindow = (duration: number) => {
          const window = usage.windows.find(window => window.durationMinutes === duration && !window.name);
          return { pct: window?.usedPercent ?? null, resetsAt: window?.resetsAt ?? null };
        };
        return json({ ok: usage.status === "ok", fiveHour: legacyWindow(300), sevenDay: legacyWindow(10080) });
      }

      // ---- push notifications (APNs device registry) ----
      // The iOS app registers its APNs device token here so the background
      // watcher can notify it when a session finishes a turn or needs input.
      if (path === "/api/push/register" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as {
          token?: string;
          env?: string;
          owner?: string | null;
          hiddenDirs?: unknown;
        } | null;
        const token = body?.token?.trim();
        if (!token || !/^[0-9a-fA-F]{8,}$/.test(token)) return err(400, "invalid token");
        const env = body?.env === "production" ? "production" : "sandbox";
        // The device's hidden directories: sessions there send it no alerts.
        // Absent (an older app build) keeps what is stored.
        const hiddenDirs = Array.isArray(body?.hiddenDirs)
          ? body.hiddenDirs.filter((d): d is string => typeof d === "string")
          : undefined;
        const device = await registerDevice({ token, env, owner: body?.owner ?? null, hiddenDirs });
        // A device just arrived — make sure the watcher is running (it self-skips
        // when push isn't configured, so this is a no-op without APNs creds).
        ensurePushWatcher();
        return json({ ok: true, env: device.env, hiddenDirs: device.hiddenDirs?.length ?? 0 });
      }
      if (path === "/api/push/live-activity/start-token" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as {
          token?: string;
          env?: string;
        } | null;
        const token = body?.token?.trim();
        if (!token || !/^[0-9a-fA-F]{8,}$/.test(token)) return err(400, "invalid token");
        const env = body?.env === "production" ? "production" : "sandbox";
        const record = await upsertLiveActivityToken({ token, env, kind: "pushToStart" });
        // Builds that predate the aggregator still register here; pass it on so
        // the one publisher can start a card for them. New builds go straight to
        // the Worker and never call this.
        const agg = aggregatorConfig();
        if (agg) void aggregatorRequest(agg, "POST", "/v1/start-token", { token, env });
        ensurePushWatcher();
        return json({ ok: true, kind: record.kind, env: record.env });
      }
      // The channel the app's fleet card must subscribe to. Handed out rather
      // than registered: this REPLACES update-token registration entirely. A card
      // that subscribes here is addressable forever after, with no background
      // wake and nothing for the phone to report back.
      //
      // A null channel is a normal answer, not an error: broadcast capability is a
      // toggle in Apple's developer portal, so until it is enabled the server has
      // no channel and the app simply does not create a card (the server will
      // push-to-start one instead).
      if (path === "/api/push/live-activity/channel" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as { env?: string } | null;
        const env = body?.env === "production" ? "production" : "sandbox";
        // Slice mode: the channel belongs to the Worker (it is the publisher),
        // and every host must hand out the SAME id or cards created through
        // different hosts would listen on different channels.
        const agg = aggregatorConfig();
        if (agg) {
          const r = await aggregatorRequest(agg, "GET", `/v1/channel?env=${env}`);
          const channelId = (r.data as { channelId?: string | null } | undefined)?.channelId;
          if (r.ok && channelId) return json({ ok: true, env, channelId });
        }
        const cfg = apnsConfigFromEnv();
        if (!cfg) return json({ ok: true, channelId: null, reason: "apns-not-configured" });
        const channelId = await ensureBroadcastChannel(cfg, env);
        return json({ ok: true, env, channelId });
      }
      // The app created a card itself. Token-free — it carries no payload at all,
      // because there is no longer any per-card secret to hand over. The server
      // needs only the FACT, so that it adopts the card instead of push-to-starting
      // a second one beside it.
      //
      // `/update-token` is kept as a deprecated alias so a build still running the
      // old client keeps announcing its cards during rollover; its body (a token)
      // is deliberately ignored and nothing is stored.
      if (
        (path === "/api/push/live-activity/started" ||
          path === "/api/push/live-activity/update-token") &&
        req.method === "POST"
      ) {
        noteFleetActivityStarted();
        const agg = aggregatorConfig();
        if (agg) void aggregatorRequest(agg, "POST", "/v1/started", {});
        ensurePushWatcher();
        return json({ ok: true });
      }
      // Where the app should register its push-to-start token and report card
      // starts/ends. Handed out by a host (the app is already authenticated here
      // through Cloudflare Access) and cached by the app, so after the first fetch
      // the phone needs NO lfg host awake to keep its card alive. `url: null`
      // means this deployment has no aggregator and the app talks to hosts.
      if (path === "/api/push/live-activity/aggregator" && req.method === "GET") {
        const agg = aggregatorConfig();
        return json(agg ? { ok: true, url: agg.url, secret: agg.secret } : { ok: true, url: null });
      }
      // The client ended its fleet card. Only it can know: the app ends the card
      // on ITS active count reaching zero, which need not coincide with the
      // server's. Without this the server keeps sending `update` into a dismissed
      // activity — and a dead Live Activity token still answers 200, so nothing
      // else would ever tell it.
      // See `.claude/diagnosis-live-activity-background-updates.md`.
      if (path === "/api/push/live-activity/ended" && req.method === "POST") {
        await noteFleetActivityEnded();
        const agg = aggregatorConfig();
        if (agg) void aggregatorRequest(agg, "POST", "/v1/ended", {});
        ensurePushWatcher();
        return json({ ok: true });
      }
      if (path === "/api/push/unregister" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as { token?: string } | null;
        const token = body?.token?.trim();
        if (!token) return err(400, "missing token");
        await unregisterDevice(token);
        return json({ ok: true });
      }
      if (path === "/api/push/health" && req.method === "GET") {
        return json({ configured: pushConfigured(), devices: await deviceCount() });
      }

      // Tag a session to a user (or clear with user:null). Keyed server-side by
      // the session's tmux name so the tag survives /clear sessionId rotation.
      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/user$/);
        if (m && req.method === "POST") {
          const body = (await req.json().catch(() => null)) as { user?: string | null } | null;
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          if (!sess) return err(404, "session not found");
          if (!sess.tmuxName) return err(409, "session is not in a tmux pane — cannot tag");
          if (!assignUser(sess.tmuxName, body?.user ?? null))
            return err(400, "unknown user");
          return json({ ok: true });
        }
      }

      // Start a new lfg-managed session: spin up a detached tmux session
      // running `claude` that we own end-to-end. Because we pick the tmux name
      // we know the exact pane, so we can resolve the authoritative sessionId
      // (no pgrep/heuristic guessing) and tear it down cleanly later.
      // Closed/rebooted-away sessions that can be brought back with `claude
      // --resume`. After the box reboots, the live list (pgrep-based) is empty
      // but every transcript survives on disk — this surfaces those so the UI
      // can offer to resume one. Excludes anything currently live.
      {
        const m = path.match(/^\/api\/sessions\/([^/]+)\/transcript-status$/);
        if (m && req.method === "GET") return json(await transcriptStatus(decodeURIComponent(m[1])));
      }

      if (path === "/api/sessions/resumable" && req.method === "GET") {
        const liveIds = new Set(
          (await listSessions()).map((s) => s.sessionId).filter((x): x is string => !!x),
        );
        const limit = Number(url.searchParams.get("limit")) || 30;
        const rawBefore = url.searchParams.get("before");
        const before = rawBefore == null ? null : Number.parseFloat(rawBefore);
        const cursor = before != null && Number.isFinite(before) ? before : null;
        // `q` widens the corpus, not the response: search pages the SAME shape
        // with the SAME cursor, so the client's cross-host reconcile is
        // unchanged and a client that never sends `q` behaves exactly as before.
        // Without it, search could only ever see the pages already loaded.
        const q = (url.searchParams.get("q") ?? "").trim();
        // Repeated `exclude` params carry the client's hidden-dir globs so the
        // filter runs BEFORE pagination. Filtering client-side after paging
        // starves the list: a churny population (gbrain autopilot) can own the
        // whole newest-mtime page, leaving a handful of visible rows out of 100.
        const exclude = url.searchParams.getAll("exclude");
        // Step timings go out as Server-Timing, so a slow page can be read off
        // the live server with `curl -D -` instead of a profiling build.
        const t0 = performance.now();
        const marks: [string, number][] = [];
        const page = q
          ? await searchResumable({ q, limit, before: cursor, exclude })
          : await listResumable({ limit, before: cursor, exclude, marks });
        const origins = await taskOrigins();
        // A closed task edit chat has lost its managed record; the task store still knows it.
        const body = tagEditChats({ ...page, sessions: page.sessions.map((s) => withTaskOrigin(s, origins)) },
                                  await taskStore.editSessionIds());
        marks.push(["total", performance.now() - t0]);
        return json(body, {
          headers: {
            "Content-Type": "application/json",
            "Server-Timing": marks.map(([step, ms]) => `${step};dur=${ms.toFixed(0)}`).join(", "),
          },
        });
      }

      if (path === "/api/sessions/search" && req.method === "GET") {
        const q = (url.searchParams.get("q") ?? "").trim();
        if (!q) return err(400, "q is required");
        if (transcriptSearchSyncing()) return err(503, "session search index is warming; retry shortly");
        const page = await rankedSearchResumable({
          q,
          limit: Number(url.searchParams.get("limit")) || 30,
          cursor: url.searchParams.get("cursor"),
          exclude: url.searchParams.getAll("exclude"),
        });
        return page ? json(tagEditChats(page, await taskStore.editSessionIds())) : err(409, "search cursor expired; restart the query");
      }

      // Resume a closed claude session: relaunch `claude --resume <id>` in the
      // transcript's original cwd as a fresh managed tmux session, preserving the
      // full conversation. Claude continues into a NEW sessionId, which we resolve
      // from the pidfile (like /new) and hand back so the client can deep-link in.
      if (path === "/api/sessions/resume" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as {
          sessionId?: string;
          model?: string;
          user?: string;
          prompt?: string;
          force?: boolean;
        } | null;
        const sessionId = body?.sessionId?.trim();
        if (!sessionId) return err(400, "sessionId required");
        const model = typeof body?.model === "string" ? body.model.trim() : undefined;
        const out = await resumeClosedSession({
          sessionId, model, user: body?.user, prompt: body?.prompt, force: body?.force === true,
        });
        if (!out.ok) return err(out.status, out.error, out.liveOn ? { liveOn: out.liveOn } : undefined);
        if (out.alreadyLive)
          return json({ ok: true, tmuxName: out.tmuxName, cwd: out.cwd, sessionId, alreadyLive: true, agent: out.agent });
        return json({ ok: true, tmuxName: out.tmuxName, cwd: out.cwd, sessionId: out.newId, resumedFrom: sessionId, agent: out.agent });
      }

      // Fork a claude session into a new branch: `claude --resume <id>
      // --fork-session` mints a new sessionId from the source's history, leaving
      // the original transcript untouched. Works on live sessions too (branch off
      // whatever's flushed). Returns the new forked id so the client deep-links in.
      if (path === "/api/sessions/fork" && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as {
          sessionId?: string;
          model?: string;
          user?: string;
        } | null;
        const sessionId = body?.sessionId?.trim();
        if (!sessionId) return err(400, "sessionId required");
        const model = typeof body?.model === "string" ? body.model.trim() : undefined;
        const out = await forkSession({ sessionId, model, user: body?.user });
        if (!out.ok) return err(out.status, out.error, out.liveOn ? { liveOn: out.liveOn } : undefined);
        if (out.newId) {
          try {
            await seedForkSessionTitle(out.newId, sessionId);
          } catch (error) {
            // The branch exists already. Reporting failure here would invite a
            // duplicate fork on retry; discovery can retry the title later.
            console.warn(`[fork] could not name ${out.newId}: ${error}`);
          }
        }
        return json({ ok: true, tmuxName: out.tmuxName, cwd: out.cwd, sessionId: out.newId, forkedFrom: sessionId, agent: out.agent });
      }

      if ((path === "/api/sessions/new" || path === "/api/sessions/handoff") && req.method === "POST") {
        const body = (await req.json().catch(() => null)) as {
          cwd?: string;
          prompt?: string;
          systemPrompt?: unknown;
          user?: string;
          voice?: boolean;
          model?: string;
          effort?: unknown;
          agent?: "claude" | "codex";
          parentSessionId?: unknown;
          sessionId?: string;
          purpose?: unknown;
          taskId?: unknown;
        } | null;
        const isHandoff = path === "/api/sessions/handoff";
        if (isHandoff && body?.agent !== "codex" && body?.agent !== "claude")
          return err(400, "handoff requires a target agent (claude or codex)");
        const agent = body?.agent === "codex" ? "codex" : "claude";
        if (body?.systemPrompt != null && (typeof body.systemPrompt !== "string" || body.systemPrompt.length > 20_000))
          return err(400, "systemPrompt must be a string of at most 20,000 characters");
        const systemPrompt = typeof body?.systemPrompt === "string" ? body.systemPrompt : undefined;
        if (isHandoff && body?.model != null && typeof body.model !== "string")
          return err(400, "model must be a string");
        const model = typeof body?.model === "string" ? body.model.trim() || undefined : undefined;
        const modelError = validateModelForAgent(agent, model);
        if (modelError) return err(400, modelError);
        if (body?.effort != null && typeof body.effort !== "string") return err(400, "effort must be a string");
        const effort = typeof body?.effort === "string" ? body.effort.trim() || undefined : undefined;
        if (effort) {
          const catalog = (await currentModelCatalog()).agents[agent];
          const effortError = validateEffortForAgent(agent, effort, catalogEfforts(catalog, agent, model));
          if (effortError) return err(400, effortError);
        }
        let handoff: Awaited<ReturnType<typeof prepareHandoff>> | undefined;
        if (isHandoff) {
          const sourceId = typeof body?.sessionId === "string" ? body.sessionId.trim() : "";
          if (!sourceId) return err(400, "sessionId required");
          const transcript = await resolveTranscript(sourceId);
          if (!transcript) return err(404, "no transcript found for that session");
          const sourceAgent = transcriptFamily(transcript);
          if (!sourceAgent) return err(400, "handoff requires a Claude Code or Codex source session");
          if (sourceAgent === agent) return err(400, "Use the model switch endpoint for the current tool");
          const liveOn = await foreignFresh(sourceId);
          if (liveOn) return err(409, "Open the session on its active host to carry over the latest transcript", { liveOn });
          try {
            handoff = await prepareHandoff({
              sessionId: sourceId, transcript, sourceAgent, targetAgent: agent,
              cwd: (await cwdForTranscript(transcript)) ?? "",
              outputRoot: join(PATHS.data, "handoffs"),
            });
          } catch (error) {
            return err(400, error instanceof Error ? error.message : "Could not prepare transcript handoff");
          }
        }
        // Model ids land on an argv (and for Claude, in a local slash command),
        // so their shape is validated above. Availability is intentionally
        // provider/catalog-driven instead of pinned to this LFG release.
        // Always spawn in a trusted folder — claude shows a blocking "trust this
        // folder?" dialog for any untrusted cwd, which hangs session startup. The
        // lfg-sessions skill is installed user-level (~/.claude/skills) so the
        // voice/orchestrator agent gets it regardless of cwd.
        // Expand `~` and strip trailing slashes first: this cwd is typed by hand
        // in the client's "Add directory by path…" field, and nothing between
        // that TextField and `statSync` is a shell, so an unexpanded `~/dev/foo`
        // 400s as "directory not found" for a directory that plainly exists.
        const requestedCwd = handoff?.cwd ?? (expandUserPath(body?.cwd ?? "") || SELF_REPO);
        // Accept a scanned repo, the root/inbox fallbacks, or any existing
        // directory (so newly-created dirs work). Pre-trust it so claude's
        // folder-trust dialog doesn't hang startup.
        let cwd = (await listRepos()).find((r) => r.cwd === requestedCwd)?.cwd ?? null;
        if (!cwd) {
          try {
            if (statSync(requestedCwd).isDirectory()) cwd = requestedCwd;
          } catch {}
        }
        // Name the path in the error. The only way to tell "you typo'd" from
        // "that's not a directory" is to see what the server actually looked at.
        if (!cwd) return err(400, `directory not found: ${requestedCwd}`);
        ensureFolderTrusted(cwd);
        const parentSessionId = normalizeParentSessionId(body?.parentSessionId);
        const tmuxName = `lfg-${randomBytes(3).toString("hex")}`;
        // For the voice orchestrator, append a live snapshot of every OTHER
        // session (built before this one spawns, so it's not in the list) so its
        // first spoken reply can be a proactive blockers-first status briefing.
        let prompt = handoff?.prompt ?? body?.prompt;
        if (body?.voice && !isHandoff) {
          const snap = await voiceStatusSnapshot();
          prompt = `${prompt ?? ""}\n\n=== SESSION SNAPSHOT (live, at session start) ===\n${snap}\n=== END SNAPSHOT ===`;
        }
        const spawnStartedAt = Date.now();
        const r =
          agent === "codex"
            ? spawnManagedCodexSession({ name: tmuxName, cwd, prompt, model, effort, systemPrompt })
            : spawnManagedSession({ name: tmuxName, cwd, prompt, model, effort, systemPrompt });
        if (!r.ok) return err(502, r.error || "failed to start session");
        addManaged({
          tmuxName,
          cwd,
          createdAt: Date.now(),
          agent,
          ...(parentSessionId ? { parentSessionId } : {}),
          ...(body?.purpose === "task-edit" ? { purpose: "task-edit" as const,
            ...(typeof body.taskId === "string" && body.taskId.length <= 64 ? { taskId: body.taskId } : {}) } : {}),
        });
        // Tag the new session to whoever created it so it lands in their filter
        // immediately (best-effort: assignUser ignores an unknown email).
        if (body?.user) assignUser(tmuxName, body.user);
        // Resolve the sessionId so the client can deep-link straight into the
        // new session. Claude writes a pidfile; Codex writes its rollout after
        // startup/first prompt, and may first show an update selector that we
        // dismiss automatically.
        let sessionId: string | null = null;
        const bindPolls =
          (agent === "codex" || isHandoff) ? CODEX_CREATE_SESSION_BIND_POLLS : DEFAULT_CREATE_SESSION_BIND_POLLS;
        for (let i = 0; i < bindPolls && !sessionId; i++) {
          await new Promise((res) => setTimeout(res, CREATE_SESSION_BIND_POLL_MS));
          if (agent === "codex") {
            dismissCodexUpdatePrompt(`${tmuxName}:0.0`);
            sessionId =
              (await listSessions()).find((s) => s.tmuxName === tmuxName)?.sessionId ??
              null;
          } else {
            const pid = panePidForSession(tmuxName);
            if (pid) sessionId = sessionIdForPid(pid);
          }
        }
        if (agent === "codex" && !sessionId) {
          const sessions = await listSessions();
          sessionId = sessions.find((s) => s.tmuxName === tmuxName)?.sessionId ?? null;
          if (!sessionId) {
            const claimedIds = new Set(
              sessions
                .filter((s) => s.sessionId)
                .map((s) => s.sessionId as string),
            );
            sessionId =
              pickSingleCodexCreateFallbackCandidate({
                cwd,
                spawnedAt: spawnStartedAt,
                candidates: await codexCreateFallbackCandidates(),
                claimedIds,
              })?.id ?? null;
          }
        }
        if ((agent === "codex" || isHandoff) && !sessionId) {
          // HTTP 200 + sessionId:null leaves iOS with nothing it can open while
          // the blank pane remains managed forever. Creation is atomic from the
          // client's perspective: either bind a real Codex rollout id, or clean
          // up the exact tmux session this request just spawned and fail.
          tmuxKillSession(tmuxName);
          removeManaged(tmuxName);
          return err(504, `${agent === "codex" ? "Codex" : "Claude Code"} started but did not produce a session ID`);
        }
        if (sessionId) {
          const leasePid = panePidForSession(tmuxName);
          if (leasePid) await acquireLease(sessionId, leasePid);
        }
        return json({ ok: true, tmuxName, cwd, sessionId, agent,
          ...(handoff ? { handoffFrom: body?.sessionId, contextPath: handoff.contextPath } : {}),
        });
      }

      {
        // File attach: the client POSTs raw bytes; we persist them and hand back
        // an absolute path. The client then includes that path in the message
        // text — Claude Code reads local file paths (images, PDFs, text, …) as
        // input.
        //
        // Each upload gets its own directory so the file can keep its ORIGINAL
        // name: `MediaRef.filename` on the client is the last path component, so
        // the directory carries the uniqueness and the card reads
        // "Quarterly_Report.pdf" instead of "a1b2c3-…-report.pdf". Both the
        // filename and the content type are client-supplied and re-sanitized
        // here — this is the side that opens the file descriptor.
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/upload$/);
        if (m && req.method === "POST") {
          const ct = req.headers.get("content-type") || "";
          const rawName = decodeFilenameHeader(req.headers.get("x-lfg-filename"));
          const buf = new Uint8Array(await req.arrayBuffer());
          if (!buf.length) return err(400, "empty upload");
          if (buf.length > MAX_UPLOAD_BYTES) {
            return err(413, `upload too large (max ${MAX_UPLOAD_BYTES} bytes)`);
          }
          const name = storedUploadName(rawName, ct);
          const dir = join(
            tmpdir(),
            "lfg-uploads",
            `${m[1]}-${Date.now()}-${randomBytes(3).toString("hex")}`,
          );
          mkdirSync(dir, { recursive: true });
          const fp = join(dir, name);
          await Bun.write(fp, buf);
          return json({ ok: true, path: fp, filename: name });
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/send$/);
        if (m && req.method === "POST") {
          const body = (await req.json().catch(() => null)) as {
            text?: string;
            clientId?: unknown;
          } | null;
          const text = body?.text?.trim();
          if (!text) return err(400, "expected { text }");
          if (
            body?.clientId !== undefined &&
            (typeof body.clientId !== "string" || body.clientId.length > 128)
          ) {
            return err(400, "clientId must be a string <= 128 chars");
          }
          const clientId = typeof body?.clientId === "string" && body.clientId
            ? body.clientId
            : crypto.randomUUID();
          const existing = getMessageByClientId(m[1], clientId);
          if (existing) {
            const { duplicate: _duplicate, ...msgBody } = existing;
            return json({ ok: true, msg: msgBody, clientId: existing.clientId, duplicate: true });
          }
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          // The session's pane is gone — it was reaped while idle (box reboot,
          // host restart, the user closing it) but its transcript survives on
          // disk. Rather than fail the send (the old "session not found" 404
          // that stranded every message to a since-closed session), resume the
          // conversation with this message as the kickoff prompt. Claude
          // continues into a NEW sessionId for Claude, while Codex resume is
          // id-stable and returns the same id. resumeClosedSession branches by
          // transcript family and records the Codex binding before the live
          // scanner can fall back to heuristics.
          if (!sess) {
            const transcript = await resolveTranscript(m[1]);
            if (!transcript) return err(404, "session not found");
            const out = await resumeClosedSession({ sessionId: m[1], prompt: text });
            if (!out.ok) return err(out.status, out.error, out.liveOn ? { liveOn: out.liveOn } : undefined);
            const msg = recordImmediateMessage(m[1], text, clientId);
            const { duplicate: _duplicate, ...msgBody } = msg;
            return json({
              ok: true,
              resumed: true,
              sessionId: out.newId,
              resumedFrom: m[1],
              tmuxName: out.tmuxName,
              cwd: out.cwd,
              agent: out.agent,
              clientId: msg.clientId,
              msg: msgBody,
            });
          }
          if (!sess.tmuxTarget) {
            return err(
              409,
              externalResumeError(sess) ?? "session is not in a tmux pane — cannot send",
            );
          }
          // Enqueue and return immediately; the queue confirms delivery in the
          // background and the client tracks status via the `queue` SSE event.
          const msg = enqueueMessage(m[1], text, { clientId });
          const { duplicate: _duplicate, ...msgBody } = msg;
          return json({
            ok: true,
            msg: msgBody,
            clientId: msg.clientId,
            ...(msg.duplicate ? { duplicate: true } : {}),
          });
        }
      }

      // Change the model of a running session. Managed Claude sessions launch
      // with an explicit --model pin; recent Claude Code builds can accept an
      // injected `/model` command yet keep that pinned model. Relaunch the pane
      // with the requested model so a successful response means it really took.
      // Codex uses its native picker below.
      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/model$/);
        if (m && req.method === "POST") {
          const body = (await req.json().catch(() => null)) as {
            model?: string;
          } | null;
          if (typeof body?.model !== "string") return err(400, "expected { model }");
          let model = body.model.trim();
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          if (!sess) return err(404, "session not found");
          if (sess.agent !== "claude" && sess.agent !== "codex")
            return err(409, "model change requires a Claude Code or Codex session");
          const modelError = validateModelForAgent(sess.agent, model);
          if (modelError) return err(400, modelError);
          if (!sess.tmuxTarget)
            return err(409, "session is not in a tmux pane — cannot change model");
          if (sess.agent === "claude") {
            const switchError = claudeModelSwitchBlocker({
              busy: sess.busy === true,
              queued: listQueue(m[1]).some(message =>
                message.status === "pending" || message.status === "sending" || message.status === "queued"),
              prompting: journal.promptPresent(m[1]),
            });
            if (switchError) return err(409, switchError);
            if (!sess.sessionId || !sess.cwd)
              return err(409, "cannot relaunch: session id or cwd unknown");
            const r = relaunchSessionWithModel({
              tmuxTarget: sess.tmuxTarget,
              cwd: sess.cwd,
              sessionId: sess.sessionId,
              model,
              // Keep an effort chosen for this session (launched with --effort).
              // Without a flag the effort is Claude's per-model default, which
              // should follow the new model rather than be pinned.
              effort: launchFlag(sess.cmd, "--effort") ? sess.effort : null,
              systemPrompt: await taskRunSystemPrompt(taskStore, sess.sessionId),
            });
            if (!r.ok) return err(500, r.error || "relaunch failed");
            await awaitRelaunched(m[1], sess.pid);
            return json({ ok: true, relaunched: true, model });
          }
          if (sess.agent === "codex") {
            if (listQueue(m[1]).some(message => message.status === "pending" || message.status === "sending" || message.status === "queued")) {
              return err(409, "Wait for queued messages to finish before switching models.");
            }
            if (sess.busy) return err(409, "Wait for Codex to finish its current turn before switching models.");
            if (!model) {
              const configured = await configuredCodexModel(sess.cwd ?? undefined);
              if (!configured) return err(503, "Could not read the Codex default. Try again.");
              model = configured;
            }
            const switched = await switchCodexModel(sess.tmuxTarget, model);
            if (!switched.ok) return err(409, switched.error || "Codex model switch failed");
            await noteConfirmedSessionModel(m[1], sess.pid, model);
            return json({ ok: true, model });
          }
        }
      }

      // Change a running session's reasoning effort, for this session only.
      // Claude relaunches the pane with --effort (its `/effort` command saves a
      // global default); Codex drives its native picker and commits with the
      // session-only key. Same idle-only rule as a model switch.
      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/effort$/);
        if (m && req.method === "POST") {
          const body = (await req.json().catch(() => null)) as { effort?: string } | null;
          const effort = typeof body?.effort === "string" ? body.effort.trim() : "";
          if (!effort) return err(400, "expected { effort }");
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          if (!sess) return err(404, "session not found");
          if (sess.agent !== "claude" && sess.agent !== "codex")
            return err(409, "effort change requires a Claude Code or Codex session");
          const catalog = (await currentModelCatalog()).agents[sess.agent];
          const effortError = validateEffortForAgent(sess.agent, effort, catalogEfforts(catalog, sess.agent, sess.model));
          if (effortError) return err(400, effortError);
          if (!sess.tmuxTarget)
            return err(409, "session is not in a tmux pane — cannot change effort");
          const blocker = effortSwitchBlocker(sess.agent, {
            busy: sess.busy === true,
            queued: listQueue(m[1]).some(message =>
              message.status === "pending" || message.status === "sending" || message.status === "queued"),
            prompting: journal.promptPresent(m[1]),
          });
          if (blocker) return err(409, blocker);
          if (sess.agent === "claude") {
            if (sess.effort === effort) return json({ ok: true, effort });
            if (!sess.sessionId || !sess.cwd)
              return err(409, "cannot relaunch: session id or cwd unknown");
            const r = relaunchSessionWithModel({
              tmuxTarget: sess.tmuxTarget,
              cwd: sess.cwd,
              sessionId: sess.sessionId,
              model: await liveClaudeModelId(sess),
              effort,
              systemPrompt: await taskRunSystemPrompt(taskStore, sess.sessionId),
            });
            if (!r.ok) return err(500, r.error || "relaunch failed");
            await awaitRelaunched(m[1], sess.pid);
            return json({ ok: true, relaunched: true, effort });
          }
          const switched = await switchCodexEffort(sess.tmuxTarget, effort);
          if (!switched.ok) return err(409, switched.error || "Codex effort change failed");
          await noteConfirmedSessionEffort(m[1], sess.pid, effort);
          return json({ ok: true, effort });
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/queue$/);
        if (m && req.method === "GET") {
          // Reconcile before snapshotting so the client's poll safety-net (used
          // when its SSE stream stalled) also promotes surfaced messages and
          // retires orphaned-queued ones, rather than echoing a stuck "queued".
          await reconcileQueued(m[1]);
          return json({ id: m[1], queue: listQueue(m[1]) });
        }
        if (m && req.method === "DELETE") {
          return json({ ok: true, cleared: clearResolved(m[1]) });
        }
      }

      // Non-streaming transcript read — lets an orchestrator (e.g. the voice
      // agent via the lfg-sessions skill) inspect what another session is
      // doing without holding an SSE connection.
      {
        const m = path.match(
          /^\/api\/sessions\/([0-9a-fA-F-]{36})\/subagents\/([A-Za-z0-9_-]{1,128})\/messages$/,
        );
        if (m && req.method === "GET") {
          return subagentMessagesResponseForSession(m[1], m[2], url);
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/subagents$/);
        if (m && req.method === "GET") {
          return subagentsResponseForSession(m[1]);
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/messages$/);
        if (m && req.method === "GET") {
          return messagesResponseForSession(m[1], url);
        }
      }

      {
        const m = path.match(
          /^\/api\/sessions\/([0-9a-fA-F-]{36})\/queue\/([0-9a-f]+)\/retry$/,
        );
        if (m && req.method === "POST") {
          const msg = retryMessage(m[1], m[2]);
          if (!msg) return err(404, "queued message not found");
          return json({ ok: true, msg });
        }
      }

      // Native queued inputs remain actionable. Confirm provider retraction
      // before dropping LFG's receipt; reject a lost delivery race.
      // A row the server has never heard of is 404 — also nothing that will
      // run, and the client removes it locally on that status.
      {
        const m = path.match(
          /^\/api\/sessions\/([0-9a-fA-F-]{36})\/queue\/([0-9a-f]+)$/,
        );
        if (m && req.method === "DELETE") {
          if (!getMessage(m[1], m[2])) return err(404, "queued message not found");
          if (!(await retractMessage(m[1], m[2], url.searchParams.get("action") === "edit")))
            return err(409, "the message was delivered, or its removal could not be confirmed; it is still tracked");
          return json({ ok: true });
        }
      }

      // "Send now + interrupt": stop the current turn and run this message next.
      {
        const m = path.match(
          /^\/api\/sessions\/([0-9a-fA-F-]{36})\/queue\/([0-9a-f]+)\/send-now$/,
        );
        if (m && req.method === "POST") {
          if (!(await sendNow(m[1], m[2])))
            return err(409, "message already delivered or in-flight");
          return json({ ok: true });
        }
      }

      // Dispatch a coding agent to debug why a send failed. Only valid for a
      // failed message — it spawns an agent into the lfg repo with the
      // message text, the delivery error, and a live capture of the stuck pane.
      {
        const m = path.match(
          /^\/api\/sessions\/([0-9a-fA-F-]{36})\/queue\/([0-9a-f]+)\/debug$/,
        );
        if (m && req.method === "POST") {
          const msg = getMessage(m[1], m[2]);
          if (!msg) return err(404, "queued message not found");
          if (msg.status !== "failed")
            return err(409, "only a failed message can be debugged");
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          const result = await dispatchSendFixAgent({
            failSessionId: m[1],
            failTarget: sess?.tmuxTarget ?? null,
            failTitle: sess?.title,
            msgId: msg.id,
            msgText: msg.text,
            msgError: msg.error,
            msgAttempts: msg.attempts,
          });
          if (!result.ok) return err(502, result.summary);
          return json({ ok: true, ...(result.data as object) });
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/title$/);
        if (m && req.method === "PUT") {
          const body = (await req.json().catch(() => null)) as {
            title?: string;
          } | null;
          await setSessionTitle(m[1], body?.title ?? "");
          return json({ ok: true });
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/answer$/);
        if (m && req.method === "POST") {
          const body = (await req.json().catch(() => null)) as {
            index?: number;
            // B5: a typed answer, sent through the question's "Type something." option.
            text?: string;
          } | null;
          const text = typeof body?.text === "string" && body.text.trim() ? body.text : null;
          if (typeof body?.index !== "number" && !text)
            return err(400, "missing option index or text");
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          if (!sess) return err(404, "session not found");
          if (!sess.tmuxTarget)
            return err(409, "session is not in a tmux pane — cannot answer");
          const r = text
            ? await answerPromptWithText(sess.tmuxTarget, text)
            : await answerPrompt(sess.tmuxTarget, body!.index!);
          if (!r.ok) return err(502, r.error || "answer failed");
          return json({ ok: true });
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/dismiss$/);
        if (m && req.method === "POST") {
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          if (!sess) return err(404, "session not found");
          if (!sess.tmuxTarget)
            return err(409, "session is not in a tmux pane — cannot dismiss");
          // A phone sign-in prompt is not a selector on the pane: Escape there
          // would interrupt the agent's waiting `browser-sign-in request` call.
          // Guarded here, at the one choke point, so a client that predates the
          // sign-in panel (and still offers Dismiss on any prompt) cannot do it.
          const latest = journal.latestPrompt(m[1]!) as { source?: unknown } | null;
          if (latest?.source === "phone-sign-in")
            return err(409, "this prompt is a phone sign-in request — cancel it from the sign-in sheet");
          // Skip the question without answering: Escape cancels the selector.
          const r = await dismissPrompt(sess.tmuxTarget);
          if (!r.ok) return err(502, r.error || "dismiss failed");
          return json({ ok: true });
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/interrupt$/);
        if (m && req.method === "POST") {
          const sess = (await listSessions()).find((s) => s.sessionId === m[1]);
          // Log the early exits too: interrupts that die on these guards were
          // invisible (the client renders no errors), which made "interrupt
          // does nothing" undiagnosable from the phone.
          if (!sess) {
            void logOp({ op: "interrupt", sessionId: m[1], ok: false, ms: 0, error: "not-found" });
            return err(404, "session not found");
          }
          if (!sess.tmuxTarget) {
            void logOp({
              op: "interrupt",
              sessionId: m[1],
              ok: false,
              ms: 0,
              error: "no-tmux-target",
              pid: sess.pid,
            });
            return err(409, "session is not in a tmux pane — cannot interrupt");
          }
          // A single Escape stops the current turn. This doubles as "steer":
          // any message already sitting in Claude's own queue gets processed as
          // the next turn once the running one is interrupted. We deliberately
          // don't drop pending sends — that would discard the message the user
          // is steering with.
          //
          // Then CONFIRM. `send-keys` exiting 0 only proves the pane existed; a
          // wedged agent swallows the key and the old code reported success
          // anyway. `stopped` is the honest answer, and the client shows it.
          const started = Date.now();
          const baseline = interruptBaseline(sess.transcriptPath, started);
          const r = await interruptAndConfirm(sess.tmuxTarget, {
            escape: tmuxInterrupt,
            capture: capturePaneAsync,
            busy: isBusy,
            wait: (ms) => new Promise((res) => setTimeout(res, ms)),
          });
          void logOp({
            op: "interrupt",
            sessionId: m[1],
            ok: r.stopped === true,
            ms: Date.now() - started,
            target: sess.tmuxTarget,
            pid: sess.pid,
            sent: r.sent,
            stopped: r.stopped,
          });
          // Only a CONFIRMED stop may close the turn. Stopped before the first
          // reply, Claude rewinds and writes no interrupt marker, so without this
          // the session reads "Working" for STALL_MS (`interrupt-marks.ts`). Claude
          // only: codex writes its own `turn_aborted`, and its mid-turn records
          // are not decisive, so a mark could hide a codex turn that kept going.
          if (r.stopped === true && sess.agent === "claude")
            noteConfirmedInterrupt(m[1], baseline);
          if (!r.sent) return err(502, "interrupt failed");
          // 200 either way: the Escape was delivered, and a turn that ignores it
          // is not a server error. `stopped` carries the truth.
          return json({ ok: true, stopped: r.stopped });
        }
      }

      {
        const m = path.match(/^\/api\/sessions\/([0-9a-fA-F-]{36})\/close$/);
        if (m && req.method === "POST") {
          const all = (await listSessions()).filter((s) => s.sessionId === m[1]);
          const sess = all[0];
          if (!sess) return err(404, "session not found");
          // EVERY pane backing this session, not just the first. A transcript
          // resumed into a second pane gives one sessionId two live panes; killing
          // `.find()`'s match left the other running, so the row came straight
          // back and "End session" looked like a no-op.
          const panes = all.filter((s) => s.tmuxTarget || s.tmuxName);
          if (!panes.length)
            return err(409, "session is not in a tmux pane — cannot close");
          const started = Date.now();
          const outcomes = await closeAll(
            panes.map((s) => ({
              pid: s.pid,
              tmuxTarget: s.tmuxTarget,
              tmuxName: s.tmuxName,
              managed: s.managed,
            })),
            { killSession: tmuxKillSession, killPane: tmuxKillPane, ...defaultCloseDeps },
          );
          // Tombstone every pid we tried, killed or not: the process lingers
          // briefly after the SIGHUP and would otherwise flicker back for a poll
          // or two. A survivor resurfaces when the tombstone expires, which is
          // honest — it really is still running.
          for (const o of outcomes) markClosed(o.pid);
          for (const s of panes) {
            if (s.managed && s.tmuxName) {
              removeManaged(s.tmuxName);
              assignUser(s.tmuxName, null); // a managed name is unique + now gone
            }
          }
          clearResolved(m[1]);
          await releaseLease(m[1]);
          const allKilled = outcomes.every((o) => o.killed);
          void logOp({
            op: "close",
            sessionId: m[1],
            ok: allKilled,
            ms: Date.now() - started,
            panes: outcomes.length,
            outcomes,
          });
          // Report the outcome, not the transport. A pane we could not reap must
          // not answer 200 — that is precisely the lie this fix removes.
          if (!allKilled) {
            const alive = outcomes.filter((o) => !o.killed).map((o) => o.pid);
            return err(502, `close failed — still running: pid ${alive.join(", ")}`);
          }
          return json({ ok: true, panes: outcomes.length });
        }
      }

      // How recently a bare CLI session's transcript must have been written for
      // it to count as "running" when there's no pane to scrape. Bigger than the
      // 1s poll interval so brief gaps between streamed lines don't flicker it
      // off; small enough that it clears within a few seconds of a turn ending.
      const BARE_BUSY_WINDOW_MS = 4000;


      return err(404, "not found");
  }

  if (backgroundTasks) startAutoScheduler((l) => console.log(l));
  if (backgroundTasks) scheduledTasks.start();
  // Periodic maintenance over lfg's own state (session retitling today). Runs
  // here rather than as a separate daemon because this process already owns the
  // files those tasks mutate. LFG_AUTOPILOT=0 disables it.
  if (backgroundTasks) startAutopilot((l) => console.log(l));
  // Background push watcher — no-op unless APNs is configured (LFG_APNS_*).
  ensurePushWatcher();
  // Client-independent queue pump: starts recovered/pending deliveries and
  // reconciles native agent queues even when the app is closed.
  if (backgroundTasks) startQueuePump();
  if (backgroundTasks) startTranscriptSearchSync();

  console.log(`lfg web → http://${server.hostname}:${server.port}`);
  console.log(`  agents dir: ${AGENTS_DIR}`);
  return server;
}
