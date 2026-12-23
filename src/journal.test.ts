import { describe, expect, test, beforeEach, afterEach } from "bun:test";
import { Journal, PumpDeltas, RETENTION_MS } from "./journal.ts";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

let dir: string;
let j: Journal;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "lfg-journal-"));
  j = Journal.open(join(dir, "journal.db"));
});

afterEach(() => {
  j.close();
  rmSync(dir, { recursive: true, force: true });
});

describe("journal core", () => {
  test("append returns monotonically increasing seqs and head tracks them", () => {
    expect(j.head()).toBe(0);
    const a = j.append("s1", "busy", { sid: "s1", busy: true });
    const b = j.append("s1", "msg", { sid: "s1", m: { id: "m1" } });
    expect(b).toBeGreaterThan(a);
    expect(j.head()).toBe(b);
  });

  test("since replays strictly-after, oldest first, with payload intact", () => {
    j.append("s1", "busy", { sid: "s1", busy: true });
    const b = j.append("s1", "msg", { sid: "s1", m: { id: "m1", text: "hi" } });
    const c = j.append("s2", "queue", { sid: "s2", queue: [] });
    const rows = j.since(b - 1);
    expect(rows.map((r) => r.seq)).toEqual([b, c]);
    expect(JSON.parse(rows[0].payload).m.text).toBe("hi");
    expect(j.since(c)).toEqual([]);
  });

  test("since respects limit", () => {
    for (let i = 0; i < 10; i++) j.append("s1", "busy", { sid: "s1", busy: i % 2 === 0 });
    expect(j.since(0, 3).length).toBe(3);
  });

  test("subscribe delivers appended rows live; unsubscribe stops delivery", () => {
    const got: number[] = [];
    const unsub = j.subscribe((r) => got.push(r.seq));
    const a = j.append("s1", "busy", { sid: "s1", busy: true });
    unsub();
    j.append("s1", "busy", { sid: "s1", busy: false });
    expect(got).toEqual([a]);
  });

  test("a throwing subscriber does not break append or other subscribers", () => {
    const got: number[] = [];
    j.subscribe(() => {
      throw new Error("bad listener");
    });
    j.subscribe((r) => got.push(r.seq));
    const a = j.append("s1", "busy", { sid: "s1", busy: true });
    expect(got).toEqual([a]);
  });

  test("latest prompt presence follows set, update, and clear events", () => {
    expect(j.promptPresent("s1")).toBe(false);
    j.append("s1", "prompt", {
      sid: "s1",
      prompt: { question: "Approve the plan?", options: [] },
    });
    expect(j.promptPresent("s1")).toBe(true);
    j.append("s1", "busy", { sid: "s1", busy: false });
    expect(j.promptPresent("s1")).toBe(true);
    j.append("s1", "prompt", {
      sid: "s1",
      prompt: { question: "Choose a target", options: [{ index: 1, label: "Mac" }] },
    });
    expect(j.promptPresent("s1")).toBe(true);
    j.append("s1", "prompt", { sid: "s1", prompt: null });
    expect(j.promptPresent("s1")).toBe(false);
  });

  test("latest prompt lookup is an index probe, not a table scan", () => {
    // A session with no prompt row (every chat session) used to walk the whole
    // events table backwards, once per session per /api/sessions call.
    const db = (j as unknown as { db: import("bun:sqlite").Database }).db;
    const plan = db
      .query("EXPLAIN QUERY PLAN SELECT payload FROM events WHERE sessionId = ? AND type = 'prompt' ORDER BY seq DESC LIMIT 1")
      .all("chat-x") as Array<{ detail: string }>;
    const details = plan.map((row) => row.detail).join(" | ");
    expect(details).toContain("USING INDEX idx_events_session_type");
    expect(details).not.toContain("SCAN events");
  });

  test("latest prompt picks the newest prompt row among many sessions", () => {
    for (let i = 0; i < 50; i++) j.append(`s${i % 5}`, "msg", { sid: `s${i % 5}`, m: { id: `m${i}` } });
    j.append("s2", "prompt", { sid: "s2", prompt: { question: "first?", options: [] } });
    j.append("s3", "prompt", { sid: "s3", prompt: { question: "other", options: [] } });
    j.append("s2", "prompt", { sid: "s2", prompt: { question: "second?", options: [] } });
    expect(j.latestPrompt("s2")).toEqual({ question: "second?", options: [] });
    expect(j.latestPrompt("chat-none")).toBeNull();
  });
});

describe("canServe (resync boundaries)", () => {
  test("empty journal: only cursor 0 is serviceable", () => {
    expect(j.canServe(0)).toBe(true);
    expect(j.canServe(5)).toBe(false); // cursor from a previous journal lifetime
  });

  test("cursor within retained range is serviceable, including exactly head", () => {
    const a = j.append("s1", "busy", { sid: "s1", busy: true });
    const b = j.append("s1", "busy", { sid: "s1", busy: false });
    expect(j.canServe(0)).toBe(true); // full replay from before the oldest
    expect(j.canServe(a)).toBe(true);
    expect(j.canServe(b)).toBe(true); // caught up
  });

  test("cursor beyond head is unserviceable (journal was recreated)", () => {
    j.append("s1", "busy", { sid: "s1", busy: true });
    expect(j.canServe(999)).toBe(false);
  });

  test("cursor predating retention is unserviceable after pruning", () => {
    // Two old events, then one fresh; prune drops the old ones.
    const now = Date.now();
    j.append("s1", "busy", { sid: "s1", busy: true });
    j.append("s1", "busy", { sid: "s1", busy: false });
    const keep = j.append("s1", "msg", { sid: "s1", m: { id: "m" } });
    // Age the first two out by pruning "in the future" relative to them only:
    // simulate by pruning with now + RETENTION_MS - 1ms → nothing dropped yet…
    expect(j.prune(now + RETENTION_MS - 60_000)).toBe(0);
    // …then a prune where the first two fall outside the window. All three
    // share ~the same ts here, so instead verify the boundary logic directly
    // by deleting via prune at a time where all are stale:
    expect(j.prune(now + RETENTION_MS + 60_000)).toBe(3);
    expect(j.canServe(keep - 1)).toBe(false); // pruned past it
    expect(j.canServe(keep)).toBe(true); // exactly head, empty-but-consistent
  });
});

describe("pump offsets", () => {
  test("round-trips and upserts", () => {
    expect(j.getOffset("s1")).toBeNull();
    j.setOffset("s1", 100);
    expect(j.getOffset("s1")).toBe(100);
    j.setOffset("s1", 250);
    expect(j.getOffset("s1")).toBe(250);
  });
});

describe("PumpDeltas", () => {
  test("first sight always emits; unchanged values do not", () => {
    const d = new PumpDeltas();
    expect(d.busyChanged("s1", false)).toBe(true); // baseline stated even for idle
    expect(d.busyChanged("s1", false)).toBe(false);
    expect(d.busyChanged("s1", true)).toBe(true);
    expect(d.busyChanged("s1", true)).toBe(false);
  });

  test("prompt compares structurally; null and absent are the same state only after first sight", () => {
    const d = new PumpDeltas();
    expect(d.promptChanged("s1", null)).toBe(true); // baseline: no prompt
    expect(d.promptChanged("s1", null)).toBe(false);
    expect(d.promptChanged("s1", { question: "q", options: [] })).toBe(true);
    expect(d.promptChanged("s1", { question: "q", options: [] })).toBe(false);
    expect(d.promptChanged("s1", null)).toBe(true); // prompt cleared
  });

  test("a flapping pane-scraped context does not re-emit the same prompt", () => {
    const d = new PumpDeltas();
    const q = { question: "Do you want to proceed?", options: [{ index: 1, label: "Yes" }] };
    const short = { ...q, context: "Running 1 shell command… ⎿  $ touch /tmp/probe" };
    const long = { ...q, context: "I'll run that command.\n\nRunning 1 shell command… ⎿  $ touch /tmp/probe" };
    expect(d.promptChanged("s1", short)).toBe(true); // first sight
    // Context GREW — worth one event: the preamble is only live in the pane.
    expect(d.promptChanged("s1", long)).toBe(true);
    // ...and now the scrape flaps back and forth forever. Silence, both ways.
    expect(d.promptChanged("s1", short)).toBe(false);
    expect(d.promptChanged("s1", long)).toBe(false);
    expect(d.promptChanged("s1", short)).toBe(false);
    // A real change still gets through.
    expect(d.promptChanged("s1", { ...long, question: "Approve the plan?" })).toBe(true);
    expect(d.promptChanged("s1", null)).toBe(true);
  });

  test("a selection change is a real change even though context is unchanged", () => {
    const d = new PumpDeltas();
    const ctx = "⏺ picking one";
    d.promptChanged("s1", {
      question: "q",
      options: [{ index: 1, selected: true }, { index: 2, selected: false }],
      context: ctx,
    });
    expect(
      d.promptChanged("s1", {
        question: "q",
        options: [{ index: 1, selected: false }, { index: 2, selected: true }],
        context: ctx,
      }),
    ).toBe(true);
  });

  test("suppressed context does not become the baseline (no phantom growth event)", () => {
    const d = new PumpDeltas();
    const q = { question: "q", options: [] };
    expect(d.promptChanged("s1", { ...q, context: "aaa" })).toBe(true);
    expect(d.promptChanged("s1", { ...q, context: "bb" })).toBe(false); // shrank: ignored
    // "bb" was never journaled, so "aaa" — what the client already has — is still
    // the baseline and must not re-emit.
    expect(d.promptChanged("s1", { ...q, context: "aaa" })).toBe(false);
  });

  test("queue compares by content", () => {
    const d = new PumpDeltas();
    expect(d.queueChanged("s1", [])).toBe(true); // baseline
    expect(d.queueChanged("s1", [])).toBe(false);
    expect(d.queueChanged("s1", [{ id: "q1", status: "pending" }])).toBe(true);
    expect(d.queueChanged("s1", [{ id: "q1", status: "delivered" }])).toBe(true);
  });

  test("forget clears baselines so a returning session re-states them", () => {
    const d = new PumpDeltas();
    d.busyChanged("s1", true);
    d.forget("s1");
    expect(d.busyChanged("s1", true)).toBe(true);
  });
});
