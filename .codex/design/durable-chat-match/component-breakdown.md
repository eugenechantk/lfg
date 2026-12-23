# Durable chat: design implementation

Reference: https://claude.ai/artifact/F2B1MNbv5oxuscm237M9sD#page-ae9b13da27ae
Board: Chat & Cua Spaces (Oct 21). Reference inspected on 2026-10-24.

The previous implementation supplied durable chat behavior but replaced the reference hierarchy with grouped lists and platform forms. This pass implements the supplied composition.

## Component and state map

| Component | Reference artboard | Native mapping | States |
|---|---|---|---|
| Phone list and dock | cua-list.dc.html | ScrollView, LazyVStack, native glass functional controls | populated, scroll, selected tab, offline host, unread, search |
| Empty list | cua-empty.dc.html | Custom empty state and existing create action | no chats, no configured host |
| Thread | cua-chat.dc.html; cua-stopped.dc.html | Native navigation, ScrollView, MarkdownUI, multiline composer | idle, drafting, working, stop, interrupted, pagination, offline |
| Creation sheet | cua-new.dc.html | Native sheet with custom identity, instruction and memory fields | empty, filled, keyboard, busy, error |
| Chat details | cua-sheet.dc.html | Native sheet, identity, private settings rows and editors | overview, instructions, memory, model, save/conflict |
| iPad | cua-ipad.dc.html | Pane cards with native NavigationStack and list-owned dock | empty/selected sidebar, sheet |
| Mac | cua-mac.dc.html; cua-mac-wide.dc.html | Existing window shell with responsive sidebar and thread | empty/selected, sheet |

## Scope and native adaptations

Only durable text conversations are supported. Omit desktops, Spaces, account connections, shared project files, attachment tools, inline tool output, and approvals. Use real saved instructions and private memory. Claude is the supported provider. Do not present unsupported Codex or desktop controls. Preserve the existing host, session, worker and request-receipt behavior.

Native safe areas, accessibility text scaling, system menus, keyboard, navigation back behavior and sheet presentation may adapt to the platform. Native Liquid Glass maps the reference functional glass capsules; do not simulate system status bars. The title and settings action open the same private details sheet. Stop remains available during an active turn; the backend does not queue additional turns.

## Source and verification

Read rendered DOM and inline authored styles from the canonical Artifact. Keep exact reference exports if the artifact export completes. Verify each screen against its rendered artboard, using isolated fixture hosts and the session-owned simulators. No production host changes, provider calls, release, commit, or push.

HIG: Sheets and Sidebars fetched through apple-hig on 2026-10-24. Use native sheets and navigation stacks inside the reference pane containers. Scope content and dock to their owning pane.

## Final implementation and evidence

The client uses the existing durable-session endpoints. Creation now passes the selected model together with private instructions and memory. Activity sorting and read tracking keep their existing session identity; there is no Space or desktop dependency.

Phone list, thread, creation and details were verified in separate component rounds. An independent phone flow audit passed private context persistence, discarded-draft isolation, model changes, active-turn locks, Send/Stop retention, search, offline caching, empty list, and list-only dock. Its timed screenshot replay records about one frame per second and does not establish animation smoothness.

iPad platform-r3 recheck passed the sidebar, selected row, thread header, transcript insets, composer, and sidebar-only dock. Mac mac-r7 uses an isolated review bundle and fixture host. Final per-platform reports and their build labels are in `evidence/`; the review page states carry-over coverage explicitly.

Focused validation: 7 ChatSessionsTests and 3 chat API tests passed. Current iOS simulator and Mac builds passed. The production host, installed desktop app and release state remain unchanged.

Mac thread activity age uses the durable lastActivityAt value, as in the list. It does not claim elapsed worker uptime. Purpose uses the first saved instruction line; the sidebar and hover help retain host identity.

Final Mac recheck: mac-r7 PASS for header metadata and adjacent header/composer. mac-r6 narrow toolbar, list and sheets passes carry forward. The final comparison page is `review/index.html`; `review/durable-chat-design-review.html` embeds the screenshots for an offline file handoff. The prior canvas now points to this replacement review.
