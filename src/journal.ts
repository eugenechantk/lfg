// Event journal — the durable delivery buffer between the (single, global)
// session pump and any number of /api/events readers.
//
// Before this existed, live delivery was fire-and-forget: every SSE connection
// ran its own transcript-tail + pane-poll loops with private delta maps, so
// events emitted while a client was disconnected simply never existed, a
// reconnect replayed at most 40 messages, and busy/prompt transitions between
// connections were unobservable. The journal gives every event a monotonic
// per-host `seq`; a client that remembers its cursor reconnects with
// `since=<seq>` and receives exactly what it missed.
//
// Design pins (see .claude/brainstorm/multihost-first-rearchitecture.md §6.1):
// - bun:sqlite at ~/.lfg/journal.db (per-machine state — NOT in a synced path).
// - `payload` is stored as the exact JSON string the SSE `data:` line carries
//   ({sid, m} / {sid, busy} / …), so the iOS client's existing LiveEventDecoder
//   consumes journal events unchanged.
// - Transcripts remain the source of truth for messages; the journal is a
//   BOUNDED buffer (RETENTION_MS). A cursor that predates retention (or comes
//   from a different journal lifetime) gets `resync` instead of a partial replay.
// - A host journals only sessions it executes (the pump enumerates local
//   sessions), so two hosts can never double-deliver the same event.

import { Database } from "bun:sqlite";
import { mkdirSync } from "node:fs";
import { dirname } from "node:path";

export type JournalEventType = "msg" | "busy" | "prompt" | "queue" | "browser_frame" | "notification";

export type JournalRow = {
  seq: number;
  ts: number;
  sessionId: string;
  type: string;
  payload: string; // JSON, exactly what the SSE data: line carries
};

export const RETENTION_MS = 14 * 24 * 60 * 60 * 1000;

type Listener = (row: JournalRow) => void;

export class Journal {
  private db: Database;
  private listeners = new Set<Listener>();
  private insertStmt;
  private sinceStmt;
  private headStmt;
  private oldestStmt;
  private getOffsetStmt;
  private setOffsetStmt;
  private latestPromptStmt;

  constructor(db: Database) {
    this.db = db;
    db.exec("PRAGMA journal_mode = WAL;");
    db.exec(`
      CREATE TABLE IF NOT EXISTS events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        ts INTEGER NOT NULL,
        sessionId TEXT NOT NULL,
        type TEXT NOT NULL,
        payload TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts);
      -- latestPrompt's index. Without it the lookup walks the whole table
      -- backwards for any session with no prompt row (every chat session),
      -- once per session per /api/sessions call. On 2026-12-08 that scan was
      -- 30% of the Pro's event loop and pushed replies past the phone's
      -- timeout. rowid (seq) is the implicit last column, so ORDER BY seq
      -- DESC LIMIT 1 is a single index probe.
      CREATE INDEX IF NOT EXISTS idx_events_session_type ON events(sessionId, type);
      CREATE TABLE IF NOT EXISTS pump_state (
        sessionId TEXT PRIMARY KEY,
        offset INTEGER NOT NULL
      );
    `);
    this.insertStmt = db.prepare(
      "INSERT INTO events (ts, sessionId, type, payload) VALUES (?, ?, ?, ?) RETURNING seq",
    );
    this.sinceStmt = db.prepare(
      "SELECT seq, ts, sessionId, type, payload FROM events WHERE seq > ? ORDER BY seq LIMIT ?",
    );
    // Head must be the AUTOINCREMENT counter, not MAX(seq): after a retention
    // prune empties the table, MAX collapses to 0 and every caught-up client
    // would be told to resync. sqlite_sequence persists across deletes.
    this.headStmt = db.prepare(
      "SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name = 'events'), 0) AS head",
    );
    this.oldestStmt = db.prepare("SELECT MIN(seq) AS oldest FROM events");
    this.getOffsetStmt = db.prepare("SELECT offset FROM pump_state WHERE sessionId = ?");
    this.setOffsetStmt = db.prepare(
      "INSERT INTO pump_state (sessionId, offset) VALUES (?, ?) " +
        "ON CONFLICT(sessionId) DO UPDATE SET offset = excluded.offset",
    );
    this.latestPromptStmt = db.prepare(
      "SELECT payload FROM events WHERE sessionId = ? AND type = 'prompt' ORDER BY seq DESC LIMIT 1",
    );
  }

  static open(path: string): Journal {
    mkdirSync(dirname(path), { recursive: true });
    return new Journal(new Database(path));
  }

  /** Append one event; returns its seq and notifies live subscribers. */
  append(sessionId: string, type: JournalEventType, payload: unknown): number {
    const ts = Date.now();
    const payloadStr = JSON.stringify(payload);
    const row = this.insertStmt.get(ts, sessionId, type, payloadStr) as { seq: number };
    const full: JournalRow = { seq: row.seq, ts, sessionId, type, payload: payloadStr };
    for (const l of this.listeners) {
      try {
        l(full);
      } catch {}
    }
    return row.seq;
  }

  /** Events with seq strictly greater than `seq`, oldest first. */
  since(seq: number, limit = 1000): JournalRow[] {
    return this.sinceStmt.all(seq, limit) as JournalRow[];
  }

  head(): number {
    return (this.headStmt.get() as { head: number }).head;
  }

  /**
   * Whether `since` can be served as an incremental replay. Unserviceable when
   * it predates retention (events pruned past it) or exceeds head (a cursor
   * from a previous journal lifetime — e.g. the db was recreated). Both cases
   * → the client must full-resync and reset its cursor to head.
   */
  canServe(since: number): boolean {
    const head = this.head();
    if (since > head) return false;
    if (since === head) return true;
    const oldest = (this.oldestStmt.get() as { oldest: number | null }).oldest;
    // Empty table: consistent only when the cursor is exactly at head (fresh
    // journal → both 0; fully-pruned idle journal → cursor == persisted counter).
    if (oldest == null) return since === head;
    return since >= oldest - 1;
  }

  /** Drop events older than the retention window. Returns rows deleted. */
  prune(now = Date.now()): number {
    const r = this.db
      .prepare("DELETE FROM events WHERE ts < ?")
      .run(now - RETENTION_MS);
    return r.changes;
  }

  /** Live subscription (in-process). Returns unsubscribe. */
  subscribe(fn: Listener): () => void {
    this.listeners.add(fn);
    return () => this.listeners.delete(fn);
  }

  /** TEMPORARY (2026-08-07): leak instrumentation — a count that only ever
   * rises means SSE streams are not unsubscribing on disconnect. */
  listenerCount(): number {
    return this.listeners.size;
  }

  /** Current actionable-prompt state as last stated by the global pump. */
  promptPresent(sessionId: string): boolean {
    return this.latestPrompt(sessionId) != null;
  }

  /**
   * The prompt this session is currently parked at, as last stated by the pump
   * — or null when it isn't parked at one.
   *
   * This is the REST *baseline* for prompt state, and without it the client has
   * none. A prompt reaches clients as a journal `prompt` event, but a client's
   * cursor starts at the journal head, so any client that connects (or is
   * installed, or has its cursor pruned) AFTER the question was asked never
   * sees that event. `/api/sessions` carried no prompt field at all, so there
   * was nothing to recover it from: the session showed as merely "Running",
   * with no panel — and since Claude Code has not flushed the turn to the
   * transcript either, the explanation the user needs is nowhere on screen.
   * That is the "it only appears after the question is answered" report.
   *
   * Free to read: the pump already durably stated it, so this costs one indexed
   * row rather than a `tmux capture-pane` per session per caller.
   */
  latestPrompt(sessionId: string): unknown | null {
    const row = this.latestPromptStmt.get(sessionId) as { payload: string } | null;
    if (!row) return null;
    try {
      const payload = JSON.parse(row.payload) as { prompt?: unknown };
      return payload.prompt ?? null;
    } catch {
      return null;
    }
  }

  // -- pump offsets (persisted so a server restart never re-journals history) --

  getOffset(sessionId: string): number | null {
    const r = this.getOffsetStmt.get(sessionId) as { offset: number } | null;
    return r ? r.offset : null;
  }

  setOffset(sessionId: string, offset: number): void {
    this.setOffsetStmt.run(sessionId, offset);
  }

  close(): void {
    this.db.close();
  }
}

/**
 * Split a serialized prompt into its volatile `context` and everything else, so
 * `promptChanged` can compare the stable half exactly and the scraped half
 * loosely. Returns null for anything that isn't a parseable prompt object — the
 * caller then falls back to comparing the raw signatures.
 */
function promptParts(sig: string): { context: string; rest: string } | null {
  let p: Record<string, unknown>;
  try {
    p = JSON.parse(sig) as Record<string, unknown>;
  } catch {
    return null;
  }
  if (!p || typeof p !== "object" || Array.isArray(p)) return null;
  const { context, ...rest } = p;
  return {
    context: typeof context === "string" ? context : "",
    rest: JSON.stringify(rest),
  };
}

/**
 * Pure delta tracker for the pump's state-shaped events (busy/prompt/queue).
 * The journal must record CHANGES, not samples — a 1 Hz poll of an unchanged
 * pane must journal nothing. First sight of a session in a pump lifetime
 * always emits (a server restart resets in-memory maps; re-stating current
 * busy/prompt/queue once is a handful of idempotent events, and it is what
 * keeps a client from holding a stale busy=true across a server restart).
 */
export class PumpDeltas {
  private lastBusy = new Map<string, string>();
  private lastPrompt = new Map<string, string>();
  private lastQueue = new Map<string, string>();

  /** Returns true when this busy value should be journaled. */
  busyChanged(sid: string, busy: boolean): boolean {
    const sig = busy ? "1" : "0";
    if (this.lastBusy.get(sid) === sig) return false;
    this.lastBusy.set(sid, sig);
    return true;
  }

  /**
   * Returns true when this prompt should be journaled.
   *
   * The signature deliberately EXCLUDES `context`. That field is scraped live
   * from the pane (the assistant prose above the selector) and is not stable
   * across captures: the "⏺ …" preamble line drifts in and out of the scraper's
   * search window as the TUI redraws, so a session parked at ONE unanswered
   * prompt alternated between two payloads differing only in `context` and
   * journaled a prompt event every ~1.7s for as long as it sat there. Every one
   * of those repainted the client's whole transcript (`onChange(of: prompt)` →
   * animated `scrollTo` over a LazyVStack holding the full history), which is
   * what made "Needs input" sessions feel like they never finish loading. See
   * `.claude/diagnosis-needs-input-slow-transcript-20260806.md`.
   *
   * A context-only change is still journaled ONCE when it strictly GROWS (the
   * old context is a substring of the new). The preamble is the only live source
   * of the model's explanation — it isn't in the transcript until the question is
   * answered — so dropping context updates outright would strand the user on
   * whichever half-scraped variant happened to land first. Growth-only converges
   * in a couple of events instead of flapping forever.
   */
  promptChanged(sid: string, prompt: unknown): boolean {
    const sig = prompt ? JSON.stringify(prompt) : "";
    const prev = this.lastPrompt.get(sid);
    if (prev === sig) return false;
    if (prev !== undefined && prev !== "" && sig !== "") {
      const a = promptParts(prev);
      const b = promptParts(sig);
      // Same question and options: only a strictly longer context is worth an event.
      if (a && b && a.rest === b.rest && !(b.context.length > a.context.length &&
          b.context.includes(a.context))) {
        return false;
      }
    }
    this.lastPrompt.set(sid, sig);
    return true;
  }

  queueChanged(sid: string, queue: unknown[]): boolean {
    const sig = JSON.stringify(queue);
    if (this.lastQueue.get(sid) === sig) return false;
    this.lastQueue.set(sid, sig);
    return true;
  }

  /**
   * Last journaled busy value, or null when this session has no baseline yet.
   *
   * Needed to retract honestly on disappearance: `busyChanged(sid, false)`
   * reports a *change* against an absent baseline, so retracting on that alone
   * would fabricate a `busy: false` for a session no client was ever told was
   * busy.
   */
  lastBusyValue(sid: string): boolean | null {
    const sig = this.lastBusy.get(sid);
    return sig === undefined ? null : sig === "1";
  }

  /** True when the last journaled prompt for this session was non-null. */
  hadPrompt(sid: string): boolean {
    const sig = this.lastPrompt.get(sid);
    return sig !== undefined && sig !== "";
  }

  /** Sessions no longer present locally — drop their maps so a session that
   * comes back (transfer round-trip) re-states its baseline. */
  forget(sid: string): void {
    this.lastBusy.delete(sid);
    this.lastPrompt.delete(sid);
    this.lastQueue.delete(sid);
  }
}
