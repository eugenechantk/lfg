# Chat queued-message strips

Chats must show unresolved sends in the same muted strip above the composer as Sessions. A transcript bubble means the host accepted the message.

## Success criteria

- [x] Offline, busy and failed messages remain in durable queue rows and stay out of the transcript. Core tests and the independent iPhone recording pass.
- [x] Host acceptance or a canonical echo replaces the row with one bubble, retaining the request ID and order. Core integration tests and the iPhone reconnect/restart flow pass.
- [x] iPhone and iPad use the Session strip renderer and anchored menu. Retry uses the existing durable request; existing Session actions remain unchanged. The independent native audit passes.
- [x] Desktop pending messages remain visible outside the transcript. The shared sources compile; Core projection tests and 288 desktop self-tests pass. Native Mac UI was not audited.

## Scope

Client presentation and outbox projection only. Preserve host transport, receipts, identity and FIFO behavior. No commit or deployment requested.

Chat menus expose a safe retry attempt. They do not offer to interrupt the running turn or remove a potentially accepted message.

## Evidence

- Core: `chat-queued-strips/core-tests.txt` — 654 XCTest cases, one skipped, no failures; 621 Swift Testing cases pass.
- Regression coverage: durable restart, busy/rejected sends, lost acknowledgment, canonical reconciliation, pending resources and targeted retry. The initial four tests failed before the fix (`red-tests.txt`).
- Native builds: `chat-queued-strips/ios-build-final.jsonl` and `chat-queued-strips/mac-build.jsonl` pass.
- Desktop: `chat-queued-strips/mac-selftests.txt` — 288 checks pass.
- Source receipt: `chat-queued-strips/source-hashes.json`.
- Independent iPhone and iPad audit: PASS, `.codex/evidence/chat-queued-strips/evidence.md`. Offline, relaunch, reconnect, busy, failed and retry flows pass. Chat and Session rows match at 32 pt high; reconnect creates exactly one bubble.

No commit, deployment or TestFlight release was performed. All native verification used temporary fixture hosts. The saved FlowDeck configuration remained unchanged.
