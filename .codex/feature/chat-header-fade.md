# Chat header fade and sheet close icons

## User story

Chat content must pass beneath the shared Session header and fade smoothly while scrolling. The More sheet must close with an X icon instead of a text label.

## Success criteria

- [x] Long chat content scrolls beneath the header with the same soft fade as Sessions. Matching native scroll recordings pass on iPhone and iPad.
- [x] Chat More displays an icon-only X, which dismisses the sheet. Native taps pass on iPhone and iPad, including returning from Instructions.
- [x] Session fading and its More close control still work. Ordinary Session comparisons pass.
- [x] Chat input and queued strips remain visible and usable after scrolling and keyboard dismissal. Focused native flow passes, including the busy queue strip.

## Cause and implementation

The header and fade were already shared, but chat kept the transcript inside the navigation-safe region. Its fade therefore had no transcript content to obscure beneath the bar. Reuse one modifier that extends the transcript under the top safe area, disables the automatic scroll-edge effect and applies the shared fade. Keep the composer in its existing layout.

This is product UI work using the existing iOS workflow. The change has no new domain logic. A native build and independent visual comparison prove the behavior; a test copying modifier calls would not.

## Verification evidence

- FlowDeck iOS build passes: `chat-header-fade/ios-build.jsonl`.
- FlowDeck macOS build passes using the canonical desktop source list: `chat-header-fade/mac-build.jsonl`.
- Source receipt: `chat-header-fade/source-hashes.json`.
- Independent native audit PASS: `.codex/evidence/chat-header-fade/evidence.md`. Bidirectional recordings show content fading beneath both headers on iPhone and iPad. Icon-only X buttons retain semantic Close labels and dismiss correctly.
- The native input check passed. A simulator keyboard tutorial interrupted later phone cleanup; the hardware keyboard setting was restored and owned resources stopped. This was a simulator overlay, not LFG UI.
- macOS compiled successfully; its native UI was not exercised in this pass. The pre-iOS-26 fallback was compiled but not rendered on an older runtime.

## Scope

Includes the earlier queue-strip and spinner fixes. Release: `.codex/releases/202611051217.md`.
