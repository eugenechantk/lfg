# Chat and Cua Spaces design brief

## Destination
Existing LFG UI Map canvas: https://claude.ai/artifact/F2B1MNbv5oxuscm237M9sD
Add a page named “Chat & Cua Spaces (Oct 21)”. Preserve existing pages and boards. Reuse the current canvas primitives and patterns.

## Goal
Design the Message section for delegating work to agents in isolated Linux desktops. Users can chat with Codex, watch its desktop, or pause the agent and take over from their iPhone. Include macOS and iPad adaptations.

## Required flow
Message → select or create a Space → chat with the agent → watch its desktop → Take control → full-screen desktop → Done returns to watching. Only the agent pauses during takeover; the Space keeps running. Send another chat message to resume agent work. Power controls are separate from agent controls.

## Screens and states
- Message/Spaces list, empty state, creation and startup progress. Host selection uses existing Pro/Air patterns. Codex is the primary agent. Running/ready/working/stopped/offline/needs-input states must be clear without list-row buttons.
- Agent chat: native composer, selected soft-blue user bubbles, grouped expandable tool steps, progress, queued/not-sent messages, and input/sign-in requests using existing Sessions patterns. Examples: read emails, draft a reply for review, use Google services, and work with explicitly shared host files. Show account-connected, sign-in-needed and folder-permission states without implementation jargon. Never imply an email was sent before confirmation.
- Watching mode: a live desktop preview with agent status and Take control. Resolve how chat and desktop stay connected without overcrowding the phone screen.
- Takeover handoff: waiting for the agent to pause, ready, disconnected, reconnecting and agent-resume behavior.
- Full-screen manual control: portrait and both landscape orientations; pinch zoom up to 4×; two-finger local pan; one-finger guest tap and drag; two-finger tap to right-click. Fit resets the viewport. Keep Done and keyboard access easy to reach. Use the screen well and minimize chrome. Include a zoomed/panned state and keyboard-open state in landscape, with Tab/Escape/Enter available. Clearly distinguish viewing from controlling.
- Done exits control and returns to watching; iPhone returns to portrait. Paused/stopped Spaces and failures need clear recovery.
- Desktop: narrow window first, following existing Desktop A2/Sessions layouts; a wide layout can show chat and desktop together. iPad follows existing iPad canvas patterns.

## Design language
Inspect the current shared canvas first. Borrow current S2 Sessions, A2 Tasks, iPad and desktop patterns: typography, spacing, graphite/black surfaces, headers, icon family, status shapes/colors, compose/send/stop behavior, sheets, navigation and tool rows. Reuse the chosen soft-blue bubble (#355C8F, text #F2F2F7) where applicable. Reuse current components rather than inventing a new visual system. Do not edit existing designs or add speculative infrastructure/settings screens.

## Deliverable
Add rendered, linked artboards on that same canvas page, with a short flow explanation, reused-pattern notes and any design decisions. Prioritize a coherent recommended design over many alternatives. This is design work only; do not change app source. Confirm the saved page name and board links when done.
