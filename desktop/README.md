# lfg desktop

A minimal macOS app that lists every Claude Code / Codex session across all
configured `lfg serve` hosts and reopens any of them in iTerm2 with one click.

## What a click does

| Session | Action |
| --- | --- |
| On this Mac, has a tmux pane | Focus its attached iTerm2 pane, or open a new window attached to that tmux session |
| On another host with a tmux pane | Focus its attached local iTerm2 pane, or open a window through the host profile's SSH or Mosh transport |
| Closed Claude or Codex session | New iTerm2 window with a fresh local tmux session running the agent's native resume command in the session's cwd |
| Running without a tmux pane | Not openable; resuming would duplicate an already-running session |

Cross-host resume works when the agent's transcript directory
(`~/.claude/projects` or `~/.codex/sessions`) is synced between machines, so
the remote session's history is already on disk locally. Opened iTerm2 windows
are stretched to the full visible height of the display they open on.

## UI

- **Message conversations** render complete Markdown in one persistent WebKit
  document. Replies support headings, rules, highlighted code with Copy buttons,
  tables, quotes, nested lists, and task lists. Click or Command-click web and
  file links to open them. Text stays selectable while other replies stream.
  Code and wide tables scroll horizontally inside their blocks. Command-Enter
  sends from the native composer. Markdown libraries ship inside the app, so
  rendering works offline.
  Image references appear as full-width file cards matching the iOS clients:
  a file-type icon, filename, and chevron. The transcript loads no attachment images.
  A click fetches a private copy from the conversation's host and opens the file
  in its default Mac app.
- **Session notifications** — while LFG runs, every configured host can alert
  when an agent finishes or needs input. Alerts use the phone's transition
  rules and ten-second duplicate suppression. Existing sessions do not alert
  at startup. The menu-bar app keeps listening with its windows closed.
  Click an alert to focus the attached iTerm pane or open a new window.
  Closed sessions reopen on their source host; moved sessions follow their live host.
  Settings shows notification permission and opens the macOS notification controls.
  Remote attachments created by LFG carry the iTerm session identity through
  SSH and Mosh. Existing interactive Mosh bridges are matched by their live
  host and server port. Older direct attachments are matched by exact host and command
  when unambiguous; an unidentifiable attachment opens a fresh window.
- **Fork session** — right-click a Claude Code or Codex conversation and
  choose this action to branch its saved history into a new LFG-managed tmux
  session on the source host. The new session opens in a separate iTerm2 window;
  the original conversation stays available. Works for live and closed rows
  with a session ID. Requires a host with `/api/sessions/fork` support.
  A "Forking session" sheet stays up until the window opens and shows the
  error there if the fork fails; **Hide** dismisses it while the fork runs on.
- **Switch tools** — right-click a Claude Code or Codex session and choose
  **Switch to Codex** or **Switch to Claude Code**. The source host saves a
  transcript snapshot, starts the other CLI in the same directory using its
  configured default model, and opens its terminal. The destination reads the
  saved history and continues the unfinished work. The original stays intact.
  Only persisted output is included. Requires a host with
  `/api/sessions/handoff` support.
- **Menu-bar quick access** — the status item opens a compact window with
  de-duplicated Needs Input, Running, and Recent sections. Needs Input comes
  from the server's live prompt state (not the separate Paused/error state).
  Rows use the same iTerm2 attach/resume path as the main window, and Open All
  Sessions reveals the single main app window. The panel shows up to four
  actionable/running rows and five recent rows, with full counts in each header;
  its search field filters every section using the same matching rules as the
  main window.
  Its monochrome template icon is generated from the canonical iOS logo at
  build time, so macOS supplies the correct menu-bar tint in light and dark mode.
- **Toolbar** — host connection status sits on the leading edge, the
  Sessions / Tasks segmented control sits in the center, and More, Search,
  and Plus sit on the trailing edge. A single host shows Connected/Connecting/Offline; multiple
  hosts get one named green/gray/orange status chip each.
- **Narrow windows** — the window resizes down to 180pt and keeps the switcher
  centered on the original top bar. Below 500pt, Search and Create move into
  More; task detail also puts Back in More. Below 350pt, only the Close window
  button stays visible. Below 280pt, the switcher uses labelled, accessible
  icons. Widening restores the labels and other window buttons. Below 1200pt,
  Search reveals a field beneath the toolbar.
- **Host labels adapt to the available space.** The labelled
  status cluster is measured off-screen (`DesktopConnectionStatusBar.labelledWidth`,
  cached per name set) and keeps its labels while they fit the leftover budget.
  Below 700pt it uses dots; below 500pt the toolbar omits status to preserve
  the centered switcher. Connection warnings remain in the content.
- **Search** — filters on title, project, last user message, model, agent, host.
- **Status / Directory grouping** — the More menu groups like the iOS client: by status
  (Working / Paused / Idle) or by directory (collapsible sections, most
  recently active first, running/idle tallies; ambiguous leaf names get their
  parent directory prefixed).
- Streams running and waiting status changes, with a snapshot refresh every
  10 seconds as recovery. Each host publishes live rows independently; closed
  history loads separately. The badge shows `tmux` (local attach), `mosh`/`ssh`
  (remote attach, whichever transport that row will use), or `resume` for a
  closed Claude/Codex session. A running process never receives a Resume badge.

## Hosts

`~/.config/lfg-desktop/hosts.json` (seeded with the Pro and Air Cloudflare
hosts on first run; an existing non-empty file remains authoritative):

```json
{
  "hosts": [
    {
      "url": "https://lfg-pro.eugenechantk.me",
      "ssh": "pro",
      "displayName": "Pro",
      "transport": "ssh"
    },
    {
      "url": "https://lfg-air.eugenechantk.me",
      "ssh": "air",
      "displayName": "Air",
      "transport": "ssh"
    }
  ]
}
```

The Add Host field is prefilled with
`https://lfg-pro.eugenechantk.me`, and its SSH field with `pro`. Adding either
canonical endpoint gives it the matching friendly name and alias and forces
plain SSH for Cloudflare Access; existing non-empty host files are never
rewritten automatically.

Each entry is one `lfg serve` machine. The
host whose URL is loopback — or whose reported hostname matches this machine —
is treated as local. Hosts reached twice (localhost plus a remote endpoint) are
deduped by `hostId`. Unreachable hosts are listed at the bottom of the window.
The optional `displayName` can be edited in Settings and overrides the reported
machine hostname everywhere the host is labeled. Leaving it blank restores the
hostname/URL fallback. Legacy string entries and objects containing only `url`
and `ssh` remain supported; their omitted `transport` defaults to `automatic`.

### Remote attach transport

Opening a session on another host uses **mosh** when `transport` is `automatic`
and `mosh` is on this machine's PATH, falling back to plain `ssh -t` when it
isn't. mosh survives IP
changes, sleep, and packet loss, so an attached window keeps working across
network roams instead of dying with its TCP stream. The `ssh` config field is
still the target either way; mosh uses ssh for the initial handshake, then UDP
60000–61000.

Set `"transport": "ssh"` for a Cloudflare Access SSH alias. The tunnel carries
the SSH stream, but not Mosh's post-bootstrap UDP connection, so these profiles
must never automatically switch to Mosh.

The corresponding aliases live in `~/.ssh/config`:

```sshconfig
Host pro
    HostName ssh-pro.eugenechantk.me
    User eugenechan
    ProxyCommand /opt/homebrew/bin/cloudflared access ssh --hostname %h

Host air
    HostName ssh-air.eugenechantk.me
    User eugenechan
    ProxyCommand /opt/homebrew/bin/cloudflared access ssh --hostname %h
```

### Forward another port

The `air forward` and `pro forward` helpers expose one remote loopback port on
the current Mac through the existing Cloudflare SSH alias. The local listener
is bound to `127.0.0.1`, so it is not exposed to the LAN or Internet:

```sh
air forward 3000              # Air :3000 -> this Mac :3000
pro forward 8080              # Pro :8080 -> this Mac :8080
air forward 3000 13000        # Air :3000 -> this Mac :13000
lfg-forward air 3000          # generic form
air-forward 3000              # legacy dashed form, also supported
```

Keep the command's terminal open while using the forwarded port; press
Control-C to stop it. The command fails instead of replacing an existing local
listener.

Cloudflare Access service tokens are stored per HTTPS origin in the macOS
Keychain, never in `hosts.json`. Import the same private JSON shape used by the
iOS build without printing the secret:

```sh
build/lfg.app/Contents/MacOS/lfg \
  --import-cloudflare-credential https://lfg-pro.eugenechantk.me \
  /path/to/BundledCloudflareAccess.private.json

build/lfg.app/Contents/MacOS/lfg \
  --cloudflare-credential-status https://lfg-pro.eugenechantk.me
```

The import reads only `clientID` and `clientSecret`; the explicit URL selects
the Keychain origin, allowing one account-level service token to authorize more
than one protected LFG hostname when their Access policies allow it.

For a remotely administered Mac whose login Keychain is unavailable over SSH,
the app also checks `~/.cloudflared/lfg-access-service-token.private.json`.
That file uses the bundled JSON shape and is accepted only when the requested
HTTPS origin appears in its `hostURLs` allowlist (or matches the legacy
`hostURL` exactly). Keep it mode `0400`; it is a machine-local provisioning
fallback, not part of the repository.

Two things the previous Mosh shell aliases got wrong that the automatic
transport does not:

- `mosh host -- tmux attach` **fails** — mosh `exec`s its `--` argv with no
  shell in the loop, and sshd's non-interactive PATH is
  `/usr/bin:/bin:/usr/sbin:/sbin` with no Homebrew, so `tmux` is not found and
  the window dies instantly. The remote command is wrapped in an explicit
  `/bin/sh -c` with a PATH prefix.
- `--server` is passed as `PATH=… exec mosh-server` rather than a hardcoded
  `/opt/homebrew/bin/mosh-server`, so it also resolves on Intel Homebrew hosts
  (`/usr/local/bin`).

To see the exact command a row would run, without opening a window:

```
./build/lfg.app/Contents/MacOS/lfg --attach-command <ssh-target> <tmux-session>
```

## Build

```
./build.sh        # -> build/lfg.app
LFG_DESKTOP_OPTIMIZATION=-Onone ./build.sh # faster development build
```

Single-file SwiftUI (`LFGSessions.swift`) compiled with `swiftc` — no Xcode
project. Targets macOS 26 (for the Liquid Glass toolbar APIs —
`ToolbarSpacer`, `DefaultToolbarItem(kind: .search)`). The app icon is converted from the iOS client's
`AppIcon.appiconset/AppIcon-1024.png`. The bundle is signed with the machine's
Developer ID identity when available (falls back to ad-hoc) so the macOS
automation permission for iTerm2 survives rebuilds; expect exactly one
"lfg wants to control iTerm" consent prompt after the signing identity changes.

For UI automation, set `LFG_DESKTOP_CONFIG_DIR` to a disposable directory. The
app will read and write `hosts.json` there instead of touching the user's real
`~/.config/lfg-desktop` configuration.

Headless verification hooks are built into the executable because this target
has no Xcode test bundle:

```sh
build/lfg.app/Contents/MacOS/lfg --desktop-feature-test
build/lfg.app/Contents/MacOS/lfg --markdown-viewer-test /tmp/lfg-markdown-evidence
build/lfg.app/Contents/MacOS/lfg --markdown-file-open-test /tmp/lfg-file-open-evidence
build/lfg.app/Contents/MacOS/lfg --status-snapshots /tmp/lfg-status-snapshots
build/lfg.app/Contents/MacOS/lfg --menu-bar-snapshot /tmp/lfg-menu-bar.png
build/lfg.app/Contents/MacOS/lfg --rename-test <sessionId> <hostURL> "<title>"
build/lfg.app/Contents/MacOS/lfg --window-fit 440 490 760 1000
build/lfg.app/Contents/MacOS/lfg --window-shot 440 /tmp/lfg-narrow.png [--search]
```

The Markdown hook runs the production viewer in an offscreen WebKit window. It
checks formatting, native link routing, selection, copy, streaming, paging, and
unsafe content, then writes PNG snapshots and a JSON report. Its URL and clipboard
adapters cannot open a browser or change the user's clipboard.
The separate file-open probe downloads and opens a harmless PNG with the real
host transport and default Mac app. It opens in the background and records no
VPN QR images. Use an evidence folder under the user's home directory or `/tmp`
so the host's file API can serve the fixture.

The status and menu-bar snapshot commands render inspectable fixtures offscreen,
so visual verification still works while the login session is locked.
The rename hook drives the same `MoveCoordinator.rename` the row's
"Rename…" context menu calls, against a live host — an empty title clears the
override — because a locked login session can't be driven through the menu.

The last two cover window sizing. `--window-fit` builds the real window
off-screen at each width and reports whether every toolbar item is still
visible (exit 1 if any collapsed into the » overflow, or if the window refused
the requested width). Overflow is expected at narrow widths; native window
measurements also verify the centered switcher's actual segment bounds.
`--window-shot` draws that same window, chrome
included, into a PNG via `cacheDisplay`, so it needs neither Screen Recording
permission nor an awake display; AppKit-backed controls (the segmented picker,
the wide search field) come out as blank rounded rects in those shots, which is
a limitation of `cacheDisplay`, not a layout bug.
