# Chat working status and assistant capabilities

The chat header already shows Working. Remove the extra Thinking spinner from the conversation while retaining streamed text, tool steps and queue strips.

## Success criteria

- [x] A reply in progress shows Working in the header without a generic Thinking spinner below the transcript. Independent iPhone recording passes.
- [x] The completed reply appears normally, and a follow-up waiting for the busy chat remains in its queue strip. Both replies and the pending follow-up pass in the same native recording.
- [x] Explain the actual durable-chat prompt and tool configuration from source, including chat-owned scheduling and memory tools. Runner, prompt builder and MCP route wiring inspected; six capability tests pass.

## Scope and decisions

Remove only the redundant generic progress row in the shared chat screen. Keep actual thinking content and intermediate tool calls. This static deletion needs a build and native proof, not a new test duplicating the view implementation. No commit or release requested.

## Verification evidence

- iOS FlowDeck build passes: `chat-working-status/ios-build.jsonl`.
- Six backend capability tests pass, with 63 assertions: `chat-working-status/backend-capability-tests.txt`. They cover native tool configuration, durable provider identity, prompt/memory refresh, profile tools and scoped scheduling adapters.
- Independent iPhone audit PASS: `.codex/evidence/chat-working-status/evidence.md`, with the full Working, busy follow-up, and completion recording. This changes no adaptive chrome, so the focused check used one iPhone.
- Shared source hash recorded in `chat-working-status/source-hashes.json`. The previous queue-strip changes remain in the worktree. No commit, deployment or TestFlight release performed.

## Current assistant capabilities

Production wiring in `src/commands/serve.ts` uses `NativeClaudeRunner`, with a chat-specific MCP endpoint. `nativeClaudeArgs` in `src/chat-native.ts` enables the default Claude Code tools and appends the LFG prompt. It retains host configuration instead of replacing the standard coding prompt.

`src/chat-sessions.ts` supplies the durable-assistant instructions, current standing instructions, and rules for saving tasks and profiles. Each user input includes the latest private memory. The provider resumes the saved conversation rather than receiving a fresh copy of the entire transcript each turn.

The worker has the host's shell, file tools, configured MCP servers and skills. The extra `lfg-durable-jobs` MCP server exposes the canonical scheduled-task tools and the chat profile tools. Its server supplies the chat identity and scopes task access to that chat.

- `create_scheduled_task`, `list_scheduled_tasks`, `update_scheduled_task`, `run_scheduled_task`, `cancel_scheduled_task` and `scheduled_task_runs` manage scheduled work.
- `notify` sends fixed reminder text without invoking a model. `chat` runs saved instructions in the owning conversation. Schedules support one time, recurring intervals, finite repeats and cron.
- `get_chat_profile` and `update_chat_profile` read or change the name, model, standing instructions and saved memory. The prompt requires an explicit user request for changes and a saved receipt before confirmation.
- The host owns scheduling and must be running and awake. The prompt forbids substituting provider loops or OS cron for this scheduler. Notifications use the existing registered-device delivery path; transport acceptance does not prove display on a phone.

Source references: `src/chat-sessions.ts`, `src/chat-native.ts`, `src/chat-job-api.ts`, `src/chat-profile-tools.ts`, `src/scheduled-task-tools.ts`, `docs/chat-jobs.md`.
