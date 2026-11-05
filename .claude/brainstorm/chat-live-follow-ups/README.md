# Live follow-ups in durable chats (brainstorm, 2026-11-05)

Goal: send follow-ups to a durable chat at any time. The chat absorbs them while it works, can be interrupted, and never forgets open work. Design page: `index.html` (same folder).

## Probe evidence (Claude Code 2.1.280, `claude -p --input-format stream-json`)

Script: `probe.ts` (`bun probe.ts absorb|interrupt|agent`, Haiku, scratch cwd, `--setting-sources ''`).

- **absorb**: message 2 sent at 6.3 s while `sleep 12` ran. `command_lifecycle queued` at 6.3 s, `started` at 15.8 s (right after the tool_result), one `result` answered both. Transcript: `queue-operation remove reason=absorbed_mid_turn`. The `command_uuid` equals the `uuid` lfg writes on the stdin user line.
- **interrupt**: `{"type":"control_request","request":{"subtype":"interrupt"}}` → `control_response {still_queued: []}`, foreground bash `stopped`, `result error_during_execution`, `command_lifecycle cancelled`. Process stayed alive. The background bash finished at 31 s and Claude started its own turn (`task_notification` → `init` → reply → `result`).
- **agent**: a background `Agent` (`local_agent`) was **killed** by the interrupt (`task_updated status=killed`). The next reply said the agent was "working in the background" — wrong.

## Gaps in lfg today

- `src/chat-sessions.ts:312` — `send()` 409s while working / backgroundWorking / child agent running.
- `ios/LFGCore/Sources/LFGCore/ChatSessions.swift` — the outbox treats 409 as transient and holds the message until idle.
- `src/chat-native.ts:140` — worker allows one pending message.
- `src/chat-native.ts:212` — interrupt = SIGKILL the process group.
- `src/chat-native.ts:129` + `src/chat-transcript.ts` task filter — idle shutdown ignores background shells (`local_bash` is dropped), so a quiet background shell dies after 180 s.

## Proposed phases

1. Live follow-ups: drop the 409 gate (keep it for scheduled jobs), write to stdin with `uuid = requestID`, drive bubble states from `command_lifecycle`, mark absorbed messages, track `background_tasks_changed` for worker lifetime, add a "run long work in the background" rule to the chat prompt.
2. Soft interrupt + work ledger: `control_request interrupt`, a ledger of tasks from events, a host note on the next message listing stopped / killed / still-running work, Interrupt vs Stop everything (canvas design first), warn when background agents would die.
3. Optional: lfg-owned work threads for long work, built on durable chat jobs.
