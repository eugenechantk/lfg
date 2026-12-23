#!/usr/bin/env python3
"""Build the `cua-*` artboards for "Chat & Cua Spaces (Oct 21)".

Revision, Oct 21: agents are the navigation and the identity; desktops are a
pooled resource an agent borrows. Run:  python3 build.py
"""

import json
import pathlib

import gen_agents
import gen_chat
import gen_desktops
import gen_control
import gen_platforms

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE / "project"
PAGE = {"id": "cua-spaces", "name": "Chat & Cua Spaces (Oct 21)"}

ALL = {}
for mod in (gen_agents, gen_chat, gen_desktops, gen_control, gen_platforms):
    ALL.update(mod.BOARDS)

ORDER = [
    "cua-list.dc.html", "cua-empty.dc.html", "cua-new.dc.html", "cua-sheet.dc.html",
    "cua-pool.dc.html",
    "cua-chat.dc.html", "cua-tools.dc.html", "cua-signin.dc.html", "cua-confirm.dc.html",
    "cua-parallel.dc.html", "cua-queued.dc.html",
    "cua-alloc.dc.html", "cua-wait.dc.html", "cua-watch.dc.html", "cua-handoff.dc.html",
    "cua-stopped.dc.html",
    "cua-control.dc.html", "cua-control-zoom.dc.html", "cua-control-land.dc.html",
    "cua-control-keyboard.dc.html",
    "cua-mac.dc.html", "cua-mac-wide.dc.html", "cua-ipad.dc.html",
]

# Boards from the Space-first version that now contradict the model.
RETIRED = ["cua-host.dc.html", "cua-starting.dc.html"]
RETIRED_NOTES = ["cuaDecisions"]

NOTES = {
    "cuaTitle": {"x": 0, "y": -300, "kind": "title1", "maxW": 2740, "page": PAGE["id"],
                 "text": "Chat & Cua Spaces (Oct 21): you message agents — they borrow desktops"},
    "cuaTitleChat": {"x": 0, "y": 964, "kind": "title1", "maxW": 2740, "page": PAGE["id"],
                     "text": "The thread, and the cards that live in it"},
    "cuaTitleWatch": {"x": 0, "y": 2228, "kind": "title1", "maxW": 1800, "page": PAGE["id"],
                      "text": "Borrowing a desktop, watching it, taking it"},
    "cuaTitleControl": {"x": 0, "y": 3492, "kind": "title1", "maxW": 2708, "page": PAGE["id"],
                        "text": "Manual control"},
    "cuaTitlePlatforms": {"x": 0, "y": 4756, "kind": "title1", "maxW": 2950, "page": PAGE["id"],
                          "text": "Mac and iPad"},

    "cuaFlow": {"x": 3120, "y": 0, "w": 460, "fill": "blue", "page": PAGE["id"], "text": (
        "The model\n\n"
        "You message AGENTS. Each one has a name, standing instructions, its own memory and one "
        "lasting conversation. That is the navigation and the identity.\n\n"
        "DESKTOPS ARE A POOL. An agent borrows one when it needs a screen and gives it back when "
        "it is done. You never pick one, never create one, and never see one before you have "
        "something to say.\n\n"
        "The flow: Message → an agent → say what you want → results arrive inline. If a step "
        "needs a screen, the agent takes a desktop and says so in one line. The desktop strip "
        "appears above the composer only while the thread is holding one.\n\n"
        "Watch → Take control → full screen → Done. Taking control pauses THAT AGENT and locks "
        "the desktop to you; Done gives it back to the agent and to the pool.\n\n"
        "What the thread keeps: the conversation, the instructions, the memory, the connected "
        "accounts. None of it depends on which desktop it had, or on having one at all."
    )},
    "cuaInline": {"x": 3120, "y": 1080, "w": 460, "fill": "orange", "page": PAGE["id"], "text": (
        "Sign-ins and drafts are MESSAGES\n\n"
        "They sit in the transcript. They scroll. They never cover the conversation, never pin "
        "themselves over it, and never freeze the composer — you can tell the agent something "
        "else while one is open.\n\n"
        "Only the step that needs you waits. Everything independent keeps running, and the board "
        "cua-parallel exists to prove it: the sign-in is parked at 4 minutes while the same agent "
        "files 38 receipts underneath it.\n\n"
        "Four states on both cards: WAITING (amber edge, live button), ANSWERED (blue edge, "
        "handing over), COMPLETED (plain edge, green mark, timestamp), EXPIRED (grey, says what "
        "did NOT happen and offers to ask again).\n\n"
        "Credentials never touch the conversation. The card opens Apple’s secure login on tap; "
        "the agent receives a signed-in session, not what you typed. The card says so.\n\n"
        "Nothing sends without approval. The draft card shows the real recipient and body, the "
        "footnote reads “Nothing goes out until you tap Send it”, and the completed state "
        "timestamps what was actually sent."
    )},
    "cuaAlloc": {"x": 3120, "y": 2340, "w": 460, "fill": "green", "page": PAGE["id"], "text": (
        "Getting a desktop (cua-alloc, cua-wait)\n\n"
        "NO CONFIRMATION. There is no Create Space step, no modal and no \u201care you sure\u201d. The agent "
        "needs a screen, so it reuses a free compatible desktop or starts one after the capacity and "
        "4 GiB checks, and the thread narrates it. Creating a desktop is authorised by using the "
        "product; it does NOT authorise sending email or any other account action \u2014 those still "
        "get their own inline approval card.\n\n"
        "Chat never allocates one. Opening a thread never allocates one.\n\n"
        "FOUR VISIBLE STATES, all inline in the thread that asked:\n"
        "\u2022 Finding a desktop for Scout\u2026\n"
        "\u2022 Starting a desktop for Scout\u2026\n"
        "\u2022 Connecting to the desktop\u2026\n"
        "\u2022 Ready \u2014 the card goes, the live strip arrives with Watch.\n\n"
        "The card is an INDETERMINATE spinner plus plain language and the REAL elapsed time. No "
        "percentage, no progress bar, no predicted finish. The 12s and 19s on these boards are sample "
        "elapsed times, not a benchmark \u2014 a boot takes as long as it takes.\n\n"
        "NOT IN THE BOOT UI: memory figures, reservations, VM or container internals. Capacity is only "
        "explained where it costs you time \u2014 the wait state on cua-wait, which shows the sum behind "
        "the 4 GB floor. A reused desktop shows no card at all, just one quiet line.\n\n"
        "NO FAKE THUMBNAIL. The strip does not exist while booting; there is no dimmed or shimmering "
        "picture of a desktop that is not up. Watch and Take control appear only once the stream is "
        "actually there.\n\n"
        "THE COMPOSER STAYS LIVE, no full-screen loader, nothing disabled. Other threads keep working. "
        "The pending request belongs to the thread that asked: leaving and coming back shows the same "
        "request and its current elapsed time, and never starts a second one (board state "
        "\u2018returned\u2019).\n\n"
        "CANCEL while starting. RETRY on failure. A failed start says what happened in plain words and "
        "frees whatever it was holding.\n\n"
        "EXCLUSIVITY is unchanged: one desktop, one controller. A desktop with a human controller or "
        "parked on a sign-in is never taken from the agent holding it. CLI and file work needs no "
        "desktop, so an agent like Patch never queues."
    )},
    "cuaScope": {"x": 3120, "y": 3480, "w": 460, "fill": "purple", "page": PAGE["id"], "text": (
        "What is shared and what is not\n\n"
        "SHARED between your agents: the project files. The thread sheet says “Read and write · "
        "4 agents use these”, and the chat says when another agent is editing them too.\n\n"
        "PRIVATE to one agent: its instructions, its memory, and its connected accounts. The "
        "sheet splits these under two headings — “Only this agent” and “Shared with your "
        "agents” — so a connected Google account never reads as available to everyone.\n\n"
        "A new agent starts with no accounts and asks in the chat when it needs one.\n\n"
        "IMPLEMENTATION NOTE, not product copy: shared files with several writers want isolated "
        "git worktrees per agent, with the conflict surfaced in the thread as plain language. "
        "The word worktree appears nowhere in the UI."
    )},

    "cuaGestures": {"x": 3120, "y": 4560, "w": 460, "fill": "teal", "page": PAGE["id"], "text": (
        "Manual control: the gesture map\n\n"
        "\u2022 One finger, tap or drag \u2014 the guest cursor. Tap, drag, select.\n"
        "\u2022 Two-finger tap \u2014 right-click.\n"
        "\u2022 Two fingers, drag \u2014 pan the local viewport. Never reaches the desktop.\n"
        "\u2022 Pinch \u2014 zoom, 1\u00d7 to 4\u00d7. The factor shows beside Fit once past 1\u00d7.\n"
        "\u2022 Fit \u2014 back to the whole desktop, centred, at 1\u00d7.\n\n"
        "One finger is the guest and two fingers are your local view: that split is the whole "
        "model, and the hint strip states it in four pairs rather than an onboarding sheet. "
        "It fades a few seconds in; the boards draw it so the mapping is reviewable.\n\n"
        "Chrome stays at Done, Fit and Keyboard. Portrait fits to width (390\u00d7244) and says to "
        "turn the phone; landscape fits to height (624\u00d7390). Landscape-right is landscape-left "
        "mirrored \u2014 the chrome insets on whichever side the sensor housing is.\n\n"
        "The keyboard row carries what a Linux desktop needs and iOS will not send: "
        "esc, tab, ctrl, alt, arrows, return.\n\n"
        "The chips name the resource and the agent: \u201cYou have Desktop 2\u201d next to \u201cMail paused\u201d, "
        "so it is never ambiguous whose work you interrupted."
    )},
    "cuaCua": {"x": 3120, "y": 7900, "w": 460, "fill": "gray", "page": PAGE["id"], "text": (
        "What Cua gives us, and what LFG has to build\n\n"
        "Checked against the current Cua docs on 2026-10-21.\n\n"
        "A HOST-SIDE AGENT CAN CHAT BEFORE ANY SPACE EXISTS. \u201cConnect your agent\u201d adds the cua "
        "MCP server and skills to an agent you already run, giving it create_space, list_spaces, "
        "space_bash, send_file, teleport_browser_session and so on. It answers before a Space is "
        "created. This is what makes the no-desktop-until-needed thread in these boards honest.\n\n"
        "agent_start DOES REQUIRE A SPACE. Its `space` parameter is required: it launches a coding-agent "
        "CLI INSIDE a named Space, with its own event stream (agent_events), follow-ups (agent_message) "
        "and status. Our current prototype uses that mode, so a run in that mode needs a Space. These "
        "boards do NOT promise agent_start can run without one, and opening a stream does not create a "
        "desktop.\n\n"
        "PERSISTENT AGENTS have a Space and a durable home in Cua Volume, with only selected memory "
        "files persisted. Nothing documents a live agent process migrating freely between Spaces.\n\n"
        "SO THE MODEL IN THESE BOARDS ASSUMES LFG hosts the agent runtime itself and reaches Cua "
        "through tools. The things that make the pool work \u2014 shared-pool scheduling, fair leases, "
        "the 4 GiB admission guard, the reservation lock \u2014 are LFG features to implement. They are "
        "not Cua behaviour we already get.\n\n"
        "CHAT IS NOT FREE. A thread with no desktop still runs an agent process somewhere. \u201cNo "
        "desktop needed\u201d in the status line means no Space is allocated \u2014 not zero compute."
    )},
    "cuaOrder": {"x": 3120, "y": 6700, "w": 460, "fill": "red", "page": PAGE["id"], "text": (
        "One list, newest first\n\n"
        "Threads are NEVER grouped by status \u2014 no Needs you, Working, Unread or Idle sections, "
        "on phone, Mac or iPad. One continuous list.\n\n"
        "ORDER is most-recent activity first, and only that. Status never reorders the list, so a "
        "thread does not jump under your thumb the moment an agent starts or finishes. The row you "
        "were about to tap is still where you saw it.\n\n"
        "THE DOT IS ENOUGH. Each monogram carries its state as a corner badge \u2014 amber needs "
        "you, green working, blue idle, purple unread, hollow amber for an offline host \u2014 and "
        "the row\u2019s second line says it in words. A section header would repeat what the row "
        "already says, and cost a scroll.\n\n"
        "UNREAD keeps its marker and loses its section: the name stays bold and the dot stays "
        "purple. Mark all read moves from the old group header into the list\u2019s "
        "\u2022\u2022\u2022 menu.\n\n"
        "The needs-you count survives where it does not reorder anything \u2014 the Message tab "
        "badge on phone and on Mac.\n\n"
        "The Mac host strip\u2019s control now reads \u201cMost recent\u201d, not \u201cBy "
        "status\u201d. Desktops on cua-pool are still grouped by host: that is a resource list, "
        "not a conversation list."
    )},
    "cuaReused": {"x": 3120, "y": 5560, "w": 460, "fill": "gray", "page": PAGE["id"], "text": (
        "Reused, not reinvented\n\n"
        "• Three-line row, hairline, no buttons in rows, swipe only: s2-list.\n"
        "• Host dots and the glass Search/••• capsule; the floating dock with Message as a "
        "third tab: s2-list.\n"
        "• Offline = hollow amber ring, row at 50%: dA2-sessions.\n"
        "• Top bar, centred title and status line, glass back and tools: s2-view.\n"
        "• User bubble #355C8F on #F2F2F7: bub-soft.\n"
        "• Composer, model chip, Stop that becomes Send on typing: s2-view.\n"
        "• Queued / not-sent soft strip with its row menu: s2-queued.\n"
        "• Tool steps grouped, expanded inline over a 1.5pt rule: s2-view.\n"
        "• Sheet scaffold, drag indicator, 34pt corners, Close leading: NewSessionSheets.\n"
        "• Mac titlebar, tab strip, host strip, time column: dA2-sessions.\n"
        "• iPad 320pt sidebar card and the #182B3E selected row: ip-session.\n\n"
        "TWO CHANGES FROM s2-list, both deliberate:\n"
        "1. The 20pt status-dot gutter becomes a 38pt monogram with that dot as a corner badge. "
        "A messaging list is read by who is talking first; the dot keeps the state. Monogram "
        "tints are desaturated so the status dot stays the loudest thing.\n"
        "2. NO STATUS SECTIONS \u2014 see the ordering note.\n\n"
        "HIG: sign-in is delayed until the step actually needs it, is explained in place, names "
        "the method (“Sign in on iPhone”), and never blocks the rest of the app — "
        "Managing accounts. Dark only, like every S2 and iPad board here."
    )},
}


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for stale in RETIRED:
        f = OUT / stale
        if f.exists():
            f.unlink()
    entries = {}
    for name in ORDER:
        build, x, y, w, h, title = ALL[name]
        (OUT / name).write_text(build(), encoding="utf-8")
        entries[name] = {"x": x, "y": y, "w": w, "h": h, "title": title,
                         "page": PAGE["id"], "is_interactive": True}
    assert len(entries) == len(ALL), (len(entries), len(ALL))
    (HERE / "canvas-entries.json").write_text(json.dumps({
        "canvas": "https://claude.ai/artifact/F2B1MNbv5oxuscm237M9sD",
        "page": PAGE,
        "order": ORDER,
        "retired": RETIRED,
        "retiredNotes": RETIRED_NOTES,
        "boards": entries,
        "notes": NOTES,
    }, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"wrote {len(entries)} boards, retired {len(RETIRED)}")


if __name__ == "__main__":
    main()
