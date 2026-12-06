# Bug 022: an `lfg://new` link opens a blank New Session after LFG was in the background

## Status: FIXED — verified 2026-12-06

## Description

Another app (Noto 2's or dump's **Chat in LFG**) opens
`lfg://new?prompt=@<file> &dir=<absolute path>`. When LFG had been in the background for a
while, New Session opened with an empty composer and the **Inbox** chip. About 6 seconds later
the mention and the right folder appeared. Most people close the screen or start typing before
then, so it read as "the link was ignored". Text typed during the wait was overwritten when the
link landed.

Expected: the composer and folder show at once.

## Steps to Reproduce

1. Simulator with LFG connected to a live host. Leave LFG in the background for more than 25 s
   (past the connection grace in `RootView`'s scene-phase handling).
2. In dump, open an article → More → **Chat in LFG** (or open any `lfg://new?prompt=…&dir=/…`).
3. Screenshot within 3 s: empty composer, chip **Inbox** (`01-before-blank-2.5s-after-tap.jpg`).
4. Wait ~6 s: the mention and chip **items** appear (`02-before-filled-6s-later.jpg`).

With LFG backgrounded only a few seconds, the fill is fast enough that it looks correct. That is
why it first looked like it depended on which screen LFG was left on.

## Root Cause

`NewSessionView`'s `.task` awaited `store.loadCreateMetadata()` and
`store.loadModelCatalog(for:refresh:)` before it called `applyPrefill()`, so a spoken project
name could resolve against the host's repos. Right after the app returns from the background,
its host connections reconnect and those two requests took ~6 s (debug log: `task start`
21:11:17.392 → `applyPrefill` 21:11:23.303). Everything the link set waited for them, including
the composer text and an absolute-path directory, which need nothing from the host.
`applyPrefill` also assigned `draft` at the end, replacing whatever was typed meanwhile.

## Fix

Split the prefill in two (`LFG/NewSessionView.swift`):

- `applyPrefillNow()`, synchronous, runs at the top of `.task` (before any await) and in the
  `onChange(of: prefill?.id)` handler: text, host, agent/model reset, and the directory when the
  hint is a path (`NewSessionDirectoryHint.pathCandidate(for:)`, new in `LFGCore`).
- `finishPrefill(_:)`, after the lists load: a directory given by name or not given (→ Inbox),
  a listed path's display name, and the linked model. It never touches the text.

## Success Criteria

### 1. A path-hint link fills the composer and folder at once, even after a long background
- [x] Verified in unit test
- [x] Verified in simulator

**Unit test:** `NEW` — `LFGCore/Tests/LFGCoreTests/LFGDeepLinkTests.swift` →
`NewSessionDirectoryHintTests.testPathHintResolvesWithoutTheDirectoryList`

**Simulator verification:** LFG on a session detail → dump in front for 45 s → More → Chat in
LFG → screenshot 1 s after the tap. **Observed:** chip **items**, composer
`@6d287fb9-…/content.md` (`03-after-filled-1s-after-tap.jpg`).

### 2. A directory given by name still resolves, and a second link replaces the open draft
- [x] Verified in unit test (`EXISTING` — `testNamesMatchIgnoringCaseSpacesAndPunctuation`,
  `testLinkedDirectoryFallsBackToInbox`)
- [x] Verified in simulator

**Simulator verification:** with New Session open from criterion 1, open
`lfg://new?prompt=second%20link%20&dir=lfg`. **Observed:** chip **lfg**, composer "second link",
model inferred to Opus (`04-second-link-name-hint.jpg`).

### 3. A link without a directory opens on Inbox
- [x] Verified in unit test (`EXISTING` — `testLinkedDirectoryFallsBackToInbox`)
- [x] Verified in simulator

**Simulator verification:** close, open `lfg://new?prompt=no%20directory%20`. **Observed:** chip
**Inbox**, composer "no directory" (`05-no-directory-inbox.jpg`).

### Safety
Send was never tapped; `curl :8766/api/sessions` finds none of the test prompts.

## Tests run

`cd ios/LFGCore && swift test` — 659 XCTest (1 skipped) and 624 Swift Testing tests pass.
App build with `flowdeck run -s LFG` succeeds. The app-target test suites were not run; no app
test covers `NewSessionView`'s prefill.

## Residual risk

- "Text typed during the wait is kept" follows from the code (`finishPrefill` never writes
  `draft`). It was not exercised in the simulator, because typing into LFG's composer there
  talks to the live host.
- A directory given by **name** still waits for the host's list, as before. If the user picks
  another folder during that wait, the link's folder still replaces it.

Evidence: `.codex/evidence/20261206-bug-022-link-prefill/`

## Investigation Log

### Attempt 1

**Hypothesis:** the link is dropped when LFG was left on a session detail screen (two failures
happened that way while testing dump's Chat in LFG; a run from the session list worked).
**Changes:** temporary `DBGLINK` logs at link arrival, cover dismiss, `.task` start and
`applyPrefill`.
**Result:** wrong. With a detail screen underneath, the prefill was applied every time. Holding
LFG in the background for 45 s reproduced the blank screen, and the logs showed a 5.9 s gap
between `.task` start and `applyPrefill`. The earlier failures had a long background before them.

### Attempt 2

**Hypothesis:** the prefill waits on host requests that are slow right after a resume.
**Changes:** the fix above; debug logs removed.
**Result:** fixed. All three criteria pass.
