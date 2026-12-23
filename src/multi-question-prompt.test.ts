import { test, expect, describe } from "bun:test";
import { mkdtempSync, writeFileSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parsePrompt } from "./tmux.ts";
import { pendingToolPrompt, pendingToolQuestions, questionOnScreen } from "./sessions.ts";

// Real captures (2026-12-15) of one call that asks three questions: Claude Code
// 2.1.336 AskUserQuestion and Codex 0.163.0 request_user_input. Both show one
// question at a time. The tab bar / progress line above it is chrome, and must
// not end up in the question the phone shows.
const pane = (name: string) =>
  readFileSync(join(import.meta.dir, "fixtures", "panes", `${name}.txt`), "utf8");

describe("Claude multi-question selector", () => {
  test("question 1: the tab bar becomes header + step, the dim │ gutter is dropped", () => {
    const p = parsePrompt(pane("claude-multi-question-1"))!;
    expect(p.question).toBe("Which color should the button use for the main call to action on the landing page?");
    expect(p.header).toBe("Color");
    expect(p.step).toEqual({ index: 1, total: 3 });
    expect(p.options.map((o) => o.label)).toEqual(["Red", "Blue", "Type something.", "Chat about this"]);
    expect(p.context).toBe("Here's the three-question test you asked for.");
  });

  test("question 2: the current tab is the first one not yet answered", () => {
    const p = parsePrompt(pane("claude-multi-question-2"))!;
    expect(p.question).toBe("How large should the button be?");
    expect(p.header).toBe("Size");
    expect(p.step).toEqual({ index: 2, total: 3 });
  });

  test("review step: one question → answer paragraph each, not one run-on title", () => {
    const p = parsePrompt(pane("claude-multi-question-review"))!;
    expect(p.question).toBe("Review your answers");
    expect(p.detail).toBe(
      "Which color should the button use for the main call to action on the landing page?\n→ Red\n\n"
        + "How large should the button be?\n→ Large\n\n"
        + "Which corner style?\n→ Round",
    );
    expect(p.header).toBeUndefined();
    expect(p.step).toBeUndefined();
    expect(p.options.map((o) => o.label)).toEqual(["Submit answers", "Cancel"]);
    expect(p.context).toBe("Here's the three-question test you asked for.");
  });

  // The shape from session 6b98d5cc (2026-12-15 23:38): a wrapped question
  // with the gutter on every line reached the phone as "│ Julie's post … = │
  // Tue 10 pm … │ be on for this post…".
  const wrapped = (bar: string, question: string[]) => [
    "⏺ Two things are your call.",
    "",
    "────────────────────────────────────────────────────────────────────────────",
    bar,
    "",
    ...question,
    "",
    "❯ 1. On (Recommended)",
    "     Keep the label.",
    "  2. Off",
    "     Same as the v8 post.",
    "  3. Type something.",
    "────────────────────────────────────────────────────────────────────────────",
    "  4. Chat about this",
    "",
    "Enter to select · Tab/Arrow keys to navigate · Esc to cancel",
  ].join("\n");

  test("a wrapped question loses the gutter on every line", () => {
    const p = parsePrompt(wrapped("←  ☐ AI label  ☐ Caption  ✔ Submit  →", [
      "│ Julie's post goes up Wed 11:00 HKT =",
      "│ Tue 10 pm New York. Should the AI label",
      "│ be on for this post?",
    ]))!;
    expect(p.question).toBe("Julie's post goes up Wed 11:00 HKT = Tue 10 pm New York. Should the AI label be on for this post?");
    expect(p.header).toBe("AI label");
    expect(p.step).toEqual({ index: 1, total: 2 });
    expect(p.context).toBe("Two things are your call.");
  });

  test("a single question's header chip becomes the header, with no step", () => {
    const p = parsePrompt(wrapped("☐ AI label", ["Should the AI label be on?"]))!;
    expect(p.question).toBe("Should the AI label be on?");
    expect(p.header).toBe("AI label");
    expect(p.step).toBeUndefined();
  });

  test("a ☐ line in the transcript far above a selector is not a tab bar", () => {
    const p = parsePrompt([
      "☐ Buy milk",
      "",
      "Some earlier output.",
      "",
      "Pick one?",
      "",
      "❯ 1. Yes",
      "  2. No",
    ].join("\n"))!;
    expect(p.question).toBe("Pick one?");
    expect(p.header).toBeUndefined();
  });
});

describe("Codex request_user_input overlay", () => {
  test("question 1: the progress line becomes the step, not part of the question", () => {
    const p = parsePrompt(pane("codex-multi-question-1"))!;
    expect(p.question).toBe("Which color should the button use for the main call to action on the landing page?");
    expect(p.step).toEqual({ index: 1, total: 3 });
    expect(p.options).toEqual([
      { index: 1, label: "Red", selected: true, description: "Red gives the button a bold, urgent feel." },
      { index: 2, label: "Blue", selected: false, description: "Blue gives the button a calmer feel." },
      { index: 3, label: "None of the above", selected: false, description: "Optionally, add details in notes (tab)" },
    ]);
  });

  test("narrow pane: wrapped descriptions rejoin, the footer stays out", () => {
    const p = parsePrompt(pane("codex-multi-question-3-narrow"))!;
    expect(p.question).toBe("Which corner style?");
    expect(p.step).toEqual({ index: 3, total: 3 });
    expect(p.options.map((o) => [o.label, o.description])).toEqual([
      ["Round", "Rounded corners give the button a softer look."],
      ["Square", "Square corners give the button crisp edges."],
      ["None of the above", "Optionally, add details in notes (tab)"],
    ]);
  });

  test("the model picker keeps its full two-column rows", () => {
    const p = parsePrompt([
      "  Select Model and Effort",
      "",
      "  1. GPT-6.1 Terra          Efficient model",
      "› 2. GPT-6.1-Sol (current)  Previous generation model",
      "",
      "  Press enter to confirm or esc to go back",
    ].join("\n"))!;
    expect(p.options.map((o) => o.label)).toEqual([
      "GPT-6.1 Terra          Efficient model",
      "GPT-6.1-Sol (current)  Previous generation model",
    ]);
    expect(p.step).toBeUndefined();
  });
});

describe("transcript questions: show the one on screen", () => {
  const transcript = () => {
    const dir = mkdtempSync(join(tmpdir(), "lfg-mq-"));
    const path = join(dir, "t.jsonl");
    const q = (header: string, question: string, a: string, b: string) => ({
      header, question, multiSelect: false,
      options: [{ label: a, description: `${a}.` }, { label: b, description: `${b}.` }],
    });
    writeFileSync(path, JSON.stringify({
      type: "assistant",
      message: { content: [{
        type: "tool_use", id: "toolu_1", name: "AskUserQuestion",
        input: { questions: [
          q("Color", "Which color should the button use for the main call to action on the landing page?", "Red", "Blue"),
          q("Size", "How large should the button be?", "Small", "Large"),
          q("Shape", "Which corner style?", "Round", "Square"),
        ] },
      }] },
    }) + "\n");
    return path;
  };

  test("every question is read, each with its step", async () => {
    const qs = (await pendingToolQuestions(transcript()))!;
    expect(qs.map((q) => [q.header, q.step])).toEqual([
      ["Color", { index: 1, total: 3 }],
      ["Size", { index: 2, total: 3 }],
      ["Shape", { index: 3, total: 3 }],
    ]);
    expect((await pendingToolPrompt(transcript()))!.header).toBe("Color");
  });

  test("after question 1 is answered, the pane's question 2 is the one returned", async () => {
    const qs = (await pendingToolQuestions(transcript()))!;
    const screen = parsePrompt(pane("claude-multi-question-2"))!;
    const live = questionOnScreen(qs, { question: screen.question, step: screen.step })!;
    expect(live.header).toBe("Size");
    expect(live.options.map((o) => o.label)).toEqual(["Small", "Large"]);
  });

  test("the tab position decides when the text does not match", async () => {
    const qs = (await pendingToolQuestions(transcript()))!;
    expect(questionOnScreen(qs, { question: "", step: { index: 3, total: 3 } })!.header).toBe("Shape");
  });

  test("the review step defers to the pane", async () => {
    const qs = (await pendingToolQuestions(transcript()))!;
    expect(questionOnScreen(qs, { question: "Review your answers", review: true })).toBeNull();
  });

  test("no readable pane: the first question, as before", async () => {
    const qs = (await pendingToolQuestions(transcript()))!;
    expect(questionOnScreen(qs, null)!.header).toBe("Color");
  });
});
