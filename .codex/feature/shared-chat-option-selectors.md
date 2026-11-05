# Shared Chat and Session selectors

## Scope

Reuse the Session More sheet's model menu and Host row in Chat More. Keep feature-specific save and transfer actions outside the shared rendering.

Durable chats currently support Claude models and retain their existing host. The shared model menu must not advertise Codex handoff. The shared Host row uses the existing fixed-host presentation; Chat keeps its Host details destination. Host migration is a separate backend feature.

## Success criteria

- [x] Both More sheets use one model menu, including provider icon, friendly names, sections, checkmarks, anchor and row geometry. Verify native iPhone/iPad comparison and build.
- [x] Chat offers the owning host's Claude models, Default and any saved custom model, without unsupported provider actions. Verify model-option tests and native catalog selection.
- [x] Chat saves a selected model without changing saved instructions or memory; the shared model editor also works. Verify native fixture receipts and reopening.
- [x] Both sheets use the same Host row. Session retains its transfer menu; Chat shows its actual owner and opens existing host details. Verify native menu comparison and host details.
- [x] Session model, effort and host menus retain their existing behavior. Verify focused Core tests and native menu smoke without production transfers.

## Verification

- Focused Core suite: 13 tests passed, including restricted provider choices and saved custom models.
- Full Core suite: 654 XCTest tests, one skipped, zero failures; 623 Swift Testing tests passed.
- FlowDeck iOS build passed. FlowDeck Mac build passed.
- Independent native iPhone/iPad audit: PASS. Screenshots, recordings and sanitized save receipts are in `.codex/evidence/shared-chat-option-selectors/evidence.md`.
- Both owned apps and UI sessions were stopped. Temporary fixture servers were stopped after the audit. The saved FlowDeck configuration is unchanged.

## Refactor guard

Existing Session handoff and sheet-model tests cover section order, routing and Host row choice. The rendering extraction retains Session callbacks and identifiers. The new restriction tests failed before adding the Core menu options and passed afterward.

Task date formatting is a separate change, verified by its own tests and native audit.

## Decisions

The existing host/model feature already documents the durable-chat transfer limit. This refactor preserves that settled scope. Host migration and provider handoff remain outside this feature. The follow-up release includes this feature and the separately verified task date change.
