import SwiftUI
import UIKit
import Network
import os
import LFGCore

/// The single source of truth for live session state. Reduces `GET /api/sessions`
/// snapshots plus the journaled `/api/events` deltas (msg/prompt/busy/queue),
/// delivered by one `HostLink` per host, into observable per-session state the
/// views render.
@MainActor @Observable final class SessionStore {
    let settings: AppSettings
    private let localStore: LFGStore?
    private let localStoreIsDurable: Bool

    private(set) var sessions: [Session] = []
    private(set) var sessionCloses = SessionCloseTracking()
    private var endingGroups: [String: Group] = [:]

    func isEnding(_ id: String) -> Bool { sessionCloses.isEnding(id) }
    /// Aggregate fleet health: `.live` if ANY configured host is live, else a
    /// representative failure, `nil` when nothing has been observed yet. The
    /// list/banner read this; per-host detail lives in `hostStateByHost`.
    private(set) var fleetState: HostState?
    /// **The** per-host health, keyed by `Host.id` (url) — one value, one clock.
    ///
    /// This replaced a stored `reachabilityByHost` projection plus a parallel
    /// `unhealthySinceByHost` clock. Deriving a projection was considered and
    /// rejected: the old rule was "inside the grace window, keep the previous
    /// displayed value", and a projection has no "previous" — reproducing it
    /// needed remembered display state, i.e. the very duplication being removed.
    /// So the views read the real state instead.
    private(set) var hostStateByHost: [String: HostState] = [:]
    /// Routing table: session `id` → owning `Host.id` (url). Every per-session op
    /// resolves the host's client through this. Rebuilt each refresh.
    private(set) var hostBySession: [String: String] = [:]

    /// Why the last store operation failed. Assigned from ~20 call sites (send,
    /// interrupt, close, fork, transfer, queue edits, outbox writes) and cleared
    /// by every successful `refresh()`.
    ///
    /// Nothing rendered it, so every one of those failures was silent on the
    /// phone — "Stop didn't take" and "Send failed" looked identical to success.
    /// It is now a computed pass-through that also stamps `errorEvent`, so the
    /// ~20 existing assignments surface without being touched (and so does any
    /// new one).
    var lastError: String? {
        get { lastErrorStorage }
        set {
            recordError(newValue, audience: .global)
        }
    }
    private var lastErrorStorage: String?

    private func recordError(
        _ message: String?,
        audience: TransientErrorAudience
    ) {
        lastErrorStorage = message
        guard let message, !message.isEmpty else { return }
        errorEvent = StoreErrorEvent(message: message, audience: audience)
    }

    /// The most recent failure worth telling the user about, as a distinct event.
    ///
    /// Identity changes on every failure, so two identical messages in a row
    /// still re-trigger the presentation instead of being swallowed as "no
    /// change". Cleared by the presenter via `dismissErrorEvent()`.
    private(set) var errorEvent: StoreErrorEvent?

    struct StoreErrorEvent: Identifiable, Equatable {
        static let lifetimeMs: Double = 6_000

        let id = UUID()
        let message: String
        let audience: TransientErrorAudience
        let raisedAt = Date()

        func remainingLifetimeMs(now: Date = Date()) -> Double {
            max(Self.lifetimeMs - now.timeIntervalSince(raisedAt) * 1_000, 0)
        }
    }

    func dismissErrorEvent() { errorEvent = nil }

    /// Return only an error that still describes the detail currently on screen.
    ///
    /// The slot is store-owned and can be filled while the session list is up.
    /// Previously its six-second timer did not even start until a detail appeared,
    /// so a launch-time send error waited indefinitely and leaked into whichever
    /// session was opened next. Send failures additionally require their failed
    /// pending row to still exist; reconciliation makes the banner obsolete.
    func errorEvent(for sessionID: String, now: Date = Date()) -> StoreErrorEvent? {
        guard let event = errorEvent else { return nil }
        let failedClientIDs = Set(
            (pendingSends[sessionID] ?? [])
                .filter(\.failed)
                .map { $0.clientId ?? $0.id }
        )
        let ageMs = now.timeIntervalSince(event.raisedAt) * 1_000
        guard TransientErrorPresentation.shouldPresent(
            audience: event.audience,
            viewingSessionID: sessionID,
            failedPendingClientIDs: failedClientIDs,
            ageMs: ageMs,
            lifetimeMs: StoreErrorEvent.lifetimeMs
        ) else { return nil }
        return event
    }

    /// Consecutive failed polls since the last success, PER host. Now used ONLY
    /// to drive `HostHealth.shouldProbe`'s cold back-off — it no longer debounces
    /// anything the user sees. Display debouncing is the state machine's grace
    /// window, which is expressed in time rather than in poll counts, and is not
    /// fooled by a poll interval that changes underneath it. See
    /// `.claude/diagnosis-settings-reachable-list-offline.md` for the blip this
    /// originally guarded against.
    private var failuresByHost: [String: Int] = [:]
    /// Failed polls to tolerate before surfacing "not reachable" from a
    /// currently-healthy state.
    ///
    /// Read from the policy rather than declared here: the probe threshold is
    /// derived from this value (`displayFailureThreshold + 1`), so the two can no
    /// longer drift apart. This used to be a second literal `3` kept in step with
    /// `HostProbePolicy`'s `4` by a comment in another module.
    private var failureThreshold: Int { probePolicy.displayFailureThreshold }

    /// Back-off policy for repeatedly-failing hosts. An offline Tailscale peer is a
    /// black hole (packets dropped, no RST), so probing it costs a full timeout every
    /// time. Cold hosts get a short timeout and are probed once per
    /// `coldProbeInterval` (300s by default — the policy states it in seconds so it
    /// cannot drift out of step with this loop's period again).
    private let probePolicy = HostProbePolicy.default
    /// Monotonic poll counter driving `HostHealth.shouldProbe`.
    private var pollTick = 0
    /// The in-flight refresh, so concurrent callers (the poll loop, the scenePhase
    /// `.active` handler, a notification tap) coalesce onto one instead of racing to
    /// assign `sessions`.
    private var refreshTask: Task<Void, Never>?
    private var writeThroughTask: Task<Void, Never>?
    private var transferSnapshotFence = SessionTransfer.SnapshotFence()
    private var transferringSessionIds: Set<String> = []
    private var preparingTransferSessionIds: Set<String> = []
    /// Presentation-only source identity while close/resume is in flight. A
    /// refresh can remove the source row before the destination accepts it.
    private var movingHostSources: [String: Host] = [:]
    private var deferredSourceCloseTasks: [String: Task<Void, Never>] = [:]
    /// The in-flight "a host came back — resend what failed while it was down" sweep.
    /// Held so only one runs at a time: the sweep calls `refresh()` (via retry), and a
    /// second sweep starting underneath it would resend the same bubble twice.
    private var autoResendTask: Task<Void, Never>?
    /// Client ids currently being replayed, so launch replay and host-recovery
    /// replay cannot post the same durable outbox row twice.
    private var replayingOutbox: Set<String> = []
    /// Ids currently live on some host — recomputed by `rebuildSessions`.
    private var liveIds: Set<String> = []

    // Per-session live state, keyed by sessionId.
    /// Kept OUT of observation on purpose; views read it through
    /// `transcript(for:)`, which observes one session (`transcriptObservation`).
    /// As a plain observed dictionary, a message for ANY session re-ran the open
    /// session view and every working list row — with many sessions streaming,
    /// several full transcript re-renders a second for messages nobody was
    /// looking at. Every write must be followed by `bumpTranscript(id)`, which
    /// is what tells the observers of that one session.
    @ObservationIgnored private(set) var transcripts: [String: [SessionMessage]] = [:]
    @ObservationIgnored private let transcriptObservation = KeyedObservation<String>()

    /// One session's transcript, observing only that session.
    func transcript(for id: String) -> [SessionMessage] {
        transcriptObservation.access(id)
        return transcripts[id] ?? []
    }

    /// Bumped on every change to one session's transcript, observing only that
    /// session. See `transcriptVersion`.
    func transcriptRevision(for id: String) -> Int {
        transcriptObservation.access(id)
        return transcriptVersion[id] ?? 0
    }
    /// Sessions whose bounded backward-history walk is still in flight. The
    /// newest page is intentionally rendered before this clears, so the detail
    /// view needs this separate truth to explain that older turns are arriving.
    private(set) var historyLoadingSessionIDs: Set<String> = []
    /// `ensureHistory` also runs directly during failed-send reconciliation, so
    /// count overlapping callers instead of letting the first completion hide a
    /// still-active load.
    private var historyLoadCounts: [String: Int] = [:]
    private(set) var prompts: [String: AgentPrompt] = [:]
    private(set) var busy: [String: Bool] = [:]
    /// When the journal last stated each session's `busy`, so a journal value can
    /// out-vote the REST baseline — but only while it is still plausibly current.
    ///
    /// The journal emits a `busy` event only when the value CHANGES
    /// (`deltas.busyChanged`, src/journal-pump.ts). A session that was already
    /// running before this client connected — and keeps running — therefore
    /// produces no event at all, so "the link is healthy" does NOT imply "we know
    /// this session's busy". Without this the REST baseline was skipped for
    /// every session on a live host, and a freshly-opened app rendered every
    /// already-running agent as idle until it happened to change state.
    ///
    /// WHY IT EXPIRES. Change-only delivery means silence is ambiguous: it reads
    /// identically whether nothing changed or the producer died. On 2026-08-06 the
    /// server's poll loop stopped, and because this was a bare `Set` the veto was
    /// permanent — two codex sessions that were mid-turn at that instant rendered
    /// "Running" for hours while every `/api/sessions` response in between
    /// correctly said `busy: false`. The right answer was in hand the whole time
    /// and this threw it away. Past `JournalFreshness.defaultTTL` the snapshot
    /// wins: a value minutes old is no longer "fresher than the snapshot", which
    /// was the entire premise. The rule itself lives in `LFGCore`
    /// (`JournalFreshness`) with its tests.
    /// See `.claude/diagnosis-codex-stuck-running-20260806.md`.
    private var busyStatedAt: [String: Date] = [:]
    /// Same arbitration as `busyStatedAt`, for `prompt`. `Session.prompt` is the
    /// REST baseline for a question the journal already asserted before this
    /// client connected; a journal event that is still fresh must out-vote it.
    private var promptStatedAt: [String: Date] = [:]
    private(set) var queues: [String: [QueueItem]] = [:]
    /// The browser preview is hidden while it gets more work. Every surface
    /// (the detail overlay, the "Show Browser Preview" menu item) renders off
    /// `browserFrames`, so keeping that empty here hides all of them at once.
    static let browserPreviewEnabled = false
    /// Latest browser screenshot metadata per session. Bytes remain on the
    /// owning host and are fetched only while its detail view is visible.
    private(set) var browserFrames: [String: BrowserFrame] = [:]
    @ObservationIgnored private var iPhonePreviews: [String: (host: String, preview: IPhonePreviewSession)] = [:]

    func iPhonePreview(for sessionID: String) -> IPhonePreviewSession? {
        // Use the owning host, including for externally owned sessions. Do not
        // silently fall back to another Mac with a different physical phone.
        guard let host = host(forSession: sessionID), let client = settings.client(for: host) else { return nil }
        if let existing = iPhonePreviews[sessionID], existing.host == host.url { return existing.preview }
        iPhonePreviews[sessionID]?.preview.stop()
        let preview = IPhonePreviewSession(transport: client)
        iPhonePreviews[sessionID] = (host.url, preview)
        return preview
    }
    /// Claude-internal child agents discovered from the parent transcript's
    /// sidecar directory. They are read-only views inside the parent detail,
    /// not independently steerable top-level LFG sessions.
    private(set) var childAgentsBySession: [String: [ChildAgentSession]] = [:]

    /// When the user last sent a follow-up to each session, epoch ms.
    ///
    /// Owned here rather than by the detail view because the child-sessions bar
    /// must stay dismissed when the user navigates away and back — view-local
    /// state would resurrect the stale bar on every return. Compared against
    /// child-agent activity by `ChildSessionsBarVisibility`; both are epoch ms.
    /// Bumped on every mutation of `transcripts[sid]`.
    ///
    /// Exists so views can observe "the transcript changed" without building an
    /// O(n) identity array to compare. `SessionDetailView` used to drive its
    /// reconciliation from `.onChange(of: messages.map(\.stableID))`, which
    /// rebuilt a ~1,150-element array on EVERY body evaluation — and the
    /// `.scrollPosition(id:)` setter makes that happen once per scroll frame, so
    /// scrolling was O(transcript) per frame (Phase-1 finding 1). An Int compares
    /// in constant time and the array is now built only when something actually
    /// changed. Read it through `transcriptRevision(for:)`: like `transcripts`
    /// it is out of observation, so one session's message wakes only that
    /// session's observers.
    @ObservationIgnored private(set) var transcriptVersion: [String: Int] = [:]

    private func bumpTranscript(_ id: String) {
        transcriptVersion[id, default: 0] &+= 1
        transcriptObservation.didChange(id)
    }

    private(set) var lastUserSendAt: [String: Double] = [:]

    /// Whether the child-sessions bar belongs above the composer right now.
    ///
    /// Not simply `!childAgents.isEmpty`: that left the bar on screen forever
    /// once a session had ever spawned an agent. See `ChildSessionsBarVisibility`
    /// for the rule. The toolbar's "Child sessions (N)" entry is unaffected and
    /// remains the always-available way in.
    func showsChildSessionsBar(_ id: String) -> Bool {
        ChildSessionsBarVisibility.shouldShow(
            agents: childAgentsBySession[id] ?? [],
            lastUserSendAt: lastUserSendAt[id]
        )
    }

    /// Locally-originated sends shown optimistically as user bubbles the instant
    /// the user hits send — before any network round-trip. Each is removed once
    /// the agent records the matching user turn in the transcript (reconciled by
    /// text), so the optimistic bubble hands off seamlessly to the real message.
    /// Keyed by sessionId, in send order.
    private(set) var pendingSends: [String: [PendingSend]] = [:]
    #if DEBUG
    private var s2FixtureOfflineSince: [String: Double] = [:]
    private var s2FixtureFileCount: [String: Int] = [:]
    private var s2ViewFixtureSelected = false
    #endif

    struct PendingSend: Identifiable, Equatable {
        let id: String            // client-generated UUID
        var clientId: String? = nil
        var displayText: String   // what the user typed (shown in the bubble)
        var matchText: String     // full sent text incl. attachment paths (for reconcile)
        var ts: Double            // device send time, epoch ms (ordering)
        var failed: Bool = false
        /// Held locally because the owning host was unreachable at send time. The
        /// durable outbox row stays `pending`; the reconnect replay sends it. Distinct
        /// from `failed` (a real send attempt that errored → red + Retry).
        var queuedOffline: Bool = false
        var serverQueueID: String? = nil   // set once correlated to a server queue item
        /// Render as a user bubble in the transcript rather than as a row in the
        /// pending bar above the composer. Set for sends the agent takes
        /// immediately — a session kickoff, or a follow-up to an idle session —
        /// and for a wake-up send (muted until the resume returns). A send that
        /// has to wait leaves this false and lives in the bar, so an accent
        /// bubble always means the host has the message.
        var showSent: Bool = false
        /// Accepted but not yet picked up: the session was mid-turn at send
        /// time, so the agent runs it after the current turn. Waits in the
        /// pending bar, tappable for remove / edit / send-now.
        var queuedBehindTurn: Bool = false
        /// Sent to a CLOSED session: this message is the kickoff prompt of a
        /// server-side resume (`claude --resume <id> "<text>"`, which continues
        /// into a new sessionId). It waits in the pending bar as a queued
        /// message for the whole resume — including after the send returns —
        /// and becomes a real accent bubble only once the reopened session's
        /// transcript carries the turn. The host agreeing to wake a pane is not
        /// the conversation having the message.
        var queuedForResume: Bool = false
        /// Whether the backend has accepted this send yet. `true` for the normal
        /// path (the agent picks an idle/live session up instantly, so the bubble
        /// reads as sent immediately); `false` for anything still waiting.
        var confirmed: Bool = true
        /// Why this send failed, shown under "Not sent". `lastError` is set on
        /// every failure path but rendered nowhere, so a rejected create (a
        /// mistyped directory, say) used to surface as a bare "Not sent" with no
        /// way to tell what the host objected to. Nil for the offline/queued
        /// cases, which already explain themselves.
        var failureReason: String? = nil
    }

    /// The one-line "why" shown under a failed send. Server rejections carry a
    /// useful sentence; anything else falls back to the system description.
    static func pendingFailureReason(_ error: Error) -> String {
        (error as? LFGError)?.userMessage ?? error.localizedDescription
    }

    private enum OutboxAttachmentError: LocalizedError {
        case supportDirectoryUnavailable
        case replayProducedEmptyMessage

        var errorDescription: String? {
            switch self {
            case .supportDirectoryUnavailable:
                return "Application Support directory is unavailable"
            case .replayProducedEmptyMessage:
                return "Queued attachment replay produced an empty message"
            }
        }
    }

    /// Client-created sessions shown before the server has assigned a real id.
    /// Each carries a placeholder id ("local-…") and is merged into `sessions`
    /// so the 3s poll can't drop it before the real session arrives; it's
    /// removed once the create round-trip reconciles the placeholder to the
    /// server's id (see `remap`).
    private(set) var optimisticSessions: [Session] = []
    /// The create request behind each placeholder id, kept so a failed create
    /// can be retried straight from the optimistic kickoff bubble.
    private var pendingCreates: [String: NewSessionRequest] = [:]
    /// Attachment bytes for a create that has not reached `/new` yet. Unlike an
    /// in-session send there is no real session id/outbox row to own these until
    /// creation succeeds, so the placeholder retains them across inline Retry.
    private var pendingCreateAttachments: [String: [ComposerAttachment]] = [:]
    /// placeholder id -> server id, for the update where `selection` still names
    /// the placeholder. Bounded: entries are only added by `remap`, which runs
    /// once per created session.
    private var remappedIds: [String: String] = [:]
    /// Reverse of `remappedIds`, for sessions created in this app run: server id
    /// -> the placeholder id navigation opened them under.
    ///
    /// Navigation identity has to be STABLE across the create remap. The compact
    /// split view pushes the detail off `List(selection:)`, so renaming the row's
    /// tag out from under a live selection makes SwiftUI clear the selection and
    /// re-push — which is how one send produced two stacked detail screens (and,
    /// when the clear won the race, an empty "No session selected" on top). The
    /// row keeps its placeholder tag instead, `session(_:)` redirects it to the
    /// real session, and navigation never moves. See `navID`.
    private var navAliasByRealID: [String: String] = [:]
    /// The host each placeholder create targets, so a retry re-creates on the
    /// same machine the user picked.
    private var pendingCreateHost: [String: Host] = [:]

    /// A session a tapped push notification asked us to open. RootView observes
    /// this and drives its navigation selection, then clears it.
    private(set) var requestedSelection: String?

    // Create-flow lookups.
    private(set) var repos: [Repo] = []
    private(set) var root: String = ""
    private(set) var inbox: String = ""
    private(set) var users: [String] = []
    private(set) var usage: Usage?
    let accountUsage = AccountUsageStore()

    func refreshAccountUsage() async {
        let hosts = settings.hosts
        let clients = Dictionary(uniqueKeysWithValues: hosts.compactMap { host in
            settings.client(for: host).map { (host.id, $0) }
        })
        await accountUsage.refresh(hosts: hosts.map { AccountUsageHost(id: $0.id, label: $0.label) }) { host in
            guard let client = clients[host.id] else { throw URLError(.badURL) }
            return try await client.accountUsage()
        }
    }
    /// Account/version-specific CLI catalogs, keyed by host id. Restored from the
    /// device at launch and saved on every answer (`modelCatalogCache`), so the
    /// bundled compatibility catalog only covers a host never reached yet.
    private(set) var modelCatalogByHost: [String: ModelCatalogResponse] = [:]
    @ObservationIgnored private var modelCatalogCache: ModelCatalogCache
    @ObservationIgnored private var modelCatalogRefreshing: Set<String> = []

    private var seen: [String: Set<String>] = [:]

    /// Per-session id of the newest transcript message this viewer has seen,
    /// persisted in UserDefaults so read marks survive relaunch. A completed (idle)
    /// session whose newest message (`Session.last?.id`) differs from its entry here
    /// is shown as "Unread". Populated on open (`focus`) and kept current for the
    /// session on screen as it streams. See `ReadState.isUnread` for the predicate.
    ///
    /// Keyed on message *identity*, not time: `lastActivityAt` is the transcript
    /// file's mtime and advances on any touch of the file (a sync daemon rewriting
    /// metadata, the harness appending a `mode`/`bridge-session` line), which used
    /// to resurrect long-idle sessions as unread forever.
    private var lastSeenMessageID: [String: String]
    private static let lastSeenKey = "lfg.lastSeenMessageID"
    private var manualUnread: Set<String>
    private static let manualUnreadKey = "lfg.manualUnread"
    private static let storeReadStateSeededKey = "lfg.storeReadStateSeededFromUserDefaults"

    /// Legacy per-session open times (epoch ms) from the old mtime-based scheme.
    /// Read once to seed `lastSeenMessageID`, then unused. See `migrateReadState`.
    private var lastOpenedAt: [String: Double]
    private static let lastOpenedKey = "lfg.lastOpenedAt"
    private static let migratedKey = "lfg.readStateMigratedToMessageID"
    private var needsReadStateMigration: Bool

    // One HostLink per configured host, keyed by Host.id (url): each owns its
    // cursor-resumable /api/events stream, keepalive, and reconnect loop.
    // Replaces the old per-host id-selected stream management
    // (streamTasks/streamedIDsByHost), whose id-set rebuilds were a major source
    // of self-inflicted disconnects. There is no id-selected stream anymore.
    private var links: [String: HostLink] = [:]
    /// Throttle for "an event referenced a session we don't know" refreshes.
    private var unknownSessionRefresh: Task<Void, Never>?
    /// Which unknown sessions have earned a list refresh (`UnknownSessionRefresh`).
    private var unknownSessionPolicy = UnknownSessionRefresh()
    /// Per-host delayed re-evaluation of the sustained-failure banner rule.
    private var bannerRecheck: [String: Task<Void, Never>] = [:]

    /// Source-side closes a transfer skipped because that host was unreachable
    /// (see `transfer` and `SessionTransfer`). Replayed on recovery and after a
    /// transfer; retained until close is confirmed so relaunch cannot restore
    /// an orphaned source copy as the owner.
    private static let deferredSourceClosesKey = "lfg.deferredSourceCloses"
    private var deferredSourceCloses = DeferredSourceCloses.decode(
        UserDefaults.standard.data(forKey: SessionStore.deferredSourceClosesKey)) {
        didSet {
            UserDefaults.standard.set(deferredSourceCloses.encoded(), forKey: Self.deferredSourceClosesKey)
        }
    }

    /// Events replayed while a link is catching up are coalesced here so SwiftUI
    /// renders the final post-replay state instead of every intermediate flip.
    private var catchUpBuffers: [String: [LiveEvent]] = [:]
    private static let catchUpBufferLimit = 2_000
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "lfg.network-path")
    /// When the app was last backgrounded, so the connection log can state the
    /// suspension length — the number that decides whether a stale-looking link
    /// on resume is expected or a bug.
    private var backgroundedAt: Date?
    private var networkPathSatisfied: Bool?
    /// Pending delayed teardown while backgrounded (grace window so a quick
    /// app-switch keeps every stream alive).
    private var backgroundStopTask: Task<Void, Never>?
    /// The `lfg.linger` background-task assertion backing that grace window.
    /// Three paths race to end it (expiry, the 25s sleeper, foreground cancel);
    /// `endLingerAssertion()` is the only place allowed to end it.
    private var lingerAssertion: UIBackgroundTaskIdentifier = .invalid
    private var pollTask: Task<Void, Never>?
    /// Launch/foreground reconnect burst — see `startReconnectBurst`.
    private var reconnectBurstTask: Task<Void, Never>?
    /// True while that burst is in flight and some configured host still hasn't
    /// answered. The UI reads this as "Reconnecting…": before the burst is done,
    /// nothing has actually failed — showing "Offline" there is a lie that made
    /// every launch look like an outage.
    private(set) var isReconnecting = false
    /// Delays (seconds) between the burst's probes; total ≈ 15s. After it, the
    /// 60s reconcile and the links' own back-off own recovery, and the UI is
    /// allowed to say "Offline".
    private static let reconnectBurstDelays: [Double] = [0, 0.5, 1, 2, 4, 8]
    private var focusedID: String?
    private var storeHydrationTask: Task<Void, Never>?
    private var storeHydrationCompleted = false
    /// Retained for reference only — the live value now lives in
    /// `OutboxResurrectionPolicy.retryWindowMs`, so both replay paths and the
    /// tests share one number.
    private static let outboxRetryCapMs: Double = OutboxResurrectionPolicy.retryWindowMs

    /// Closed (resumable) sessions synthesized from `/api/sessions/resumable`,
    /// merged into `sessions` each poll so ended sessions stay visible. Refreshed
    /// on a slower cadence than the 3s live poll (see `resumeTick`) since the
    /// resumable list changes rarely and each fetch reads transcript heads.
    private var closedCache: [Session] = []
    private var closedFirstPageByHost: [String: [ResumableSession]] = [:]
    private var closedExtraPagesByHost: [String: [ResumableSession]] = [:]
    private var closedNextBeforeByHost: [String: Double] = [:]
    private(set) var isLoadingMoreClosed = false
    var canLoadMoreClosed: Bool {
        settings.hosts.contains { hostStateByHost[$0.id]?.isLive == true && closedNextBeforeByHost[$0.id] != nil }
    }
    private var resumeTick = 0
    /// Ids of closed sessions we've resumed this run. Claude resumes into a NEW
    /// sessionId while the old transcript lingers on disk (so it keeps showing as
    /// resumable) — suppress the stale closed card once we've revived it.
    private var resumedIds: Set<String> = []
    /// Id-stable (codex) resumes still waiting to be seen live, by the time we
    /// asked. `MultiHost.settledResumes` lifts their `resumedIds` suppression
    /// once live or after a TTL, so a revive whose pane died during bootstrap
    /// falls back to "Closed" instead of disappearing until relaunch.
    private var pendingResumes: [String: Date] = [:]

    /// Sessions this client has asked a host to revive, and hasn't seen come back
    /// live yet — the "Restarting" group. Marked when we ask (before the POST, so
    /// the card stops claiming "Closed" the instant you tap), cleared when a host
    /// reports the id live. See `RestartTracking` for why this can't come from the
    /// server: the window it would report during is inside its own blocking
    /// resume request.
    private var restarts = RestartTracking()

    /// Last successful live-session snapshot PER host (keyed by Host.id). A host
    /// that blips (transiently unreachable) keeps contributing its last-known
    /// sessions to the merged list rather than having them vanish for a poll —
    /// the resilience the single-host path got from the server's `lastGood`.
    private var lastSessionsByHost: [String: [Session]] = [:]

    /// Host ids that have answered a LIVE sessions fetch this launch. GRDB
    /// hydration does not count: it seeds `lastSessionsByHost` too, so that key
    /// set cannot tell a cold snapshot from a live answer. Read by
    /// `fleetCountIsTrustworthy`.
    private(set) var liveFetchedHostIds: Set<String> = []

    /// Whether the fleet Live Activity may trust `filteredSessions`/`busy` as the
    /// truth about how many sessions are active: every host that is not known
    /// down has answered a live fetch this launch, and at least one such host
    /// exists. A background launch from a push-to-start has an EMPTY store, which
    /// read as "nothing active" and ended the server's card ~2 s after it
    /// appeared. A known-down host is excluded rather than a veto — its busy
    /// flags are already blanked and the Worker drops it after 90 s — so a
    /// sleeping host no longer freezes the card. See `FleetCountTrust`.
    var fleetCountIsTrustworthy: Bool {
        FleetCountTrust.isTrustworthy(
            hosts: settings.hosts.map { .init(id: $0.id, knownDown: !isNotKnownDown($0)) },
            liveFetchedHostIds: liveFetchedHostIds)
    }
    /// Request start for each host's last successful live-session snapshot.
    /// This orders REST level state against journal deltas without preserving a
    /// stale `busy: true` for the full fallback TTL.
    private var lastSnapshotStartedAtByHost: [String: Date] = [:]

    /// Whether `GET /api/dirs` has ever succeeded. The create-flow metadata is
    /// loaded once at launch off the agnostic host; if EVERY host was down then, it
    /// silently no-ops and New Session opens with no directories. `refresh` retries
    /// the load the moment any host answers, so the create flow heals itself.
    private var metadataLoaded = false

    init(settings: AppSettings, localStore: LFGStore? = nil, localStoreIsDurable: Bool = false) {
        self.settings = settings
        self.localStore = localStore
        self.localStoreIsDurable = localStoreIsDurable
        let d = UserDefaults.standard
        let opened = (d.dictionary(forKey: Self.lastOpenedKey) as? [String: Double]) ?? [:]
        lastSeenMessageID = (d.dictionary(forKey: Self.lastSeenKey) as? [String: String]) ?? [:]
        manualUnread = Set(d.stringArray(forKey: Self.manualUnreadKey) ?? [])
        lastOpenedAt = opened
        needsReadStateMigration = !d.bool(forKey: Self.migratedKey) && !opened.isEmpty
        modelCatalogCache = ModelCatalogCache.decode(d.data(forKey: ModelCatalogCache.defaultsKey))
            .pruned(keeping: Set(settings.hosts.map(\.id)))
        modelCatalogByHost = modelCatalogCache.catalogs
        let restored = modelCatalogCache.entries.keys.sorted()
        ConnectionLog.shared.log(.lifecycle, "restored saved model catalogs: "
            + (restored.isEmpty ? "none" : restored.joined(separator: ", ")))
    }

    // No deinit for pathMonitor: the store is app-lifetime and `stop()` cancels
    // it; a nonisolated deinit can't touch @MainActor state under Swift 6 anyway.

    /// The host for HOST-AGNOSTIC work: create-flow metadata (dirs/users/usage),
    /// resumable lookups, and creating/resuming when the caller named no host.
    /// The marked default when it's reachable, else the first reachable host.
    ///
    /// Falling back to the marked default (even when it's down) matters for cold
    /// start: before the first `refresh`, `hostStateByHost` is empty and NOTHING
    /// looks reachable — resolving to nil there would strand the create flow with
    /// no directories on a perfectly healthy single-host setup.
    var agnosticHost: Host? {
        HostStore.defaultHost(settings.hosts, reachable: isReachable)
            ?? settings.hosts.first { $0.isDefault } ?? settings.hosts.first
    }

    /// Host-agnostic client. Transcripts are synced across hosts, so any *reachable*
    /// host answers. Per-session ops must use `client(forSession:)` instead.
    var client: LFGClient? { agnosticHost.flatMap { settings.client(for: $0) } }

    /// The host that currently owns a session (nil if unknown → falls back to
    /// default). Used for op routing, the list host chip, and transfer targeting.
    func host(forSession id: String) -> Host? {
        // `id` may still be the placeholder a just-created session was opened
        // under (see `navID`); its routing entry moved to the real id in `remap`.
        guard let hid = hostBySession[id] ?? remappedIds[id].flatMap({ hostBySession[$0] }) else { return nil }
        return settings.hosts.first { $0.id == hid }
    }

    /// The client for the host that owns `id`. Routing rules (and why) live in
    /// `MultiHost.routeHost` — pure, and tested in `LFGCore`.
    func client(forSession id: String) -> LFGClient? {
        let target = MultiHost.routeHost(owner: host(forSession: id),
                                         isClosed: isClosed(id),
                                         reachable: isReachable,
                                         agnostic: agnosticHost)
        return target.flatMap { settings.client(for: $0) }
    }

    func browserFrameURL(for sessionId: String) -> URL? {
        guard let frame = browserFrames[sessionId] else { return nil }
        return client(forSession: sessionId)?.browserFrameURL(
            sessionId: sessionId,
            frameId: frame.frameId
        )
    }

    func loadBrowserFrame(_ sessionId: String) async {
        guard Self.browserPreviewEnabled else { return }
        guard let client = client(forSession: sessionId),
              let frame = try? await client.browserFrameMetadata(sessionId: sessionId) else { return }
        browserFrames[sessionId] = frame
    }

    func refreshChildAgents(_ sessionId: String) async {
        guard !sessionId.isEmpty else { return }
        #if DEBUG
        if Self.s2ViewFixtureMode != nil, sessionId.hasPrefix("s2fx-") { return }
        #endif
        // SEND routing, not read routing: sidecars are only guaranteed on the
        // owner. `readClient` sends a live session's read to a peer whenever the
        // owner is merely connecting/degraded, and the peer's synced copy of
        // ~/.claude/projects lags by minutes — its 404 used to be written through
        // as "no agents" while the list badge still counted them.
        let owner = host(forSession: sessionId)
        let target = MultiHost.routeHost(owner: owner, isClosed: isClosed(sessionId),
                                         reachable: isReachable, agnostic: agnosticHost)
        guard let target, let client = settings.client(for: target) else { return }
        let fromOwner = owner != nil && target.id == owner?.id
        let outcome: ChildAgentSnapshotMerge.FetchOutcome
        do {
            outcome = .agents(try await client.childAgents(sessionId))
        } catch let error as LFGError {
            // Older hosts and sessions without a materialized transcript both
            // answer 404 — the feature's empty state when the OWNER says it, and
            // mere ignorance when a peer does. `applyFetch` tells them apart.
            if case .http(let status, _) = error, status == 404 {
                outcome = .notFound
            } else {
                outcome = .failed
            }
        } catch {
            outcome = .failed
        }
        let merged = ChildAgentSnapshotMerge.applyFetch(
            existing: childAgentsBySession[sessionId], outcome: outcome, fromOwner: fromOwner)
        if merged != childAgentsBySession[sessionId] { childAgentsBySession[sessionId] = merged }
    }

    func childAgentMessages(parentID: String, childID: String) async throws -> [SessionMessage] {
        guard let client = readClient(forSession: parentID) else {
            throw LFGError.notReachable(underlying: "No reachable transcript host")
        }
        return try await client.childAgentMessages(parentID: parentID, childID: childID)
    }

    /// The client for READING `id`'s transcript. Unlike `client(forSession:)`,
    /// this falls back to any reachable host when the owner is down — the
    /// transcript is synced everywhere, so an offline owner is no reason to show
    /// an empty session. Rules live in `MultiHost.readRouteHost`.
    func readClient(forSession id: String) -> LFGClient? {
        let source = deepLinkTranscriptSource.flatMap { source in
            source.sessionID == id ? settings.hosts.first { $0.id == source.hostID } : nil
        }
        return MultiHost.readRouteHost(owner: host(forSession: id), transcriptHost: source,
                                reachable: isReachable,
                                agnostic: agnosticHost)
            .flatMap { settings.client(for: $0) }
    }

    /// Whether a host is currently reachable (for default-host placement).
    /// "Is this host delivering right now?" — the strict test. Use for deciding
    /// what to fetch and whether the journal's value beats a REST snapshot.
    private func isReachable(_ host: Host) -> Bool { hostStateByHost[host.id]?.isLive == true }

    /// "Should the UI treat this host as DOWN?" — deliberately weaker than
    /// `isReachable`, and not its negation.
    ///
    /// A host that is dialling (`connecting`), never yet observed (`unknown`), or
    /// failing but still inside its grace window (`degraded`) is **not down**.
    /// Gating user-facing "unreachable" copy on `!isLive` puts the offline notice
    /// on screen seconds into a blip — the same false-offline bug the grace window
    /// exists to prevent, just wearing different clothes. Only `offline` and
    /// `noNetwork` are down, which is exactly what `showsOfflineBanner` means.
    private func isNotKnownDown(_ host: Host) -> Bool {
        !(hostStateByHost[host.id]?.showsOfflineBanner ?? false)
    }

    /// Whether `id` is a closed/resumable session (host-agnostic, revivable anywhere).
    private func isClosed(_ id: String) -> Bool { session(id)?.closed == true }

    /// Whether this session's work is currently unreachable: it is LIVE on a host
    /// that is down. Drives the list's dimmed row treatment and the disabled
    /// composer, so no steering action silently fails.
    func isOffline(_ id: String) -> Bool {
        #if DEBUG
        if let since = s2FixtureOfflineSince[id] { return since > 0 }
        #endif
        return MultiHost.isOffline(owner: host(forSession: id), isClosed: isClosed(id), reachable: isNotKnownDown)
    }

    /// When the running turn started (epoch ms), for "Working · 4m" on the list
    /// row and the session's top bar: the newest genuine user turn, from the
    /// host's `lastUserAt` or a newer one the journal has already streamed (the
    /// REST list only refreshes every 60s). Messages absorbed mid-turn
    /// (`queued:` ids) and Claude's interrupt marker don't start a turn.
    func turnStartedAt(_ session: Session) -> Double? {
        let streamed = session.sessionId.map { transcript(for: $0) }?.last { m in
            m.rendersAsUserBubble && !(m.id?.hasPrefix("queued:") ?? false)
                && !m.text.hasPrefix("[Request interrupted by user")
        }?.ts
        return [session.lastUserAt, streamed].compactMap { $0 }.max()
    }

    /// When this session's host went unreachable (epoch ms), for the top bar's
    /// "Air offline · 2m". Nil when it is reachable or the time is unknown.
    func offlineSinceMs(_ id: String) -> Double? {
        #if DEBUG
        if let since = s2FixtureOfflineSince[id] { return since }
        #endif
        guard isOffline(id), let host = host(forSession: id) else { return nil }
        return hostStateByHost[host.id]?.failingSince.map { $0.timeIntervalSince1970 * 1_000 }
    }

    /// Ask the UI to open a session (driven by a tapped push notification).
    func requestSelection(_ sid: String) { requestedSelection = navID(sid) }

    /// The id navigation (list row tags + RootView's `selection`) uses for a
    /// session. Identical to `sessionId` except for a session created in this app
    /// run, which keeps the placeholder id its detail was pushed under — see
    /// `navAliasByRealID`. Callers that need the session itself go through
    /// `session(_:)`, which resolves either direction.
    func navID(_ sid: String) -> String { navAliasByRealID[sid] ?? sid }
    func clearRequestedSelection() { requestedSelection = nil }

    func isMovingHost(_ id: String) -> Bool {
        let navigationID = navID(id)
        return transferringSessionIds.union(preparingTransferSessionIds)
            .contains { navID($0) == navigationID }
    }

    func movingHostSource(_ id: String) -> Host? {
        movingHostSources.first { navID($0.key) == navID(id) }?.value
    }

    /// Route a tapped push notification to its session. A tap frequently
    /// cold-launches the app (or wakes it from suspension) with no live session
    /// list yet — the old path just set the selection and the detail view flashed
    /// "No session selected" because nothing was loaded. So we ALSO actively
    /// reconnect and resolve the session here: refresh the live list, and if the
    /// session has since closed (pane reaped), pull it from the resumable list so
    /// its transcript still opens (sending revives it via the server auto-resume).
    func openFromNotification(_ sid: String, snapshot: Session? = nil, sourceHostID: String? = nil) {
        // Defer onto the next main-actor turn. A notification tap calls this from
        // *inside* UIKit's launch / CATransaction-commit while it's snapshotting
        // for state restoration; setting `requestedSelection` synchronously there
        // drives a NavigationSplitView selection change mid-transaction, and UIKit
        // throws an NSException during the snapshot (the app "opens then quits").
        // Hopping a runloop turn lets the navigation update happen in a clean
        // context — exactly like an in-app tap.
        Task { [weak self] in
            guard let self else { return }
            if let sourceHostID {
                self.deepLinkTranscriptSource = (sid, sourceHostID)
            }
            // Seed the detail from the push's embedded snapshot so the session
            // screen renders instantly on tap, before the reconnect + refresh.
            // `resolveDeepLink`'s refresh swaps in the authoritative live copy.
            if let snapshot, snapshot.sessionId == sid, self.session(sid) == nil {
                self.deepLinkSession = snapshot
            }
            self.requestedSelection = self.navID(sid)
            await self.resolveDeepLink(sid, sourceHostID: sourceHostID)
        }
    }

    /// Resolve a session in a caller-owned navigation stack, without redirecting
    /// the user to the Sessions tab. Tasks uses the same detail and transcript.
    func prepareSessionForDisplay(_ sid: String, sourceHostID: String) async {
        deepLinkTranscriptSource = (sid, sourceHostID)
        await resolveDeepLink(sid, sourceHostID: sourceHostID)
    }

    /// Resolve a deep-linked session well enough for its detail view to bind.
    ///
    /// The lookup is an exact query, not a scan. It used to page the default
    /// host's newest 80 resumable rows and search them for `sid` — which silently
    /// fails for any conversation older than that window, and this host's newest
    /// 100 closed rows are ALL gbrain-autopilot temp cwds, so in practice every
    /// real project's sessions were out of reach. `sessionId` is part of the
    /// server's search haystack (`entryHaystack`), so `?q=<sid>` is a one-request
    /// exact hit at any age.
    ///
    /// Asked of every reachable host, not just the default one: `~/.claude/projects`
    /// is synced but a transcript's newest copy can be on a peer, and the old
    /// default-host-only lookup missed those outright. First host to answer with a
    /// matching row wins. Scheduled tasks try their recorded host first and
    /// retain that transcript source until a live owner becomes authoritative.
    private func resolveDeepLink(_ sid: String, sourceHostID: String? = nil) async {
        await refresh()                       // reconnect + load the live list
        if session(sid) != nil { return }     // live — detail can bind immediately
        let candidates = settings.hosts.filter { $0.id == sourceHostID || isReachable($0) }
        let hosts = candidates.filter { $0.id == sourceHostID }
            + candidates.filter { $0.id != sourceHostID }
        for host in hosts {
            guard let c = settings.client(for: host) else { continue }
            guard let page = try? await c.resumable(limit: 5, q: sid),
                  let r = page.sessions.first(where: { $0.sessionId == sid }) else { continue }
            deepLinkTranscriptSource = (sid, host.id)
            // Synthesize a display copy so the detail view + transcript open;
            // `session(_:)` returns it as a fallback.
            deepLinkSession = Session(
                sessionId: r.sessionId,
                title: r.title ?? "Session",
                agent: r.agent ?? "claude",
                project: r.project,
                cwd: r.cwd,
                lastActivityAt: r.mtime,
                closed: true)
            return
        }
    }

    var isConnected: Bool { fleetState?.isLive == true }

    /// What the connection UI should say. Tri-state on purpose: rendering
    /// "unknown" as "Offline" told the user the host was down during the first
    /// seconds of every launch, before a single request had failed.
    ///
    /// `HostState` maps onto this exactly, which is what made deleting the old
    /// `reachabilityByHost` projection possible. The awkward case was always
    /// `degraded` — inside the grace window the old code had to "keep the
    /// previous displayed value", which a projection cannot express. It has an
    /// honest answer here: a host that is failing but still inside its grace
    /// window is **reconnecting**, not connected and not offline. That is the
    /// true state, and the UI already had a word for it.
    var connectionStatus: HostConnectionPresentation {
        HostConnectionPresentation(state: fleetState, isReconnecting: isReconnecting)
    }

    func connectionStatus(forHost hostId: String) -> HostConnectionPresentation {
        HostConnectionPresentation(state: hostStateByHost[hostId],
                                   isReconnecting: isReconnecting)
    }

    /// Every configured host answered — the burst's exit condition. Deliberately
    /// stricter than the `.ok` aggregate (which is "any host"), so a two-host
    /// fleet keeps chasing the second machine.
    private var allHostsReachable: Bool {
        !settings.hosts.isEmpty && settings.hosts.allSatisfy { hostStateByHost[$0.id]?.isLive == true }
    }

    // MARK: Lifecycle

    func start() {
        backgroundStopTask?.cancel(); backgroundStopTask = nil
        startPathMonitor()
        // Dial FIRST, synchronously. The links are the fastest possible proof of
        // life (one RTT to the server's connect heartbeat), and they depend on
        // nothing local — queueing them behind local-store hydration and the
        // outbox replay, as this used to, put seconds of disk and network work
        // in front of the one thing the user is waiting to see.
        syncLinks()
        startReconnectBurst()
        refreshModelCatalogs()
        guard pollTask == nil else { return }
        // Slow reconcile only: live delivery is the links' job now. This loop
        // is belt-and-braces (list membership, closed sessions, anything an
        // unknown event type would have carried).
        pollTask = Task { [weak self] in
            await self?.hydrateFromStoreIfNeeded()
            guard !Task.isCancelled else { return }
            await self?.replayPendingOutboxOnStart()
            guard !Task.isCancelled else { return }
            self?.syncLinks()
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Tear down the poll loop and every host link. Called when the app has been
    /// backgrounded past its grace window (iOS is about to suspend us anyway;
    /// stopping explicitly prevents half-finished work racing the foreground
    /// restart) — and never for host-list edits, which go through `syncLinks`.
    /// Probe every host on a fast escalating schedule until they all answer.
    ///
    /// The 60s poll loop is a *reconcile*, not a connection strategy: one missed
    /// probe at launch/foreground (the phone's tailnet path is routinely cold
    /// after a suspension and the first packets get dropped) used to mean a full
    /// minute of a stale "Offline" badge, because the links' own recovery can't
    /// prove reachability any faster than the server's next heartbeat. This burst
    /// is the fast path: ~6 probes over ~15s, stopping the moment the fleet is
    /// healthy.
    private func startReconnectBurst() {
        guard !settings.hosts.isEmpty else { return }
        reconnectBurstTask?.cancel()
        isReconnecting = !allHostsReachable
        reconnectBurstTask = Task { [weak self] in
            for delay in Self.reconnectBurstDelays {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled, let self else { return }
                await self.refresh()
                guard !Task.isCancelled else { return }
                if self.allHostsReachable { break }
            }
            guard let self, !Task.isCancelled else { return }
            self.isReconnecting = false
            self.reconnectBurstTask = nil
        }
    }

    func stop() {
        pollTask?.cancel(); pollTask = nil
        refreshTask?.cancel(); refreshTask = nil
        reconnectBurstTask?.cancel(); reconnectBurstTask = nil
        isReconnecting = false
        autoResendTask?.cancel(); autoResendTask = nil
        backgroundStopTask?.cancel(); backgroundStopTask = nil
        stopPathMonitor()
        for (id, l) in links {
            l.stop()
            flushCatchUpBuffer(for: id)
        }
        links = [:]
        for task in bannerRecheck.values { task.cancel() }
        bannerRecheck = [:]
    }

    private func writeThrough(_ operation: @escaping @Sendable (LFGStore) async throws -> Void) {
        guard let store = localStore else { return }
        // Preserve enqueue order: an older source snapshot must not land after
        // the ownership write from a successful transfer.
        let previous = writeThroughTask
        writeThroughTask = Task.detached(priority: .utility) {
            await previous?.value
            do { try await operation(store) }
            catch {
                // Never blocks or breaks the UI, but a silently rotting local
                // store is how offline launch quietly regresses — make failures
                // visible in diagnostics.
                Logger(subsystem: "dev.omg.lfg", category: "local-store")
                    .error("write-through failed: \(error.localizedDescription)")
            }
        }
    }

    private func hydrateFromStoreIfNeeded() async {
        if storeHydrationCompleted { return }
        if let task = storeHydrationTask {
            await task.value
            return
        }
        guard let store = localStore else {
            storeHydrationCompleted = true
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.hydrateFromStore(store)
        }
        storeHydrationTask = task
        await task.value
        storeHydrationCompleted = true
        storeHydrationTask = nil
    }

    private func hydrateFromStore(_ store: LFGStore) async {
        await seedStoreReadStateIfNeeded(store)
        do {
            async let storedHostsSnapshot = store.hosts()
            async let storedSessionsSnapshot = store.sessions()
            let storedHosts = try await storedHostsSnapshot
            let storedSessions = try await storedSessionsSnapshot
            guard !storedSessions.isEmpty else { return }

            var sawNewReadState = false
            for stored in storedSessions {
                guard let lastSeen = stored.lastSeenMessageId, !lastSeen.isEmpty else { continue }
                guard lastSeenMessageID[stored.sessionId] == nil else { continue }
                lastSeenMessageID[stored.sessionId] = lastSeen
                sawNewReadState = true
            }
            if sawNewReadState { persistSeen() }

            let configuredHostIDs = Set(settings.hosts.map(\.id))
            let storedHostIDs = Set(storedHosts.map(\.id))
            let hydratable = storedSessions.filter { stored in
                configuredHostIDs.contains(stored.hostId)
                    || (configuredHostIDs.isEmpty && storedHostIDs.contains(stored.hostId))
            }
            let byHost = Dictionary(grouping: hydratable, by: \.hostId)

            var changed = false
            for host in settings.hosts {
                guard lastSessionsByHost[host.id] == nil, let stored = byHost[host.id] else { continue }
                lastSessionsByHost[host.id] = stored.map(Self.session(from:))
                changed = true
            }
            if changed { rebuildSessions() }
        } catch {
            return
        }
    }

    private func seedStoreReadStateIfNeeded(_ store: LFGStore) async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.storeReadStateSeededKey) else { return }
        do {
            let existingSessions = try await store.sessions()
            guard existingSessions.isEmpty else {
                if localStoreIsDurable { defaults.set(true, forKey: Self.storeReadStateSeededKey) }
                return
            }
        } catch {
            return
        }

        for (sessionID, messageID) in lastSeenMessageID where !sessionID.isEmpty && !messageID.isEmpty {
            do {
                if let openedAt = lastOpenedAt[sessionID] {
                    try await store.markSeen(sessionId: sessionID, lastSeenMessageId: messageID, openedAt: openedAt)
                } else {
                    try await store.markSeen(sessionId: sessionID, lastSeenMessageId: messageID)
                }
            } catch { }
        }
        if localStoreIsDurable { defaults.set(true, forKey: Self.storeReadStateSeededKey) }
    }

    private func hydrateTranscriptFromStoreIfEmpty(_ id: String) async {
        guard let store = localStore, transcripts[id]?.isEmpty ?? true else { return }
        do {
            let stored = try await store.messages(sessionId: id)
            guard !stored.isEmpty, transcripts[id]?.isEmpty ?? true else { return }
            let messages = stored.map(Self.message(from:))
            transcripts[id] = messages
            bumpTranscript(id)
            seen[id] = Set(messages.map(\.stableID))
            reconcilePending(id)
            if id == focusedID { markOpened(id) }
        } catch {
            return
        }
    }

    /// Rehydrate a stored row into a `Session` for the cold-launch snapshot.
    ///
    /// `busy` is deliberately dropped rather than restored. It is an assertion
    /// about what an agent is doing *right now*, and a row read back off disk is
    /// by definition not now — the server itself will not call a session busy
    /// unless its transcript moved in the last 12 seconds
    /// (`REST_BUSY_WINDOW_MS` in `src/sessions.ts`), so a `busy: true` that has
    /// been sitting in SQLite for a week is a claim no live source would ever
    /// make. Restoring it is how the list showed week-old sessions as Working
    /// whenever their host was unreachable at launch.
    ///
    /// Nothing is lost by dropping it: if the session really is running, the
    /// host's next successful fetch re-asserts `busy` within one poll. The
    /// unreachable-host retraction in `rebuildSessions` covers the same corpse
    /// once the host is *known* down, but it cannot cover this — for the first
    /// 30s after launch the host sits in `.unknown`/`.degraded`, where
    /// `isNotKnownDown` is still true and the retraction deliberately holds off.
    private static func session(from stored: LFGStoredSession) -> Session {
        let last: SessionMessage?
        if stored.lastMessageId != nil || stored.lastMessagePreview != nil || stored.lastMessageRole != nil || stored.lastActivityAt != nil {
            last = SessionMessage(
                id: stored.lastMessageId,
                role: stored.lastMessageRole ?? "assistant",
                kind: "text",
                text: stored.lastMessagePreview ?? "",
                ts: stored.lastActivityAt
            )
        } else {
            last = nil
        }

        return Session(
            sessionId: stored.sessionId,
            title: stored.title ?? "",
            agent: Session.normalizedAgent(stored.agent ?? "claude"),
            model: stored.model,
            cwd: stored.cwd,
            assignedUser: stored.assignedUser,
            lastActivityAt: stored.lastActivityAt,
            busy: false,
            last: last,
            closed: stored.closed
        )
    }

    private static func message(from stored: LFGStoredMessage) -> SessionMessage {
        stored.message ?? SessionMessage(
            id: stored.id,
            role: stored.role,
            kind: stored.kind,
            text: stored.text,
            ts: stored.ts
        )
    }

    private func mirrorReadState(sessionID: String, messageID: String) {
        writeThrough { store in
            try await store.markSeen(sessionId: sessionID, lastSeenMessageId: messageID)
        }
    }

    private func mirrorCursor(hostID: String, seq: Int64) {
        writeThrough { store in
            try await store.setCursor(hostId: hostID, seq: seq)
        }
    }

    private func enqueueOutboxForTransport(clientId: String, sessionId: String, hostId: String, text: String) async -> Bool {
        guard let store = localStore else { return true }
        do {
            try await store.enqueueOutbox(clientId: clientId, sessionId: sessionId, hostId: hostId, text: text)
            return true
        } catch {
            lastError = "Outbox write failed: \(error.localizedDescription)"
            return false
        }
    }

    private var outboxAttachmentRoot: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("outbox-attachments", isDirectory: true)
    }

    private func outboxAttachmentDirectory(clientId: String) -> URL? {
        outboxAttachmentRoot?.appendingPathComponent(clientId, isDirectory: true)
    }

    /// Label for a send that carried attachments but no typed text.
    private static func attachmentSummary(_ attachments: [ComposerAttachment]) -> String {
        guard let first = attachments.first else { return "📎 Attachment" }
        if attachments.count == 1 { return "📎 \(first.meta.filename)" }
        return "📎 \(first.meta.filename) +\(attachments.count - 1)"
    }

    private func persistOutboxAttachments(_ attachments: [ComposerAttachment], clientId: String) throws {
        guard !attachments.isEmpty else { return }
        guard let dir = outboxAttachmentDirectory(clientId: clientId) else {
            throw OutboxAttachmentError.supportDirectoryUnavailable
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (index, attachment) in attachments.enumerated() {
            // The sidecar's NAME carries its ordering and its original filename,
            // so there is no manifest to fall out of sync with the bytes it
            // describes. See `OutboxAttachmentNaming`.
            let name = OutboxAttachmentNaming.sidecarName(
                index: index, filename: attachment.meta.filename)
            try attachment.data.write(to: dir.appendingPathComponent(name), options: [.atomic])
        }
    }

    /// Queued sidecars in send order, each with the metadata recovered from its
    /// filename. Sidecars written by the previous build (`0.png`) still parse —
    /// messages queued offline before this upgrade must not be dropped.
    private func outboxAttachmentFiles(clientId: String) -> [(url: URL, meta: AttachmentMeta)] {
        guard let dir = outboxAttachmentDirectory(clientId: clientId),
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        let byName = Dictionary(files.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { a, _ in a })
        return OutboxAttachmentNaming.ordered(sidecarNames: Array(byName.keys))
            .compactMap { entry in
                byName[entry.name].map { (url: $0, meta: entry.meta) }
            }
    }

    private func deleteOutboxAttachments(clientId: String) {
        guard let dir = outboxAttachmentDirectory(clientId: clientId),
              FileManager.default.fileExists(atPath: dir.path) else { return }
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            Logger(subsystem: "dev.omg.lfg", category: "outbox")
                .error("delete outbox attachments failed: \(error.localizedDescription)")
        }
    }

    private func uploadOutboxAttachmentsIfNeeded(
        row: LFGOutboxRow,
        client: LFGClient
    ) async throws -> String? {
        let files = outboxAttachmentFiles(clientId: row.clientId)
        guard !files.isEmpty else { return nil }

        var paths: [String] = []
        for file in files {
            let data = try Data(contentsOf: file.url)
            let path = try await client.upload(
                row.sessionId,
                data: data,
                contentType: file.meta.contentType,
                filename: file.meta.filename
            )
            paths.append(path)
        }

        let full = try OutgoingAttachmentMessage.assemble(
            text: row.text,
            uploadedPaths: paths,
            expectedAttachmentCount: files.count
        )
        guard await enqueueOutboxForTransport(
            clientId: row.clientId,
            sessionId: row.sessionId,
            hostId: row.hostId,
            text: full
        ) else {
            throw OutboxAttachmentError.supportDirectoryUnavailable
        }

        if let loc = pendingLocation(clientId: row.clientId) {
            mutatePending(loc.sid, loc.pid) {
                $0.matchText = full
                $0.queuedOffline = false
            }
        }
        deleteOutboxAttachments(clientId: row.clientId)
        return full
    }

    private func markOutboxState(_ clientId: String, state: String) async {
        guard let store = localStore else { return }
        do { try await store.markOutbox(clientId: clientId, state: state) }
        catch {
            Logger(subsystem: "dev.omg.lfg", category: "outbox")
                .error("mark outbox failed: \(error.localizedDescription)")
        }
    }

    private func markOutboxStateEventually(_ clientId: String, state: String) {
        writeThrough { store in
            try await store.markOutbox(clientId: clientId, state: state)
        }
    }

    /// Retire the durable outbox row behind an optimistic send whose turn is now
    /// provably in the transcript.
    ///
    /// Reconciliation used to drop only the in-memory row. The outbox entry
    /// stayed — `retryableOutbox()` returns everything not `delivered`, and the
    /// happy path leaves a sent row at `sent` until a `delivered` queue ack
    /// arrives — so a send whose ack was missed (the phone was asleep, the
    /// journal cursor had moved on) came back on every cold launch as a restored
    /// bubble AND was re-POSTed, with nothing but the text match keeping it off
    /// screen. That match runs against a transcript that has to load first, and
    /// against a window that can miss an old turn entirely, so the row read as
    /// stuck at the bottom of the session for days. A row proven landed is
    /// finished: delete it, or it resurrects forever.
    private func retireOutbox(_ pending: PendingSend) {
        guard let clientId = pending.clientId else { return }
        deleteOutboxAttachments(clientId: clientId)
        writeThrough { store in
            try await store.deleteOutbox(clientId: clientId)
        }
    }

    private func deleteOutbox(_ clientId: String) async {
        deleteOutboxAttachments(clientId: clientId)
        guard let store = localStore else { return }
        do { try await store.deleteOutbox(clientId: clientId) }
        catch {
            Logger(subsystem: "dev.omg.lfg", category: "outbox")
                .error("delete outbox failed: \(error.localizedDescription)")
        }
    }

    private func pendingLocation(clientId: String, preferredSid: String? = nil) -> (sid: String, pid: String)? {
        let matches: (PendingSend) -> Bool = { pending in
            pending.clientId == clientId || pending.id == clientId
        }
        if let preferredSid,
           let pending = pendingSends[preferredSid]?.first(where: matches) {
            return (preferredSid, pending.id)
        }
        for (sid, pending) in pendingSends {
            if let match = pending.first(where: matches) {
                return (sid, match.id)
            }
        }
        return nil
    }

    private func hasPendingSend(clientId: String) -> Bool {
        pendingLocation(clientId: clientId) != nil
    }

    private func appendPendingFromOutbox(_ row: LFGOutboxRow, failed: Bool = false) {
        guard !hasPendingSend(clientId: row.clientId) else { return }
        let hasAttachmentSidecars = !outboxAttachmentFiles(clientId: row.clientId).isEmpty
        pendingSends[row.sessionId, default: []].append(
            PendingSend(
                id: row.clientId,
                clientId: row.clientId,
                displayText: row.text.isEmpty && hasAttachmentSidecars ? "📎 Attachment" : row.text,
                matchText: row.text,
                ts: row.createdAt,
                failed: failed,
                queuedOffline: hasAttachmentSidecars && !failed,
                // Only a row the host actually acked (`sent`) may render as a
                // bubble; anything still waiting on transport — or failed —
                // is restored into the pending bar, same as when it was typed.
                showSent: row.state == "sent" && !failed,
                confirmed: row.state == "sent" || failed
            )
        )
    }

    /// Hand a message back to the user: red bubble, Retry button, and — because
    /// this is the terminal outcome — one banner.
    ///
    /// Every path that gives up on a send funnels through here, which is what
    /// makes "banners are for terminal outcomes only" true by construction
    /// rather than by remembering. The re-queued path in `settleSendFailure`
    /// deliberately does NOT call this: that message is still going, and the
    /// queued bubble already says so. See `SendFailurePolicy`.
    private func markPendingFailed(clientId: String) {
        guard let location = pendingLocation(clientId: clientId) else { return }
        let terminal = SendFailurePendingState.resolve(.failed)
        mutatePending(location.sid, location.pid) {
            $0.failed = terminal.failed
            $0.queuedOffline = terminal.queuedOffline
        }
        // No banner (S2, board `s2-queued-failed`): the strip row's "Not sent"
        // is the one signal, and Eugene asked for no failure reason. The old
        // banner showed only while this same failed row was on screen.
    }

    private func replayPendingOutboxOnStart() async {
        guard let store = localStore else { return }
        let rows: [LFGOutboxRow]
        do {
            // `retryableOutbox`, not `pendingOutbox`: a row marked `failed` by a
            // previous attempt must still be restored here, or the bubble simply
            // doesn't come back and the message is gone with no trace in the UI.
            rows = try await store.retryableOutbox()
        } catch {
            Logger(subsystem: "dev.omg.lfg", category: "outbox")
                .error("pending outbox fetch failed: \(error.localizedDescription)")
            return
        }

        let now = Date().timeIntervalSince1970 * 1000
        for row in rows {
            #if DEBUG
            // Rows a fixture session left behind are noise: drop them.
            if row.sessionId.hasPrefix("s2fx-") {
                await deleteOutbox(row.clientId)
                continue
            }
            #endif
            if hasPendingSend(clientId: row.clientId) { continue }
            if replayingOutbox.contains(row.clientId) { continue }

            switch await outboxDecision(for: row, store: store) {
            case .retire, .prune:
                // Either proven landed, or too old for anyone to act on. Both
                // end the same way — the row and its sidecars go, and NOTHING
                // is shown. No bubble, no banner. This is the exit the old code
                // never had: a past-cap row was resurrected as a red "Not sent"
                // every single launch, for messages a later retry had already
                // delivered.
                await deleteOutbox(row.clientId)
            case .surface:
                // Terminal but recent: the user should see it and be able to
                // retry. Sidecars go because the row will not be replayed
                // automatically again.
                //
                // Deliberately NOT writing the row's state: `markOutbox` sets
                // `updatedAt = now`, which reset the age that every cap check
                // reads and re-armed the reachable-host drain. The row is
                // already `failed` on disk; saying so again costs its age.
                appendPendingFromOutbox(row, failed: true)
                deleteOutboxAttachments(clientId: row.clientId)
            case .retry:
                replayingOutbox.insert(row.clientId)
                await retryOutboxRow(row)
                replayingOutbox.remove(row.clientId)
            }
        }
    }

    /// The one decision point for every consumer of `retryableOutbox()`.
    ///
    /// There are two of them — the launch replay and the host-became-reachable
    /// drain — and they MUST agree. They did not: the launch path applied the
    /// policy while the drain kept its own ad-hoc cap check, so a stale row
    /// surfaced at launch and was then auto-re-POSTed the moment its host
    /// answered. Anything reading `retryableOutbox()` goes through here.
    ///
    /// Age is measured from `createdAt`, never `updatedAt` — see
    /// `OutboxResurrectionPolicy.decide`.
    private func outboxDecision(for row: LFGOutboxRow, store: LFGStore) async -> OutboxResurrection {
        OutboxResurrectionPolicy.decide(
            ageMs: Date().timeIntervalSince1970 * 1000 - row.createdAt,
            deliveredInTranscript: await outboxRowAlreadyDelivered(row, store: store)
        )
    }

    /// **The invariant.** Every POST that could resend a durable outbox row asks
    /// this first, and a `false` means the send does not happen — whoever the
    /// caller is.
    ///
    /// Call-site gating failed twice in the field. Both times the policy was
    /// right and applied everywhere we had enumerated; both times a path outside
    /// that enumeration posted the row anyway. The last one was
    /// `resendFailedSends`, the recovered-host sweep, which resends through
    /// `retryPending` — the manual Retry button's function — and therefore never
    /// touched `retryOutboxRow` or any outbox gate. On a cold launch with a live
    /// host it fires against exactly the bubbles that `.surface` had just
    /// created, so the surfacing branch was feeding its own bypass.
    ///
    /// Enforcing here instead makes a *new* caller safe by default. Anything
    /// that isn't an outbox-backed send (a fresh compose, a placeholder create)
    /// has no row and passes straight through.
    private func outboxSendPermitted(
        clientId: String?,
        trigger: OutboxSendTrigger
    ) async -> Bool {
        guard let clientId, let store = localStore else { return true }
        // `try?` flattens the accessor's own `LFGOutboxRow?`, so this one bind
        // covers both "read failed" and "no such row" — and both mean the same
        // thing here: not an outbox-backed send, let it through.
        guard let row = try? await store.outbox(clientId: clientId) else { return true }

        let decision = await outboxDecision(for: row, store: store)
        if OutboxSendGate.permits(decision, trigger: trigger) { return true }

        Logger(subsystem: "dev.omg.lfg", category: "outbox").notice(
            "refused \(trigger == .automatic ? "automatic" : "manual", privacy: .public) send of \(clientId, privacy: .public): decision=\(String(describing: decision), privacy: .public)")

        // A refusal for `.retire` means the turn is already in the transcript.
        // Drop the row so the refusal isn't silent — otherwise a manual Retry
        // would look like it did nothing at all.
        if decision == .retire { await deleteOutbox(clientId) }
        return false
    }

    /// Whether an outbox row's text is already in the session's transcript.
    ///
    /// Reads the PERSISTED transcript rather than `transcripts[...]`: this runs
    /// at launch, before any session has been opened, so the in-memory copy is
    /// empty and every row would look undelivered — which is exactly how these
    /// rows survived. Matching is by text, so a send that landed under a
    /// different `clientId` (the retry minted its own) still resolves.
    private func outboxRowAlreadyDelivered(_ row: LFGOutboxRow, store: LFGStore) async -> Bool {
        let stored: [LFGStoredMessage]
        do { stored = try await store.messages(sessionId: row.sessionId) }
        catch { return false }   // cannot prove delivery; fall through to age rules
        guard !stored.isEmpty else { return false }
        return OptimisticSendReconciliation.containsMatchingUserTurn(
            matchText: row.text,
            sentAt: row.updatedAt,
            in: stored.map(Self.message(from:)),
            searchLimit: OutboxResurrectionPolicy.resurrectionSearchLimit
        )
    }

    /// Replay this host's still-unsent outbox rows now that it is reachable again.
    ///
    /// Includes rows a previous attempt marked `failed`. This is the drain that
    /// actually runs in the field — the `HostLink` flips a host live within its
    /// ≤30s backoff, which is almost always *between* 60s poll ticks, so
    /// `performRefresh`'s own `recoveredHosts` sweep (the only other thing that
    /// retries failed rows) sees `healthBefore` already live and does nothing.
    /// If this path skipped `failed`, a row that burned on one bad attempt would
    /// never be retried by anything.
    private func replayPendingOutbox(forHost hostId: String) async {
        guard let store = localStore else { return }
        let rows = ((try? await store.retryableOutbox()) ?? []).filter { $0.hostId == hostId }
        for row in rows where !replayingOutbox.contains(row.clientId) {
            // Same decision as the launch path, from the same helper. This used
            // to be its own cap check against `updatedAt`, which a failure
            // state-write resets to now — so a 3-day-old row read as fresh and
            // was re-POSTed as soon as the host answered, delivering a stale
            // instruction days late. That is the hazard the cap exists for.
            switch await outboxDecision(for: row, store: store) {
            case .retire, .prune:
                await deleteOutbox(row.clientId)
            case .surface:
                // Past the cap: it keeps its bubble and its Retry button, and
                // the user decides. Nothing is sent, and nothing is written to
                // the row — a state write here would reset its age and re-arm
                // this very path on the next reconnect.
                continue
            case .retry:
                replayingOutbox.insert(row.clientId)
                // Clear the "queued offline" / failed chrome on the existing bubble;
                // retryOutboxRow reconciles it to sent/confirmed from here.
                if let loc = pendingLocation(clientId: row.clientId) {
                    mutatePending(loc.sid, loc.pid) { $0.queuedOffline = false; $0.failed = false }
                }
                await retryOutboxRow(row)
                replayingOutbox.remove(row.clientId)
            }
        }
    }

    private func retryOutboxRow(
        _ row: LFGOutboxRow,
        trigger: OutboxSendTrigger = .automatic
    ) async {
        // Boundary check. The callers already decided, but this is the POST and
        // the POST owns the invariant — see `outboxSendPermitted`.
        guard await outboxSendPermitted(clientId: row.clientId, trigger: trigger) else { return }
        appendPendingFromOutbox(row)
        guard let host = settings.hosts.first(where: { $0.id == row.hostId }),
              let client = settings.client(for: host) else {
            markPendingFailed(clientId: row.clientId)
            await markOutboxState(row.clientId, state: "failed")
            return
        }

        do {
            let sendText = try await uploadOutboxAttachmentsIfNeeded(row: row, client: client) ?? row.text
            guard await enqueueOutboxForTransport(
                clientId: row.clientId,
                sessionId: row.sessionId,
                hostId: row.hostId,
                text: sendText
            ) else {
                markPendingFailed(clientId: row.clientId)
                return
            }

            let req = try client.sendMessageRequest(row.sessionId, text: sendText, clientId: row.clientId)
            let respData = try await BackgroundSender.shared.post(req, label: row.clientId)
            let resp = LFGClient.decodeSendResponse(respData)
            await markOutboxState(row.clientId, state: "sent")
            applyResume(from: row.sessionId, resp, on: row.hostId)
            let eff = (resp.resumed == true ? resp.sessionId : nil) ?? row.sessionId
            mutatePending(eff, row.clientId) {
                $0.matchText = sendText
                $0.failed = false
                $0.queuedOffline = false
                $0.confirmed = true
                if let qid = resp.msg?.id { $0.serverQueueID = qid }
            }
            await refresh()
            reconcilePending(eff)
        } catch {
            // No banner here. A drain attempt throwing is routine — the cold
            // first packets of a foreground tailnet path do it constantly — and
            // `settleSendFailure` usually re-queues the row, so announcing every
            // attempt produced a banner for a message that sent fine on the next
            // pass. It owns the messaging, and only for the terminal branch.
            await settleSendFailure(clientId: row.clientId, hostId: row.hostId,
                                    evidence: .from(error))
        }
    }

    /// Record the outcome of a send that threw — as either "still queued" or
    /// "failed", which are very different promises to the user.
    ///
    /// `failed` is terminal-ish: it paints the red bubble and hands the message
    /// back to the human ("Retry"). That is only honest when the HOST answered
    /// and the message is what went wrong. A throw against a host that is itself
    /// unreachable says nothing about the message — it is exactly the state the
    /// composer would have queued it in had the user typed it a second later, so
    /// keep it queued and let the reconnect drain own it. Without this, any
    /// replay that raced a cold path (the drain fires on the FIRST byte from a
    /// host, and a foreground tailnet path routinely drops its first packets)
    /// silently converted "will send when reachable" into "needs a manual tap".
    ///
    /// Attachments take the same branch regardless: their bytes are still on
    /// disk as sidecars, so the send is genuinely replayable no matter why it
    /// threw, and burning the row would strand the sidecars too.
    private func settleSendFailure(
        clientId: String,
        hostId: String?,
        evidence: SendFailureEvidence
    ) async {
        let hostStillDown = hostId.map { !(hostStateByHost[$0]?.isLive ?? false) } ?? false
        let hasAttachments = !outboxAttachmentFiles(clientId: clientId).isEmpty
        let outcome = SendTerminalityPolicy.classify(
            evidence: evidence,
            hostStillDown: hostStillDown,
            hasAttachments: hasAttachments
        )
        switch outcome {
        case .terminal:
            // The host answered, or the request could never have gone out.
            // `markPendingFailed` raises the one banner.
            markPendingFailed(clientId: clientId)
            await markOutboxState(clientId, state: "failed")
            return
        case .confirming:
            // The bytes went out and we stopped listening. Say nothing yet —
            // go find out whether it landed.
            confirmAmbiguousSend(clientId: clientId)
            return
        case .requeue:
            break
        }
        if let loc = pendingLocation(clientId: clientId) {
            mutatePending(loc.sid, loc.pid) {
                $0.failed = false
                $0.queuedOffline = true
                $0.confirmed = false
                $0.showSent = false
            }
        }
        // Re-arm the row so the next drain picks it up as pending rather than
        // leaving whatever state the attempt wrote.
        await markOutboxState(clientId, state: "pending")
    }

    /// Confirming probes in flight, keyed by clientId.
    private var deliveryConfirmations: [String: Task<Void, Never>] = [:]

    /// The message may already be delivered. Show nothing alarming, and go ask
    /// the host before saying otherwise.
    ///
    /// This closes the last mechanism behind "Not sent" on a send that visibly
    /// worked. On a cold tunnel the POST times out **after** the request bytes
    /// went out; the server processes it normally; the old code saw a reachable
    /// host, called it terminal, and fired the banner — and seconds later the
    /// turn arrived over SSE and `reconcilePending` quietly cleared the bubble.
    /// The bubble self-healed; the banner the user had already read did not.
    ///
    /// So terminality now waits for evidence. The bubble holds its in-flight
    /// presentation (no red, no Retry, no banner) for a bounded window while we
    /// look for the turn.
    private func confirmAmbiguousSend(clientId: String) {
        guard deliveryConfirmations[clientId] == nil else { return }
        if let loc = pendingLocation(clientId: clientId) {
            mutatePending(loc.sid, loc.pid) {
                $0.failed = false
                $0.queuedOffline = false
                $0.confirmed = false
                $0.showSent = false
                $0.failureReason = nil
            }
        }
        // Hold the reconnect drain off this row for the window. It is `pending`
        // on disk and a host link coming up mid-confirm would re-POST it — and
        // the whole premise here is that the first attempt may have LANDED, so
        // that re-POST duplicates the message in the conversation.
        replayingOutbox.insert(clientId)

        deliveryConfirmations[clientId] = Task { [weak self] in
            defer {
                self?.replayingOutbox.remove(clientId)
                self?.deliveryConfirmations[clientId] = nil
            }
            var probesCompleted = 0
            var landed = false
            while true {
                guard let self else { return }
                switch DeliveryConfirmationPolicy.next(
                    probesCompleted: probesCompleted,
                    foundDelivered: landed
                ) {
                case .resolveDelivered:
                    await self.resolveConfirmedDelivery(clientId: clientId)
                    return
                case .declareTerminal:
                    // The window closed with no sign of it. NOW the banner is
                    // honest — and it is still exactly one.
                    self.markPendingFailed(clientId: clientId)
                    await self.markOutboxState(clientId, state: "failed")
                    return
                case .probeAgain(let afterMs):
                    try? await Task.sleep(for: .milliseconds(Int(afterMs)))
                    if Task.isCancelled { return }
                    // The ordinary happy path lands here: SSE delivered the turn
                    // and `reconcilePending` already retired the row. Nothing to
                    // resolve, nothing to announce.
                    guard self.pendingLocation(clientId: clientId) != nil else { return }
                    landed = await self.ambiguousSendLanded(clientId: clientId)
                    if !landed { probesCompleted += 1 }
                }
            }
        }
    }

    /// Did the host take this message after all?
    ///
    /// Two independent proofs, either sufficient. The **queue** is the stronger
    /// and earlier one: an entry means the host has custody even though the
    /// agent hasn't run the turn yet, which is the common shape when the send
    /// raced a busy session. The **transcript** covers the case where it ran
    /// immediately and the queue entry is already gone.
    private func ambiguousSendLanded(clientId: String) async -> Bool {
        guard let loc = pendingLocation(clientId: clientId),
              let pending = pendingSends[loc.sid]?.first(where: { $0.id == loc.pid })
        else { return true }
        guard let client = client(forSession: loc.sid) else { return false }

        if let q = try? await client.queue(loc.sid) {
            queues[loc.sid] = q
            if OptimisticSendReconciliation.matchingQueueItem(
                matchText: pending.matchText, in: q) != nil { return true }
        }
        guard let msgs = try? await client.messages(loc.sid, limit: 60) else { return false }
        return OptimisticSendReconciliation.containsMatchingUserTurn(
            matchText: pending.matchText,
            sentAt: pending.ts,
            in: msgs)
    }

    /// It landed. Retire the failure that never was.
    private func resolveConfirmedDelivery(clientId: String) async {
        await markOutboxState(clientId, state: "sent")
        guard let loc = pendingLocation(clientId: clientId) else { return }
        mutatePending(loc.sid, loc.pid) {
            $0.failed = false
            $0.queuedOffline = false
            $0.failureReason = nil
            $0.confirmed = true
        }
        // Pull the turn in so the optimistic row is replaced by the real one
        // rather than sitting confirmed-but-unmatched.
        loadHistory(loc.sid)
    }

    private func persistCursor(_ cursor: Int64, for host: Host) {
        UserDefaults.standard.set(String(cursor), forKey: HostLinkPolicy.cursorKey(forHostURL: host.id))
        mirrorCursor(hostID: host.id, seq: cursor)
    }

    /// Called when the host list changes. NOT a teardown: only links for
    /// added/removed/edited hosts are touched — editing one host in Settings
    /// must never drop the other host's live stream (Phase 1 SC6). Per-session
    /// state for removed hosts falls out on the next rebuild (it filters by the
    /// configured host set).
    func reconnect() {
        syncLinks()
        usage = nil; repos = []; users = []; metadataLoaded = false
        Task { await refresh() }
    }

    /// Diff configured hosts against running links; start/stop only the delta.
    private func syncLinks() {
        let hosts = settings.hosts
        let ids = Set(hosts.map(\.id))
        for (id, link) in links where !ids.contains(id) {
            flushCatchUpBuffer(for: id)
            link.stop()
            links[id] = nil
            hostStateByHost[id] = nil
            catchUpBuffers[id] = nil
            bannerRecheck[id]?.cancel(); bannerRecheck[id] = nil
        }
        for host in hosts {
            guard links[host.id] == nil, let client = settings.client(for: host) else { continue }
            let link = HostLink(host: host, client: client, localStore: localStore)
            let hid = host.id
            link.onEvent = { [weak self] ev in self?.ingest(ev, from: hid) }
            link.onResyncNeeded = { [weak self] in
                Task { [weak self] in await self?.refresh() }
            }
            link.onStateChange = { [weak self] in self?.linkStateChanged(hid) }
            // The link's health reports. Without this the whole state machine is
            // inert — every host sits at .unknown, the banner never appears, and
            // isLive is permanently false. It type-checks fine either way, so it
            // is covered by a test rather than trusted to review.
            link.onSignal = { [weak self] sig in self?.signal(hid, sig) }
            links[hid] = link
            link.start()
            linkStateChanged(hid)
        }
        if networkPathSatisfied == false {
            markNoNetwork(hostIds: hosts.map(\.id), now: Date())
        }
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isSatisfied = path.status == .satisfied
            // Log EVERY update, including ones that don't change satisfaction.
            // On cellular the interesting events are often interface changes at
            // constant satisfaction (5G↔LTE, Wi-Fi→cellular handoff, the VPN
            // tunnel re-attaching) — those move the local endpoint and kill
            // sockets while `status` never flinches, so a satisfaction-only log
            // would show a clean path either side of an unexplained drop.
            ConnectionLog.shared.log(.path, Self.describe(path))
            Task { @MainActor [weak self] in
                self?.networkPathChanged(isSatisfied: isSatisfied)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: pathMonitorQueue)
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
        networkPathSatisfied = nil
    }

    /// Everything `NWPath` knows, in one line. Interfaces and the
    /// expensive/constrained flags are what identify the radio the phone is
    /// actually on; without them a cellular timeline is indistinguishable from
    /// a Wi-Fi one, which is the whole question.
    /// `nonisolated`: this runs on the path-monitor queue, inside
    /// `pathUpdateHandler`, before anything hops to the main actor. Logging the
    /// raw path there rather than after the hop is deliberate — the hop is
    /// exactly what a suspended process delays, so a main-actor-only record
    /// would lose the timing of the event we care most about.
    nonisolated private static func describe(_ path: NWPath) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "satisfied"
        case .unsatisfied: status = "UNSATISFIED"
        case .requiresConnection: status = "requiresConnection"
        @unknown default: status = "unknown"
        }
        let ifaces = path.availableInterfaces.map { iface -> String in
            switch iface.type {
            case .wifi: return "wifi"
            case .cellular: return "cellular"
            case .wiredEthernet: return "wired"
            case .loopback: return "loopback"
            case .other: return "other(\(iface.name))"   // Tailscale's utun lands here
            @unknown default: return "unknown"
            }
        }
        var parts = ["path=\(status)",
                     "ifaces=\(ifaces.isEmpty ? "none" : ifaces.joined(separator: ","))"]
        if path.isExpensive { parts.append("expensive") }
        if path.isConstrained { parts.append("constrained(LowDataMode)") }
        parts.append("v4=\(path.supportsIPv4) v6=\(path.supportsIPv6)")
        if let reason = path.unsatisfiedReason as NWPath.UnsatisfiedReason?,
           path.status != .satisfied {
            parts.append("why=\(reason)")
        }
        return parts.joined(separator: " ")
    }

    private func networkPathChanged(isSatisfied: Bool) {
        let previous = networkPathSatisfied
        guard previous != isSatisfied else { return }
        networkPathSatisfied = isSatisfied
        if isSatisfied {
            if previous == false {
                // The device has a path again. That is not evidence any host is
                // up, so hosts go to neutral, not healthy — the links' own
                // bytes are what promote them back to live.
                for id in settings.hosts.map(\.id) { signal(id, .networkRestored) }
                // `resumeNow`, NOT `retryNow`. A path change moves the local
                // endpoint, so a stream that still reads `.live` is holding a
                // dead socket — and `retryNow` explicitly refuses to touch
                // those ("do not churn a healthy stream"), leaving the 18s
                // URLSession idle timeout / 20s stale watchdog to notice. That
                // was ~20s of dead air on every cellular handover, and exactly
                // zero cost on LAN, where the path never changes. `resumeNow`
                // checks stream FRESHNESS instead of state, so a genuinely live
                // stream is still left alone.
                for link in links.values { link.resumeNow(cause: "path-restored") }
            }
        } else {
            markNoNetwork(hostIds: settings.hosts.map(\.id), now: Date())
        }
    }

    private func markNoNetwork(hostIds: [String], now: Date) {
        for hostId in hostIds { signal(hostId, .networkLost, now: now) }
    }

    /// Live events from a host link. Same reducer as always (`apply`), plus:
    /// an event referencing a session we don't know yet means the 60s reconcile
    /// is behind reality (session just created / transferred here) — pull the
    /// list forward now, throttled.
    private func ingest(_ ev: LiveEvent, from hostId: String) {
        if links[hostId]?.state == .catchingUp {
            catchUpBuffers[hostId, default: []].append(ev)
            if (catchUpBuffers[hostId]?.count ?? 0) > Self.catchUpBufferLimit {
                flushCatchUpBuffer(for: hostId)
            }
            return
        }
        applyIngested(ev)
    }

    private func flushCatchUpBuffer(for hostId: String) {
        guard let buffered = catchUpBuffers.removeValue(forKey: hostId), !buffered.isEmpty else { return }
        for ev in buffered { applyIngested(ev) }
    }

    private func applyIngested(_ ev: LiveEvent) {
        // Any session-scoped event can be the first sign of a new session: one
        // that asks a question at once emits busy and prompt, and no message
        // until answered. The policy bounds the tries for an id that stays
        // unknown (a hidden child agent, a host that lists it late).
        if let sid = UnknownSessionRefresh.sessionId(of: ev) {
            if session(sid) != nil {
                unknownSessionPolicy.forget(sid)
            } else if unknownSessionPolicy.shouldRefresh(
                for: sid, known: false, inFlight: unknownSessionRefresh != nil, now: Date()
            ) {
                unknownSessionRefresh = Task { [weak self] in
                    await self?.refreshSessionMembership()
                    self?.unknownSessionRefresh = nil
                }
            }
        }
        apply(ev)
    }

    /// Discover new live rows without joining the slow full refresh. Terminal
    /// archive enumeration can still be pending when a chat is created; it must
    /// not keep the new durable session out of the shared Sessions list.
    func refreshSessionMembership() async {
        let policy = probePolicy
        await fetchSessionsStreaming(settings.hosts, timeout: { [weak self] host in
            policy.pollTimeout(for: self?.links[host.id]?.pathQuality ?? PathQuality())
        }) { [weak self] result in
            guard let self else { return }
            self.applyHostFetch(result)
            self.rebuildSessions()
        }
    }

    /// Link state → per-host reachability. Bytes received by a link
    /// (`.catchingUp`/`.live` with no outstanding link failure) are evidence of
    /// health; a fresh `.connecting` link is neutral. Sustained failure is timed
    /// by the state's own clock, so background teardown/foreground rebuild cannot
    /// reset it. The 60s REST reconcile feeds the same reducer through
    /// `applyHostFetch`; both sources converge on one value.
    ///
    /// The sustained-failure flip cannot wait for the NEXT state-change
    /// callback: during a black-holed stall those only arrive once per
    /// watchdog cycle (~20-25s), so the 30s threshold would be crossed silently
    /// and the banner could lag by most of a minute (caught live in the Phase 1
    /// gate test). While unhealthy-but-graced, a re-check is scheduled for the
    /// exact moment the grace expires.
    /// The ONE place a host's health changes. Every source — link signals, the
    /// REST reconcile, the network path monitor — folds through here, so there is
    /// exactly one reducer and one clock rather than a set of writers that must
    /// agree with each other.
    /// Internal (not private) so `LFGTests` can drive it.
    func signal(_ hostId: String, _ sig: HostSignal, now: Date = Date()) {
        let previous = hostStateByHost[hostId] ?? .unknown
        let next = HostStateMachine.reduce(previous, sig, now: now)
        // Log the transition, not just the signal: the reducer is where a
        // reported symptom ("it said offline") becomes a decision we can argue
        // about, and the causing signal is the half that was never recoverable
        // after the fact.
        if HostStateMachine.settle(next, now: now) != HostStateMachine.settle(previous, now: now) {
            ConnectionLog.shared.log(.state,
                "\(describe(previous)) -> \(describe(HostStateMachine.settle(next, now: now))) via \(describe(sig))",
                host: hostLabel(hostId), at: now)
        }
        setHostState(hostId, next, now: now)
    }

    /// Compact state rendering for the log — the associated `Date`s would push
    /// every line off a phone screen and the elapsed time is already implied by
    /// the entry's own timestamp.
    private func describe(_ s: HostState) -> String {
        switch s {
        case .unknown: return "unknown"
        case .connecting: return "connecting"
        case .live: return "live"
        case .degraded(_, let r): return "degraded(\(r))"
        case .offline(_, let r): return "OFFLINE(\(r))"
        case .noNetwork: return "noNetwork"
        case .noNetworkSustained: return "NO-NETWORK-SUSTAINED"
        }
    }

    private func describe(_ sig: HostSignal) -> String {
        switch sig {
        case .connecting: return "connecting"
        case .receiving: return "receiving"
        case .failed(let r): return "failed(\(r))"
        case .stopped: return "stopped"
        case .probeSucceeded: return "probeSucceeded"
        case .probeFailed(let r): return "probeFailed(\(r))"
        case .networkLost: return "networkLost"
        case .networkRestored: return "networkRestored"
        case .foregrounded: return "foregrounded"
        }
    }

    /// `logLabel`, not `label`: display names change under us (resolved from
    /// `/api/info`, or edited by the user), and a timeline that calls one
    /// machine two different names cannot be correlated.
    private func hostLabel(_ hostId: String) -> String {
        settings.hosts.first { $0.id == hostId }?.logLabel ?? hostId
    }

    private func setHostState(_ hostId: String, _ state: HostState, now: Date = Date()) {
        let settled = HostStateMachine.settle(state, now: now)
        let wasLive = hostStateByHost[hostId]?.isLive == true
        let changed = hostStateByHost[hostId] != settled
        guard changed || bannerRecheck[hostId] == nil else { return }
        // Write only a real change. `.receiving` arrives with EVERY stream
        // element, and a dictionary subscript write notifies observers even when
        // the value is identical (plain property sets are skipped; subscripts
        // are not). Every list row, the headers, RootView and the open session
        // read host health, so an unconditional write redrew the whole UI once
        // per event — with many sessions running, a full core, and the reason
        // scrolling stuttered. `.claude/feature/live-session-scroll-perf.md`.
        if changed { hostStateByHost[hostId] = settled }

        // The degraded -> offline promotion is driven by elapsed time, not by a
        // signal, so schedule the exact moment it becomes due. The *decision*
        // stays in HostStateMachine; this only wakes it up.
        bannerRecheck[hostId]?.cancel(); bannerRecheck[hostId] = nil
        if let due = HostStateMachine.timeUntilOffline(settled, now: now) {
            bannerRecheck[hostId] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(due + 0.5, 0.5)))
                guard !Task.isCancelled else { return }
                guard let self else { return }
                self.bannerRecheck[hostId] = nil
                if let current = self.hostStateByHost[hostId] {
                    self.setHostState(hostId, current)
                }
            }
        }

        if settled.isLive {
            // Whichever writer got here first (REST probe or link bytes), the
            // fleet being healthy ends the "Reconnecting…" state immediately — the
            // burst task itself may still be asleep between probes.
            if allHostsReachable { isReconnecting = false }
            if !wasLive {
                Task { await self.replayPendingOutbox(forHost: hostId) }
                Task { await self.replayDeferredSourceCloses(forHost: hostId) }
            }
        }
        recomputeFleetState()
    }

    /// Close only the original host's copy. Keep its suppression until the
    /// host confirms disappearance, including across an app restart.
    private func replayDeferredSourceCloses(forHost hostId: String) async {
        // Serialize sweeps rather than dropping a request behind an older one:
        // that sweep may have skipped a session whose move was still in flight.
        while let task = deferredSourceCloseTasks[hostId] {
            await task.value
            if deferredSourceCloseTasks[hostId] == task { deferredSourceCloseTasks[hostId] = nil }
        }
        guard (deferredSourceCloses.byHost[hostId] ?? []).contains(where: {
            !transferringSessionIds.contains($0)
        }) else { return }
        let task = Task { await self.performDeferredSourceCloses(forHost: hostId) }
        deferredSourceCloseTasks[hostId] = task
        await task.value
        if deferredSourceCloseTasks[hostId] == task { deferredSourceCloseTasks[hostId] = nil }
    }

    private func performDeferredSourceCloses(forHost hostId: String) async {
        let owed = deferredSourceCloses.byHost[hostId] ?? []
        guard !owed.isEmpty,
              let host = settings.hosts.first(where: { $0.id == hostId }),
              let client = settings.client(for: host) else { return }
        for sid in owed {
            // A move back to this host must finish before cleanup can touch it.
            guard !transferringSessionIds.contains(sid),
                  deferredSourceCloses.byHost[hostId]?.contains(sid) == true else { continue }
            do {
                try await client.close(sid)
                var gone = false
                for _ in 0..<8 {
                    try await Task.sleep(for: .milliseconds(400))
                    if !(try await client.sessions()).contains(where: { $0.sessionId == sid }) {
                        gone = true
                        break
                    }
                }
                guard gone else { continue }
                transferSnapshotFence.record(hosts: [hostId], at: Date())
                lastSessionsByHost[hostId]?.removeAll { $0.sessionId == sid }
                let rows = lastSessionsByHost[hostId] ?? []
                writeThrough { try await $0.replaceSessions(rows, hostId: hostId) }
                deferredSourceCloses.remove(host: hostId, session: sid)
                ConnectionLog.shared.log(.state, "closed orphaned source copy \(sid.prefix(8)) after transfer",
                                         host: host.label)
            } catch {
                ConnectionLog.shared.log(.state, "deferred close of \(sid.prefix(8)) failed: \(error.localizedDescription)",
                                         host: host.label)
            }
        }
        await refresh()
    }

    private func recomputeFleetState() {
        let next = HostStateMachine.aggregate(hostIds: settings.hosts.map(\.id),
                                              states: hostStateByHost)
        if next != fleetState { fleetState = next }
    }

    /// A link changed state. The link draws no conclusion; it only flushes the
    /// catch-up buffer here. Health arrives separately via `onSignal`.
    private func linkStateChanged(_ hostId: String) {
        guard let link = links[hostId] else { return }
        if link.state != .catchingUp {
            flushCatchUpBuffer(for: hostId)
        }
    }

    /// Backgrounding: hold every link open through a short grace window under a
    /// background-task assertion, so flipping to another app and straight back
    /// never drops a stream. Past the grace (or on assertion expiry) tear down;
    /// the cursor makes the eventual foreground reconnect lossless anyway.
    func enterBackground() {
        guard backgroundStopTask == nil else { return }
        backgroundedAt = Date()
        ConnectionLog.shared.log(.lifecycle, "background — holding links for 25s grace")
        // Get everything on disk NOW. Past the grace window iOS may suspend or
        // kill us without another chance to write, and the minutes either side
        // of that are precisely the window a cellular investigation needs.
        ConnectionLog.shared.flush()
        let app = UIApplication.shared
        lingerAssertion = app.beginBackgroundTask(withName: "lfg.linger") { [weak self] in
            // iOS calls this on the main thread and requires the assertion to
            // be ended SYNCHRONOUSLY. The old Task { @MainActor } hop could
            // miss the deadline whenever the main actor was busy, and
            // RunningBoard kills the process for an unexpired assertion —
            // reads as a background crash. assumeIsolated (legal: main
            // thread) keeps the whole path synchronous, and cancelling the
            // sleeper here prevents it from double-ending the assertion.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backgroundStopTask?.cancel()
                self.backgroundStopTask = nil
                self.stop()
                self.endLingerAssertion()
            }
        }
        backgroundStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled else {
                self?.endLingerAssertion()
                return
            }
            self?.backgroundStopTask = nil
            self?.stop()
            self?.endLingerAssertion()
        }
    }

    /// End the linger assertion exactly once, whichever of the three racing
    /// paths gets here first.
    private func endLingerAssertion() {
        guard lingerAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lingerAssertion)
        lingerAssertion = .invalid
    }

    /// Foregrounding: cancel any pending teardown, restart links (cursor resume
    /// makes this one cheap round-trip per host), and reconcile immediately.
    ///
    /// Everything here exists to make "open the app" mean "be connected now":
    /// the failure counts are cleared so the probe policy can't cold-skip a host
    /// that has been unreachable for a while, each link is kicked out of any
    /// remaining back-off (and redialed if its stream went quiet across the
    /// suspension), and `start()` runs the reconnect burst rather than leaving
    /// recovery to the 60s tick.
    func enterForeground() {
        let away = backgroundedAt.map { Date().timeIntervalSince($0) }
        ConnectionLog.shared.log(.lifecycle, away.map {
            String(format: "foreground after %.0fs backgrounded", $0)
        } ?? "foreground")
        backgroundedAt = nil

        start()
        failuresByHost.removeAll()
        // Discard any `noNetwork` verdict measured before the suspension. iOS
        // tears the network path down for a suspended process on cellular, so
        // that verdict describes a radio state from minutes ago — and it used to
        // survive into the first frame after reopening and paint "No network
        // connection" over a working connection. This is the "especially when I
        // leave the app and come back" half of the cellular report. Host-health
        // states are deliberately left alone: a host that was down still is.
        for id in settings.hosts.map(\.id) { signal(id, .foregrounded) }
        for link in links.values { link.resumeNow(cause: "foreground") }
    }

    /// Background delta sync — the Phase-2 wake path (push wake / BGAppRefresh).
    /// Pulls journal pages for the hinted host (nil = every host) and folds them
    /// through the normal `apply` reducer WITHOUT starting links: a background
    /// execution window is seconds, not a session. Advances the same persisted
    /// cursor the links use, so the work also shortens the next foreground
    /// catch-up even if iOS kills us mid-sync (cursor is persisted per page).
    /// Returns true if any new events were applied (drives the
    /// UIBackgroundFetchResult the system uses to tune our wake budget).
    func backgroundSync(hostId: String?) async -> Bool {
        var applied = false
        for host in settings.hosts {
            if let hostId, host.hostId != hostId { continue }
            // Deliberately NO "skip if link is healthy" guard: a suspended
            // process's link still READS healthy (its watchdogs were frozen
            // with everything else), so any health check here is stale by
            // definition — it made the first live wake test silently no-op.
            // Syncing while actually current costs one empty page fetch, and
            // re-applying events is idempotent (seen-set dedupe).
            guard let client = settings.client(for: host) else { continue }
            let key = HostLinkPolicy.cursorKey(forHostURL: host.id)
            var cursor = Int64(UserDefaults.standard.string(forKey: key) ?? "") ?? 0
            var pages = 0
            while pages < 10 {   // bounded: stay well inside the bg window
                pages += 1
                guard let page = try? await client.eventsPage(since: cursor) else { break }
                if !page.canServe {
                    // Unserviceable cursor: skip to head. State is stale until
                    // the next foreground refresh() — which the resync path
                    // performs anyway — but the cursor is consistent again.
                    cursor = page.head
                    persistCursor(cursor, for: host)
                    applied = true
                    break
                }
                guard !page.events.isEmpty else { break }
                for (seq, ev) in page.events {
                    apply(ev)
                    cursor = seq
                }
                persistCursor(cursor, for: host)
                applied = true
                if cursor >= page.head { break }
            }
        }
        return applied
    }

    // MARK: Polling

    /// One host's live-session fetch result (Sendable so it crosses the task
    /// group boundary).
    private struct HostFetch: Sendable {
        let host: Host
        let sessions: [Session]?
        let reach: Reachability
        let snapshotStartedAt: Date
    }

    private struct HostResumableFetch: Sendable {
        let host: Host
        let sessions: [ResumableSession]
        let nextBefore: Double?
    }

    private struct HostSearchFetch: Sendable {
        let host: Host
        let sessions: [ResumableSession]
        let nextCursor: String?
        let reset: Bool
    }

    /// Fan out `GET /api/sessions` to the given hosts in parallel, invoking `onResult`
    /// with each host's result **the moment it lands** rather than collecting them all.
    ///
    /// This is the fix for the multi-host stall. The old version awaited the whole task
    /// group before applying anything, which made the fan-out a barrier: one offline
    /// host (an offline Tailscale peer black-holes packets — no RST, so the request
    /// hangs for the entire timeout) delayed every healthy host's sessions AND the
    /// `ensureStream()` call at the end of `refresh`, stalling every foreground and
    /// notification tap. Streaming the results means a dead host costs nothing but its
    /// own late callback.
    ///
    /// `timeout` is a function of the host, not a constant, so a relayed host
    /// cannot lengthen a LAN host's probe on the same tick — they run
    /// concurrently in one task group and used to share one number.
    private func fetchSessionsStreaming(_ hosts: [Host], timeout: (Host) -> TimeInterval,
                                        onResult: (HostFetch) -> Void) async {
        let pairs: [(Host, LFGClient?, TimeInterval)] = hosts.map { ($0, settings.client(for: $0), timeout($0)) }
        await withTaskGroup(of: HostFetch.self) { group in
            for (h, c, timeout) in pairs {
                group.addTask {
                    let snapshotStartedAt = Date()
                    guard let c else {
                        return HostFetch(host: h, sessions: nil,
                                         reach: .badResponse("Invalid URL"),
                                         snapshotStartedAt: snapshotStartedAt)
                    }
                    do {
                        return HostFetch(host: h,
                                         sessions: try await c.sessions(timeout: timeout),
                                         reach: .ok,
                                         snapshotStartedAt: snapshotStartedAt)
                    }
                    catch let LFGError.notReachable(u) {
                        return HostFetch(host: h, sessions: nil,
                                         reach: .hostUnreachable(u),
                                         snapshotStartedAt: snapshotStartedAt)
                    }
                    catch let LFGError.http(status, _) {
                        return HostFetch(host: h, sessions: nil,
                                         reach: .badResponse("HTTP \(status)"),
                                         snapshotStartedAt: snapshotStartedAt)
                    }
                    catch {
                        return HostFetch(host: h, sessions: nil,
                                         reach: .badResponse("Bad response"),
                                         snapshotStartedAt: snapshotStartedAt)
                    }
                }
            }
            for await f in group { onResult(f) }
        }
    }

    /// Fan out `GET /api/sessions/resumable` to the given (reachable) hosts. Because
    /// `~/.claude/projects` is synced these lists overlap heavily — the cache rebuild
    /// path dedupes + drops live ids.
    private func fetchResumablePages(_ hosts: [Host],
                                     beforeByHost: [String: Double?] = [:],
                                     q: String? = nil) async -> [HostResumableFetch] {
        let pairs: [(Int, LFGClient?)] = hosts.enumerated().map { ($0, settings.client(for: $1)) }
        // The hidden set rides along on every LIST fetch (first page, load
        // more, search) so the host filters before paginating. The targeted
        // by-id lookup (`closedSession(for:)`) deliberately does NOT come
        // through here: hiding is a viewing preference and must never make a
        // deep-linked session unreachable.
        let exclude = settings.hiddenDirs.paths
        let results = await withTaskGroup(of: (Int, HostResumableFetch?).self) { group -> [(Int, HostResumableFetch?)] in
            for (i, c) in pairs {
                let host = hosts[i]
                let before = beforeByHost[host.id] ?? nil
                group.addTask {
                    guard let c else { return (i, nil) }
                    guard let page = try? await c.resumable(limit: 60, before: before, q: q, exclude: exclude)
                    else { return (i, nil) }
                    return (i, HostResumableFetch(host: host, sessions: page.sessions, nextBefore: page.nextBefore))
                }
            }
            var out: [(Int, HostResumableFetch?)] = []
            for await r in group { out.append(r) }
            return out
        }
        return results.sorted { $0.0 < $1.0 }.compactMap(\.1)
    }

    private func fetchSearchPages(_ hosts: [Host],
                                  cursorByHost: [String: String] = [:],
                                  q: String) async -> [HostSearchFetch] {
        let exclude = settings.hiddenDirs.paths
        return await withTaskGroup(of: HostSearchFetch?.self) { group in
            for host in hosts {
                let client = settings.client(for: host)
                let cursor = cursorByHost[host.id]
                group.addTask {
                    guard let client,
                          let page = try? await client.searchSessions(q, limit: 60,
                                                                      cursor: cursor, exclude: exclude)
                    else { return nil }
                    return HostSearchFetch(host: host, sessions: page.sessions,
                                           nextCursor: page.nextCursor,
                                           reset: page.reset == true)
                }
            }
            var pages: [HostSearchFetch] = []
            for await page in group { if let page { pages.append(page) } }
            return pages
        }
    }

    private func rebuildClosedCache(for hosts: [Host]) {
        let perHost = closedPages(for: hosts)
        let reconciled = MultiHost.reconcileResumable(perHost: perHost, liveIds: liveIds)
        closedCache = reconciled.map(Self.closedSession(from:))
    }

    private func closedPages(for hosts: [Host]) -> [[ResumableSession]] {
        hosts.map { host in
            (closedFirstPageByHost[host.id] ?? []) + (closedExtraPagesByHost[host.id] ?? [])
        }
    }

    func loadMoreClosed() async {
        guard !isLoadingMoreClosed else { return }
        let hosts = settings.hosts.filter { hostStateByHost[$0.id]?.isLive == true && closedNextBeforeByHost[$0.id] != nil }
        guard !hosts.isEmpty else { return }
        isLoadingMoreClosed = true
        defer { isLoadingMoreClosed = false }

        let beforeByHost = Dictionary(uniqueKeysWithValues: hosts.compactMap { host in
            closedNextBeforeByHost[host.id].map { (host.id, Optional($0)) }
        })
        let pages = await fetchResumablePages(hosts, beforeByHost: beforeByHost)
        for page in pages {
            closedExtraPagesByHost[page.host.id, default: []].append(contentsOf: page.sessions)
            if let next = page.nextBefore { closedNextBeforeByHost[page.host.id] = next }
            else { closedNextBeforeByHost[page.host.id] = nil }
        }
        rebuildClosedCache(for: settings.hosts.filter { hostStateByHost[$0.id]?.isLive == true })
        rebuildSessions()
    }

    // MARK: - Search across every session, not just the loaded pages
    //
    // The list's own filtering can only ever see `sessions` — the live sessions
    // plus however many pages of closed ones the user has scrolled through. So a
    // conversation from three weeks ago was unfindable no matter what you typed.
    //
    // Search therefore has its own query against the host (`?q=`), its own
    // per-host cursor, and its own "load more": the server matches over every
    // transcript it has and pages the results. Live sessions are NOT part of this
    // — the client already holds all of them, and `SessionListView` filters those
    // locally, so asking the host for them again would only create duplicates.

    /// Debounce before a typed query hits the network. Long enough that a normal
    /// word is one request instead of six, short enough to feel immediate.
    private static let searchDebounce: Duration = .milliseconds(250)

    private(set) var searchQuery = ""
    /// Closed matches for `searchQuery`, host-agnostic and already reconciled.
    private(set) var searchResults: [Session] = []
    /// A query is typed but its first page hasn't landed yet — the list shows a
    /// spinner rather than "no results", which would be a lie mid-flight.
    private(set) var isSearchLoading = false
    private(set) var isLoadingMoreSearch = false
    private var searchTask: Task<Void, Never>?
    private var searchPagesByHost: [String: [ResumableSession]] = [:]
    private var searchNextCursorByHost: [String: String] = [:]

    var canLoadMoreSearch: Bool {
        !searchQuery.isEmpty
            && settings.hosts.contains {
                hostStateByHost[$0.id]?.isLive == true && searchNextCursorByHost[$0.id] != nil
            }
    }

    /// Point the search at a new query. Cheap to call on every keystroke: it
    /// debounces, and an unchanged query is a no-op so a view re-render can't
    /// re-issue the same fan-out.
    func setSearchQuery(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q != searchQuery else { return }
        searchQuery = q
        searchTask?.cancel()
        searchPagesByHost = [:]
        searchNextCursorByHost = [:]
        guard !q.isEmpty else {
            searchResults = []
            isSearchLoading = false
            return
        }
        isSearchLoading = true
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDebounce)
            guard !Task.isCancelled else { return }
            await self?.performSearch(q)
        }
    }

    /// Re-run the current query against the hosts — used when a host comes back
    /// or the live set changes underneath a standing search.
    func refreshSearchIfActive() {
        guard !searchQuery.isEmpty else { return }
        let q = searchQuery
        searchTask?.cancel()
        searchTask = Task { [weak self] in await self?.performSearch(q) }
    }

    private func performSearch(_ q: String) async {
        let hosts = settings.hosts.filter { hostStateByHost[$0.id]?.isLive == true }
        guard !hosts.isEmpty else {
            isSearchLoading = false
            return
        }
        let pages = await fetchSearchPages(hosts, q: q)
        // A query that changed while this fan-out was in flight owns the state
        // now; dropping the stale answer keeps the list from flashing results
        // for a word the user already finished typing past.
        guard q == searchQuery, !Task.isCancelled else { return }
        for page in pages {
            searchPagesByHost[page.host.id] = page.sessions
            searchNextCursorByHost[page.host.id] = page.nextCursor
        }
        isSearchLoading = false
        rebuildSearchResults()
    }

    func loadMoreSearchResults() async {
        guard !isLoadingMoreSearch, !searchQuery.isEmpty else { return }
        let q = searchQuery
        let hosts = settings.hosts.filter {
            hostStateByHost[$0.id]?.isLive == true && searchNextCursorByHost[$0.id] != nil
        }
        guard !hosts.isEmpty else { return }
        isLoadingMoreSearch = true
        defer { isLoadingMoreSearch = false }

        let cursorByHost = Dictionary(uniqueKeysWithValues: hosts.compactMap { host in
            searchNextCursorByHost[host.id].map { (host.id, $0) }
        })
        let pages = await fetchSearchPages(hosts, cursorByHost: cursorByHost, q: q)
        guard q == searchQuery else { return }
        for page in pages {
            if page.reset {
                searchPagesByHost[page.host.id] = page.sessions
            } else {
                searchPagesByHost[page.host.id, default: []].append(contentsOf: page.sessions)
            }
            searchNextCursorByHost[page.host.id] = page.nextCursor
        }
        rebuildSearchResults()
    }

    /// Collapse the per-host search pages into one list, through the SAME
    /// cross-host reconcile the unsearched closed list uses: `~/.claude/projects`
    /// is synced, so every host returns the same transcripts, and a session that
    /// is live on ANY host is not closed no matter which host reported it.
    ///
    /// The match is re-applied here rather than trusted, because `?q=` is a
    /// REQUEST, not a guarantee. A host running a build that predates the
    /// parameter ignores it silently and answers with its ordinary newest-page —
    /// 60 unrelated rows that would otherwise be merged straight into the
    /// results as if they had matched. Re-filtering costs nothing and makes a
    /// half-deployed fleet degrade to "that host contributes less" instead of
    /// "that host contributes garbage".
    private func rebuildSearchResults() {
        let reconciled = SessionSearch.reconcile(
            perHost: settings.hosts.map { searchPagesByHost[$0.id] ?? [] },
            terms: SessionSearch.terms(searchQuery),
            liveIds: liveIds)
        searchResults = reconciled
            .filter { !resumedIds.contains($0.sessionId) }
            .map(Self.closedSession(from:))
            // Search spans EVERY transcript on every host, so without this a muted
            // directory reappears the moment the user types — the list would hide
            // `~/.gbrain` and the search field would hand it straight back.
            .filter { !settings.hiddenDirs.hides(cwd: $0.cwd) }
    }

    /// Refresh, coalescing concurrent callers onto one in-flight run.
    ///
    /// The poll loop, the `scenePhase == .active` handler and a notification tap can all
    /// call this at once. Without coalescing, two refreshes interleave at their `await`
    /// points and race to assign `sessions`.
    func refresh() async {
        if let inFlight = refreshTask { await inFlight.value; return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh()
        }
        refreshTask = task
        await task.value
        if refreshTask == task { refreshTask = nil }
        FleetActivityController.shared.syncNow()
        ShareAppBridge.shared.resume(settings: settings, store: self)
    }

    private func performRefresh() async {
        await hydrateFromStoreIfNeeded()
        let hosts = settings.hosts
        guard !hosts.isEmpty else {
            fleetState = nil; return
        }
        pollTick &+= 1
        // Snapshot health BEFORE this tick's probes so we can spot a host coming back
        // (down → ok) and resend anything that failed while it was gone.
        let healthBefore = hostStateByHost

        // Probe healthy hosts every tick; a cold host (repeatedly failing) only every
        // ~10th tick. An offline Tailscale peer black-holes packets, so each probe of
        // one costs a full timeout — backing off keeps the common poll cheap.
        let toProbe = hosts.filter {
            HostHealth.shouldProbe(consecutiveFailures: failuresByHost[$0.id] ?? 0,
                                   tick: pollTick, policy: probePolicy)
        }

        // Apply each host's result AS IT ARRIVES: a healthy host's sessions render
        // immediately, even while a dead host is still hanging on its timeout.
        // (Live streaming is the HostLinks' job now — nothing to re-establish here.)
        // Per host: a host we've only ever reached over a DERP relay gets a
        // wider window than one on the LAN. A relayed `/api/sessions` can go
        // seconds without a byte during a head-of-line stall, and every 4s
        // timeout here used to increment that host's failure count and feed the
        // offline clock — the loop manufacturing evidence that a live host was
        // dying. See `.claude/diagnosis-cellular-vs-wifi-20260811.md`.
        let policy = probePolicy
        await fetchSessionsStreaming(toProbe, timeout: { [weak self] host in
            policy.pollTimeout(for: self?.links[host.id]?.pathQuality ?? PathQuality())
        }) { [weak self] f in
            guard let self else { return }
            self.applyHostFetch(f)
            self.rebuildSessions()
        }

        // Prune state for hosts removed from settings.
        let hostIds = Set(hosts.map(\.id))
        lastSessionsByHost = lastSessionsByHost.filter { hostIds.contains($0.key) }
        lastSnapshotStartedAtByHost = lastSnapshotStartedAtByHost.filter { hostIds.contains($0.key) }
        failuresByHost = failuresByHost.filter { hostIds.contains($0.key) }
        hostStateByHost = hostStateByHost.filter { hostIds.contains($0.key) }
        catchUpBuffers = catchUpBuffers.filter { hostIds.contains($0.key) }
        closedFirstPageByHost = closedFirstPageByHost.filter { hostIds.contains($0.key) }
        closedExtraPagesByHost = closedExtraPagesByHost.filter { hostIds.contains($0.key) }
        closedNextBeforeByHost = closedNextBeforeByHost.filter { hostIds.contains($0.key) }

        // Derive the banner from the PERSISTED per-host health, not from this tick's
        // results — a cold host skipped this tick still has a remembered state, and
        // reading "no results" as "no host configured" would flash the wrong banner.
        recomputeFleetState()
        lastError = nil

        let anyOK = hostStateByHost.values.contains { $0.isLive }

        // Heal the create flow: if the metadata load found no reachable host at
        // launch, retry it as soon as one answers. Without this, a client that
        // started while the default host was down keeps an empty directory list
        // forever and New Session can't be used even after a host comes back.
        if !metadataLoaded, anyOK { await loadCreateMetadata() }

        // Refresh the closed/resumable set on a slower cadence (first poll, then
        // every ~12s), reconciled across hosts (dedupe synced transcripts + drop
        // anything live on any host). Only reachable hosts are queried, so this can't
        // reintroduce a black-hole stall.
        resumeTick += 1
        if resumeTick % 4 == 1 {
            let okHosts = hosts.filter { hostStateByHost[$0.id]?.isLive == true }
            for page in await fetchResumablePages(okHosts) {
                closedFirstPageByHost[page.host.id] = page.sessions
                // Only (re)seed the cursor while "Load more" hasn't paged deeper:
                // page 1's nextBefore points at page 2, so overwriting a deeper
                // cursor would rewind pagination (taps refetch already-loaded
                // pages and dedupe to a visible no-op) and resurrect an exhausted
                // one (the row reappears after the last page). A deeper cursor
                // stays valid across refreshes because new sessions only ever
                // land at the top of page 1.
                if closedExtraPagesByHost[page.host.id, default: []].isEmpty {
                    if let next = page.nextBefore { closedNextBeforeByHost[page.host.id] = next }
                    else { closedNextBeforeByHost[page.host.id] = nil }
                }
            }
            rebuildClosedCache(for: okHosts)
        }

        rebuildSessions()
        await reconcilePendingViaQueue()

        // A host just came back. Anything that failed to send while it was down is
        // still sitting in `pendingSends` as a failed bubble waiting for a manual
        // Retry — resend it automatically. Scheduled as a SEPARATE task, never
        // awaited here: the sweep calls `refresh()`, and `refresh()` awaits
        // `refreshTask` — which is the task we are currently running. Awaiting it
        // from inside itself deadlocks the store.
        let recovered = HostStateMachine.recoveredHosts(before: healthBefore, after: hostStateByHost)
        if !recovered.isEmpty {
            scheduleResendAfterRecovery(recovered)
            // A search only ever queries the hosts that were live when it ran, so
            // one typed while a host was down permanently under-reports until the
            // user edits the query. Re-ask now that the host answers again.
            refreshSearchIfActive()
        }
    }

    /// The host this session's next send would be routed to, if any.
    private func routeHostId(forSession id: String) -> String? {
        MultiHost.routeHost(owner: host(forSession: id), isClosed: isClosed(id),
                            reachable: isReachable, agnostic: agnosticHost)?.id
    }

    private func scheduleResendAfterRecovery(_ recovered: Set<String>) {
        guard autoResendTask == nil else { return }
        guard pendingSends.values.contains(where: { $0.contains(where: \.failed) }) else { return }
        autoResendTask = Task { [weak self] in
            await self?.resendFailedSends(hostsBackOnline: recovered)
            self?.autoResendTask = nil
        }
    }

    /// Resend the messages that failed while a host was unreachable, now that it
    /// answers again. Only sessions whose send would route to a just-recovered host
    /// are swept.
    ///
    /// **The duplicate-delivery guard is the point of this function.** A send can
    /// reach the server, be enqueued and even delivered to the agent, and only THEN
    /// have the host drop before the HTTP response comes back — leaving a bubble
    /// marked `failed` for a message that actually landed. Blindly resending would
    /// post it to the agent twice. So before resending anything we reconcile against
    /// authoritative server state, in two layers:
    ///
    ///   1. `reconcilePendingViaQueue` (already ran this tick, now that the host is
    ///      `.ok`) correlates each bubble with the server's outbound queue. A bubble
    ///      the server still holds gets its `serverQueueID`, so `retryPending` retries
    ///      the *queued item* server-side instead of posting a new message.
    ///   2. `ensureHistory` refetches the transcript and drops any bubble whose text
    ///      now appears as a real user turn — i.e. it did land. What survives both
    ///      layers genuinely never reached the agent, and is safe to resend.
    ///
    /// Residual exposure: layer 2 matches on normalized text, so a turn the agent
    /// recorded reformatted/wrapped could fail to match and be resent. That is the
    /// same matching weakness the manual Retry button has today (see
    /// `correlatePending`), not a new one.
    func resendFailedSends(hostsBackOnline recovered: Set<String>) async {
        for sid in Array(pendingSends.keys) {
            guard let hid = routeHostId(forSession: sid), recovered.contains(hid) else { continue }
            guard pendingSends[sid]?.contains(where: \.failed) == true else { continue }

            // Layer 2: authoritative transcript. `ensureHistory` calls
            // `reconcilePending`, which drops any bubble that already landed.
            await ensureHistory(sid)

            // Re-read after the reconcile — the survivors are the real failures.
            for p in (pendingSends[sid] ?? []).filter(\.failed) {
                // The previous retry's refresh may have reconciled this one away.
                guard pendingSends[sid]?.contains(where: { $0.id == p.id }) == true else { continue }
                // `.automatic`: nobody asked for this. THIS is the path that
                // re-POSTed a 3-day-old row on cold launch — `recoveredHosts`
                // treats the first refresh's unknown→live transition as a
                // recovery, and the rows it sweeps are precisely the failed
                // bubbles `replayPendingOutboxOnStart` had just surfaced.
                await retryPending(sid, p, trigger: .automatic)
            }
        }
    }

    /// Fold one host's fetch into the per-host health + last-good snapshot. The
    /// transient-blip debounce (`failureThreshold`) keeps a single blip from flipping a
    /// healthy host to "Offline"; the cached snapshot keeps its sessions on screen.
    private func applyHostFetch(_ f: HostFetch) {
        guard transferSnapshotFence.accepts(host: f.host.id, startedAt: f.snapshotStartedAt) else { return }
        // A membership fetch can finish before an older full refresh. Keep its
        // newer list and health rather than letting that older request undo it.
        if let accepted = lastSnapshotStartedAtByHost[f.host.id], f.snapshotStartedAt < accepted { return }
        if f.reach == .ok {
            let fetchedSessions = deferredSourceCloses.keepingActive(f.sessions ?? [], on: f.host.id)
            writeThrough { store in
                try await store.upsertHosts([f.host])
                // Replace, not merge: `fetchedSessions` IS this host's complete
                // live list, exactly as the `lastSessionsByHost` assignment two
                // lines down assumes. Merging instead let the table accumulate
                // every session the host had ever reported, which `hydrateFromStore`
                // then served as a cold-launch snapshot whenever the host was
                // unreachable — see `replaceSessions`.
                try await store.replaceSessions(fetchedSessions, hostId: f.host.id)
            }
            signal(f.host.id, .probeSucceeded)
            failuresByHost[f.host.id] = 0
            lastSessionsByHost[f.host.id] = fetchedSessions
            liveFetchedHostIds.insert(f.host.id)
            lastSnapshotStartedAtByHost[f.host.id] = f.snapshotStartedAt
        } else {
            // failuresByHost now only feeds the cold-probe back-off. The visible
            // debounce is the state machine's grace window: a probe failure
            // cannot banner a host whose link is still delivering bytes, because
            // every event or heartbeat (<=10s) re-signals .receiving.
            failuresByHost[f.host.id] = (failuresByHost[f.host.id] ?? 0) + 1
            signal(f.host.id, .probeFailed(reason: f.reach.message))
        }
        // Recompute the aggregate NOW rather than only after the whole fan-out
        // settles: a healthy host answering in 200ms shouldn't have its badge
        // held hostage by a black-holed host still burning its 4s timeout.
        // `performRefresh` recomputes it again afterwards — idempotent.
        recomputeFleetState()
    }

    /// Rebuild the merged session list + routing table from each host's last-known
    /// snapshot. Cheap and idempotent, so it can run once per arriving host result.
    private func rebuildSessions() {
        defer { ShareAppBridge.shared.publish(settings: settings, store: self) }
        // Merge last-known snapshots, suppressing moved-away source copies.
        // Reachable duplicates win over offline snapshots without reordering rows.
        let perHostLive = settings.hosts.map {
            (host: $0, sessions: deferredSourceCloses.keepingActive(lastSessionsByHost[$0.id] ?? [], on: $0.id))
        }
        // Live merge, optimistic keep-alive, and closed fallback are computed in
        // ONE pass against THIS merge's live ids. Splitting them across passes
        // (closedCache built against a previous rebuild's liveIds) let a session
        // fall through the live/closed gap after its host recovered from an
        // outage — present in neither bucket until app relaunch.
        let okHosts = settings.hosts.filter { hostStateByHost[$0.id]?.isLive == true }
        // Settle id-stable resumes against the PREVIOUS merge's live ids before
        // this merge is built: an id that was live and is not any more must be
        // allowed back into Closed on this very rebuild, not one later.
        for id in MultiHost.settledResumes(pending: pendingResumes, liveIds: liveIds, now: Date()) {
            pendingResumes[id] = nil
            resumedIds.remove(id)
        }
        let reconciled = MultiHost.reconcileSessionList(
            perHostLive: perHostLive,
            closedPerHost: closedPages(for: okHosts),
            optimisticSessions: optimisticSessions,
            resumedIds: resumedIds,
            unreachableHostIds: Set(settings.hosts.filter { !isNotKnownDown($0) }.map(\.id)))
        let fresh = reconciled.live.sessions
        let endingRoutes = hostBySession.filter { sessionCloses.isEnding($0.key) }
        hostBySession = reconciled.live.hostBySession.merging(endingRoutes) { current, _ in current }
        liveIds = reconciled.liveIds
        // A host reporting the id live IS the end of a restart. Pruning here too
        // means a revival that never lands falls back to "Closed" on the same
        // poll that would have confirmed it.
        restarts.confirmLive(reconciled.liveIds)
        restarts.prune(now: Date())

        // Keep any not-yet-reconciled optimistic (placeholder-id) sessions so
        // a poll landing mid-create can't make the open session vanish.
        let optimistic = reconciled.optimistic
        // Merge closed sessions that aren't live, optimistic, or already resumed
        // away this run, so ended sessions stay in the list.
        closedCache = reconciled.visibleClosed.map(Self.closedSession(from:))
        let closed = closedCache
        sessions = sessionCloses.preservingPending(in: fresh + optimistic + closed)
        // Seed child agents from the rows that carry the 👥 badge, so the detail
        // view has the same data the list counted even when the owner is not
        // live and the per-session read cannot reach it. `seed` never blanks and
        // never lets a frozen row out-vote a fresher poll (see the rule's doc).
        for s in fresh {
            guard let sid = s.sessionId, !s.childAgents.isEmpty else { continue }
            let merged = ChildAgentSnapshotMerge.seed(existing: childAgentsBySession[sid], row: s.childAgents)
            if merged != childAgentsBySession[sid] { childAgentsBySession[sid] = merged }
        }
        // First poll after upgrading: convert old open-times into seen-message ids.
        migrateReadState()
        // The session on screen is seen by definition — keep its mark current against
        // the fresh list even between stream events.
        if let f = focusedID { markOpened(f) }
        // Seed busy from the REST baseline for every session the JOURNAL has not
        // spoken for yet.
        //
        // This used to skip any session on a live host, on the theory that "a
        // healthy link streams pane-scraped busy for EVERY session". That is not
        // what the pump does: it appends a `busy` event only when the value
        // CHANGES (src/journal-pump.ts). A session already running when this
        // client connected, and still running, emits nothing — so the link is
        // healthy, no delta ever arrives, and the old guard suppressed the only
        // other source. Result: a freshly-opened app showed every already-running
        // agent as idle, the list disagreed with the Live Activity, and it
        // resolved only when a session happened to change state.
        //
        // Keying on `busyStatedAt` instead of link health keeps the original
        // intent — a journal value is fresher than this snapshot and must not be
        // clobbered — without the false premise. The veto expires (see
        // `busyStatedAt`) so it holds only while that premise is still true.
        let now = Date()
        // A host we cannot reach makes NO live claim, so neither of the two
        // sources below may speak for its sessions.
        //
        // `busy` and `prompt` are assertions about what an agent is doing *right
        // now*, and both of this client's sources for them go silent together when
        // a host drops: the journal stops (no events can be delivered) and
        // `lastSessionsByHost` deliberately keeps serving that host's last good
        // snapshot so a blip doesn't empty the list (see its doc comment). The
        // second one is the trap. `JournalFreshness` was designed for "the journal
        // died but REST is live"; when the HOST died its fallback is a frozen
        // `busy: true` from minutes or hours ago, and once the journal's word ages
        // past the TTL that corpse is re-asserted into `busy[sid]` on every single
        // rebuild. Nothing ever un-latches it — the app showed a handful of the
        // Air's sessions as Working for as long as the Air stayed down, and a cold
        // launch rehydrated the same frozen snapshot from GRDB.
        //
        // So retract, don't merely stop — the same contract `journal-pump.ts`'s
        // `appendDisappearanceRetractions` honours server-side for a session that
        // vanishes on a LIVE host. This is the case it structurally cannot cover:
        // when the host itself is unreachable, no journal event can arrive at all.
        //
        // Retract only what was actually asserted, and gate on `isNotKnownDown`
        // (offline/noNetwork only, never a host inside its grace window) — the same
        // predicate that dims the row and disables the composer, so a dimmed row
        // can no longer sit in Working. Clearing the stamps lets the REST baseline
        // reseed immediately on recovery instead of waiting out the TTL.
        let unreachable = MultiHost.unreachableLiveSessionIds(
            live: fresh,
            owner: { [weak self] in self?.host(forSession: $0) },
            reachable: isNotKnownDown)
        for sid in unreachable {
            if busy[sid] == true { busy[sid] = false }
            if prompts[sid] != nil { prompts[sid] = nil }
            busyStatedAt[sid] = nil
            promptStatedAt[sid] = nil
        }
        for s in fresh {
            guard let sid = s.sessionId, let b = s.busy else { continue }
            guard !unreachable.contains(sid) else { continue }
            let snapshotStartedAt = hostBySession[sid]
                .flatMap { lastSnapshotStartedAtByHost[$0] }
            guard JournalFreshness.snapshotWins(
                journalStatedAt: busyStatedAt[sid],
                snapshotStartedAt: snapshotStartedAt,
                now: now)
            else { continue }
            busy[sid] = b
        }
        // Seed `prompt` from the same baseline, for the same reason. The pump
        // journals a prompt only when it CHANGES, and a client's cursor starts at
        // the journal head — so a session already parked at a question when this
        // client connected never receives an event for it. Without this the panel
        // simply never appeared, and since Claude Code withholds the asking turn
        // from the transcript until it is answered, the prose explaining the
        // question was not on screen either. That is the long-standing "the
        // response before the question only appears after I answer" report.
        for s in fresh {
            guard let sid = s.sessionId else { continue }
            guard !unreachable.contains(sid) else { continue }
            let snapshotStartedAt = hostBySession[sid]
                .flatMap { lastSnapshotStartedAtByHost[$0] }
            guard JournalFreshness.snapshotWins(
                journalStatedAt: promptStatedAt[sid],
                snapshotStartedAt: snapshotStartedAt,
                now: now)
            else { continue }
            // Equality-guarded like `apply(.prompt)`: an unconditional write
            // dirties @Observable every refresh and re-animates a scrollTo over
            // the whole transcript. See
            // `.claude/diagnosis-needs-input-slow-transcript-20260806.md`.
            if prompts[sid] != s.prompt { prompts[sid] = s.prompt }
        }
        // Forget sessions that left the live list: if one comes back (pane
        // relaunched, host recovered) its journal history is no longer a reason to
        // refuse the REST baseline, or the bug above returns for exactly the
        // sessions that just recovered.
        let liveIDs = Set(fresh.compactMap(\.sessionId))
        busyStatedAt = busyStatedAt.filter { liveIDs.contains($0.key) }
        promptStatedAt = promptStatedAt.filter { liveIDs.contains($0.key) }
        // Snapshot the focused session while it's live so its detail view survives
        // the session later dropping out of the live list.
        if let f = focusedID, let live = fresh.first(where: { $0.sessionId == f }) {
            focusedSnapshot = live
        } else if focusedID == nil {
            focusedSnapshot = nil
        }
        // Drop the deep-link fallback once its session is live in the list.
        if let dl = deepLinkSession, fresh.contains(where: { $0.sessionId == dl.sessionId }) {
            deepLinkSession = nil
        }
        #if DEBUG
        applyS2ListFixtureIfRequested()
        #endif
    }

    #if DEBUG
    /// S2 list fixture (canvas board `s2-list`): replaces the merged list with the
    /// board's own sample sessions while the real host connections stay up, so
    /// the visual verifier compares like with like and the states live data
    /// rarely has at once (a question, a sign-in, a task run) are all on screen.
    /// Launch with `LFG_S2_LIST_FIXTURE=1`. Debug builds only.
    private func applyS2ListFixtureIfRequested() {
        // "1" = the board as drawn; "taskbadge" also makes the first waiting row a
        // task run, so the Tasks tab badge has something to count.
        let mode = ProcessInfo.processInfo.environment["LFG_S2_LIST_FIXTURE"]
        let viewMode = Self.s2ViewFixtureMode
        guard mode == "1" || mode == "taskbadge" || viewMode != nil else { return }
        let now = Date().timeIntervalSince1970 * 1_000
        let pro = settings.hosts.first { $0.label == "Pro" }?.id ?? settings.hosts.first?.id
        let air = settings.hosts.first { $0.label == "Air" }?.id ?? settings.hosts.last?.id
        struct Row {
            let id: String, title: String, cwd: String, model: String, agent: String
            let host: String?, agoMin: Double
            var busyMin: Double? = nil, subagents = 0, task = false, closed = false
            var unread = false, question: String? = nil, signIn: String? = nil
        }
        let rows: [Row] = [
            Row(id: "s2fx-ship", title: "Ship lfg 1.3.1 to TestFlight", cwd: "/Users/eugene/dev/personal/lfg",
                model: "Opus 5.5", agent: "claude", host: pro, agoMin: 2, task: mode == "taskbadge",
                question: "upload build 205 now?"),
            Row(id: "s2fx-console", title: "Search Console audit", cwd: "/Users/eugene/inbox",
                model: "GPT-6 Astra", agent: "codex", host: air, agoMin: 5, signIn: "search.google.com"),
            Row(id: "s2fx-fork", title: "Fork session feature", cwd: "/Users/eugene/dev/personal/lfg",
                model: "Opus 5.5", agent: "claude", host: pro, agoMin: 1, busyMin: 3, subagents: 2),
            Row(id: "s2fx-readwise", title: "Readwise sync check", cwd: "/Users/eugene/dev/readwise-sync",
                model: "Codex", agent: "codex", host: pro, agoMin: 1, busyMin: 12, task: true),
            Row(id: "s2fx-glass", title: "Liquid Glass tab bar", cwd: "/Users/eugene/dev/personal/lfg",
                model: "GPT-5.6 Sol", agent: "codex", host: pro, agoMin: 12, unread: true),
            Row(id: "s2fx-review", title: "Daily repo review", cwd: "/Users/eugene/dev/personal/lfg",
                model: "Opus 5.5", agent: "claude", host: pro, agoMin: 300, task: true, unread: true),
            Row(id: "s2fx-iphone", title: "Enhance iPhone control skill", cwd: "/Users/eugene/inbox",
                model: "GPT-6 Astra", agent: "codex", host: pro, agoMin: 300, unread: true),
            Row(id: "s2fx-shinkai", title: "Shinkai room decorator", cwd: "/Users/eugene/dev/SleepingBeauty",
                model: "Opus 5.5", agent: "claude", host: pro, agoMin: 1_440),
            Row(id: "s2fx-import", title: "Readwise import fix", cwd: "/Users/eugene/dev/readwise-sync",
                model: "Codex", agent: "codex", host: air, agoMin: 1_440, closed: true),
        ]
        sessions = rows.map { r in
            Session(sessionId: r.id, title: r.title, agent: r.agent, model: r.model, cwd: r.cwd,
                    startedAt: r.busyMin.map { now - $0 * 60_000 }, lastActivityAt: now - r.agoMin * 60_000,
                    busy: r.busyMin != nil, runningChildAgentCount: r.subagents,
                    last: SessionMessage(id: "\(r.id)-last", role: "assistant", kind: "text", text: "fixture", ts: 1),
                    closed: r.closed,
                    task: r.task ? TaskOrigin(id: "s2fx-task", name: r.title) : nil)
        }
        for r in rows {
            hostBySession[r.id] = r.closed ? nil : r.host
            busy[r.id] = r.busyMin != nil
            if let q = r.question {
                prompts[r.id] = AgentPrompt(question: q, options: [])
            } else if let site = r.signIn {
                prompts[r.id] = AgentPrompt(question: "Sign in to \(site)", options: [],
                                            signIn: PromptSignIn(requestId: "s2fx", url: "https://\(site)",
                                                                 website: site, targetName: "Chrome"))
            } else {
                prompts[r.id] = nil
            }
            lastSeenMessageID[r.id] = r.unread ? nil : "\(r.id)-last"
            manualUnread.remove(r.id)
        }
        if let viewMode { applyS2ViewFixtureState(viewMode, now: now) }
    }

    /// S2 session-view fixture (boards `s2-view`, `s2-queued`, `s2-queued-failed`):
    /// opens one of the list fixture's sessions with the board's transcript,
    /// subagents and queued messages. `LFG_S2_VIEW_FIXTURE=working|queued|failed`.
    static let s2ViewFixtureMode: String? = {
        let mode = ProcessInfo.processInfo.environment["LFG_S2_VIEW_FIXTURE"]
        return ["working", "queued", "failed", "question", "permission", "plan", "signin", "menu", "subagents", "files"]
            .contains(mode ?? "") ? mode : nil
    }()

    private static var s2ViewFixtureTarget: String {
        switch s2ViewFixtureMode {
        case "failed", "signin": return "s2fx-console"
        case "question", "permission", "plan": return "s2fx-ship"
        default: return "s2fx-fork"
        }
    }

    private func applyS2ViewFixtureState(_ rawMode: String, now: Double) {
        let target = Self.s2ViewFixtureTarget
        // `menu` and `subagents` (boards `s2-menu`, `s2-subagents`) are the
        // working session with a sheet open.
        let mode = ["menu", "subagents", "files"].contains(rawMode) ? "working" : rawMode
        // The model chip reads the session's effort.
        let waiting = ["question", "permission", "plan", "signin"].contains(mode)
        if let i = sessions.firstIndex(where: { $0.sessionId == target }) {
            sessions[i].effort = (mode == "failed" || mode == "signin") ? "medium" : "high"
            if mode == "working" || mode == "queued" {
                sessions[i].busy = true
                sessions[i].runningChildAgentCount = mode == "working" ? 1 : 0
            }
            if rawMode == "menu" {
                sessions[i].startedAt = now - 125 * 60_000
                sessions[i].tmuxName = "lfg-fork-3"
            }
        }
        if waiting {
            busy[target] = false
            prompts[target] = Self.s2FixturePrompt(mode, now: now)
        }
        if mode == "failed" {
            // Air is down and the session is idle: no sign-in prompt on screen.
            prompts[target] = nil
            busy[target] = false
            if s2FixtureOfflineSince[target] == nil { s2FixtureOfflineSince[target] = now - 120_000 }
        }
        if !s2ViewFixtureSelected {
            s2ViewFixtureSelected = true
            Task { @MainActor in self.requestSelection(target) }
        }
    }

    /// The prompt each panel board shows (`s2-question` kinds, `s2-signin-prompt`).
    private static func s2FixturePrompt(_ mode: String, now: Double) -> AgentPrompt {
        func opts(_ labels: [String]) -> [PromptOption] {
            labels.enumerated().map { PromptOption(index: $0.offset + 1, label: $0.element, selected: $0.offset == 0) }
        }
        switch mode {
        case "permission":
            return AgentPrompt(question: "Do you want to proceed?",
                               options: opts(["Yes", "Yes, and don't ask again for fastlane commands in /Users/eugene/dev/personal/lfg", "No"]),
                               askedAt: now - 120_000, kind: "permission",
                               permission: PromptPermission(tool: "Bash", command: "bundle exec fastlane beta upload:true",
                                                            detail: "Upload build 205 to TestFlight"))
        case "plan":
            return AgentPrompt(question: "Claude has written up a plan and is ready to execute. Would you like to proceed?",
                               options: opts(["Yes, auto-accept edits", "Yes, manually approve edits", "No, keep planning"]),
                               askedAt: now - 120_000, kind: "plan",
                               plan: PromptPlan(text: """
                               # Ship lfg 1.3.1

                               1. Bump the build to 205 and archive
                               2. Run the release checklist on the simulator
                               3. Upload with fastlane, then post the notes

                               ## Notes
                               - The fork fix and the glass tab bar are in this build.
                               """, file: "/Users/eugene/.claude/plans/ship-lfg-1-3-1.md"))
        case "signin":
            return AgentPrompt(question: "Sign in to search.google.com on your iPhone", options: [], header: "Sign in",
                               signIn: PromptSignIn(requestId: "s2fx", url: "https://search.google.com",
                                                    website: "search.google.com", targetName: "Chrome on Eugenes-MacBook-Air"),
                               askedAt: now - 300_000, kind: "signIn")
        default:
            return AgentPrompt(question: "Upload build 205 to TestFlight now?",
                               options: opts(["Yes, upload now", "Internal testers only", "No, wait for my review",
                                              "Type something.", "Chat about this"]),
                               detail: "It has the fork fix and the glass tab bar. Upload takes about 4 minutes.",
                               askedAt: now - 120_000, kind: "question")
        }
    }

    /// Seeds the board's transcript for the fixture session. True when it did.
    private func seedS2ViewFixture(_ id: String) -> Bool {
        guard let rawMode = Self.s2ViewFixtureMode, id.hasPrefix("s2fx-") else { return false }
        let mode = ["menu", "subagents", "files"].contains(rawMode) ? "working" : rawMode
        guard id == Self.s2ViewFixtureTarget, transcripts[id] == nil else { return true }
        let now = Date().timeIntervalSince1970 * 1_000
        var seq = 0
        var out: [SessionMessage] = []
        func at(_ ms: Double) -> Double { now + ms }
        func user(_ text: String, _ ts: Double) {
            seq += 1
            out.append(SessionMessage(id: "s2fx-m\(seq)", role: "user", kind: "text", text: text, ts: ts))
        }
        func prose(_ text: String, _ ts: Double) {
            seq += 1
            out.append(SessionMessage(id: "s2fx-m\(seq)", role: "assistant", kind: "text", text: text, ts: ts))
        }
        func call(_ name: String, _ target: String, _ result: String, _ ts: Double, ms: Double = 400,
                  input: String = "{}") {
            seq += 1
            let uid = "s2fx-t\(seq)"
            out.append(SessionMessage(id: "s2fx-m\(seq)", role: "assistant", kind: "tool_use",
                                      text: "\(name): \(input)", ts: ts, toolUseId: uid,
                                      tool: ToolCallInfo(name: name, target: target)))
            seq += 1
            out.append(SessionMessage(id: "s2fx-m\(seq)", role: "user", kind: "tool_result",
                                      text: result, ts: ts + ms, toolUseId: uid))
        }
        let repo = "/Users/eugene/dev/personal/lfg"
        switch mode {
        case "question", "permission", "plan":
            let turn = at(-400_000)
            user("ship 1.3.1 to testflight", turn)
            for (i, cmd) in ["git status --short", "bun test", "swift test --package-path ios/LFGCore",
                             "xcodegen generate", "bundle exec fastlane bump build:205",
                             "bundle exec fastlane archive", "bundle exec fastlane checklist"].enumerated() {
                call("Bash", cmd, "ok", turn + 5_000 + Double(i) * 20_000, ms: 4_000)
            }
            call("Edit", "\(repo)/ios/project.yml", "The file has been updated.", turn + 160_000, ms: 150)
            prose("Build 205 passed all tests and is archived. Before I upload it, one check.", turn + 170_000)
        case "signin":
            let turn = at(-420_000)
            user("audit search console for lfg.app and list the top crawl errors", turn)
            call("Bash", "open -a \"Google Chrome\" https://search.google.com/search-console", "", turn + 8_000, ms: 900)
            prose("Search Console wants a login. I’ll wait here until you sign in.", turn + 12_000)
        case "failed":
            user("list the top crawl errors for lfg.app", at(-600_000))
            prose("There are 3 crawl errors. Two are 404s from old release notes, and one is a redirect loop on /download.",
                  at(-590_000))
        default:
            let turn = mode == "queued" ? at(-220_000) : at(-192_000)
            user("when i tap fork on desktop or phone, it should open the fork right away", turn)
            prose("I’ll trace how fork works on both clients first.", turn + 4_000)
            call("Bash", "rg -n \"forkSession\" ios src desktop",
                 "ios/LFG/SessionStore.swift:4120:    func fork(_ request: ForkRequest) async -> String? {\nsrc/sessions.ts:2210:export async function forkSession(\ndesktop/LFGSessions.swift:880:    func forkSession(_ id: String) {",
                 turn + 6_000, ms: 300)
            for (i, file) in ["ios/LFG/SessionStore.swift", "desktop/LFGSessions.swift", "src/sessions.ts",
                              "src/commands/serve.ts", "ios/LFG/SessionDetailView.swift", "src/fork.ts"].enumerated() {
                let start = 1_600 + i * 200
                let body = (0..<61).map { "\(start + $0)  // \(file)" }.joined(separator: "\n")
                call("Read", "\(repo)/\(file)", body, turn + 8_000 + Double(i) * 1_000, ms: 120,
                     input: "{\"file_path\": \"\(repo)/\(file)\", \"offset\": \(start), \"limit\": 61}")
            }
            call("Bash", "bun test src/sessions.test.ts", "bun test v1.3.1\n\nsrc/sessions.test.ts:\n✓ forkSession returns the new id\n✓ small fork defers the transcript\n\n 12 pass\n 0 fail",
                 turn + 16_000, ms: 4_200)
            call("Bash", "git log --oneline -5 -- src/fork.ts", "8b0be91 ios: show \"Forking…\" while a fork runs\n0e9cea0 feat: refine task navigation",
                 turn + 21_000, ms: 200)
            prose("Small forks wait for a transcript that is only written on the first turn. I’ll open the fork as soon as the host returns its id.",
                  turn + 24_000)
            call("Edit", "\(repo)/ios/LFG/SessionStore.swift", "The file has been updated.", turn + 30_000, ms: 150)
            call("Edit", "\(repo)/desktop/LFGSessions.swift", "The file has been updated.", turn + 34_000, ms: 150)
            if mode == "queued" {
                // 46 lines ending like the board (`s2-tools-single`), so the card
                // shows "last 8 of 46" and "Show all 46 lines".
                var lines = ["bun test v1.3.1", "", "src/sessions.test.ts:"]
                lines += (1...35).map { "✓ sessions case \($0) [0.\($0 % 9 + 1)ms]" }
                lines += ["✓ forkSession opens before the transcript [3.1ms]",
                          "✓ forkSession keeps the parent's model [0.8ms]",
                          "✓ listSessions maps a fork to its own id [1.2ms]",
                          "", " 42 pass", " 0 fail", " 118 expect() calls",
                          "Ran 42 tests across 1 file. [1.80s]"]
                call("Bash", "bun test src/sessions.test.ts", lines.joined(separator: "\n"),
                     turn + 40_000, ms: 1_800)
            }
        }
        transcripts[id] = out
        bumpTranscript(id)
        // Pending sends persist across launches; each mode starts from its own.
        pendingSends[id] = []
        switch mode {
        case "working":
            childAgentsBySession[id] = [
                ChildAgentSession(id: "s2fx-c1", description: "Trace fork on desktop", status: .running),
                ChildAgentSession(id: "s2fx-c2", description: "Read the fork tests", status: .completed),
                ChildAgentSession(id: "s2fx-c3", description: "Check transcript writes", status: .completed),
                ChildAgentSession(id: "s2fx-c4", description: "Probe the Air host", status: .failed),
            ]
            s2FixtureFileCount[id] = 4
        case "question", "permission", "plan", "signin":
            childAgentsBySession[id] = []
        case "queued":
            childAgentsBySession[id] = []
            s2FixtureFileCount[id] = 4
            pendingSends[id] = [PendingSend(id: "s2fx-q1", displayText: "also open the fork in a new window on desktop, not a tab",
                                            matchText: "also open the fork in a new window on desktop, not a tab",
                                            ts: now - 20_000, queuedBehindTurn: true, confirmed: false)]
        default:
            childAgentsBySession[id] = []
            pendingSends[id] = [PendingSend(id: "s2fx-f1", displayText: "fix the redirect loop first, then the 404s",
                                            matchText: "fix the redirect loop first, then the 404s",
                                            ts: now - 60_000, failed: true, confirmed: false)]
        }
        if rawMode == "menu" {
            // Board `s2-menu`: Files & links 6, Subagents 2.
            childAgentsBySession[id] = Array(childAgentsBySession[id]?.prefix(2) ?? [])
            s2FixtureFileCount[id] = 6
        }
        if rawMode == "files" {
            // Board `s2-files`: five files in three sections, and two links.
            let evidence = "\(repo)/.claude/evidence"
            let mentions: [(String, Double)] = [
                ("Before: \(evidence)/fork-before.png", 6), ("After: \(evidence)/fork-after.png", 4),
                ("Recording: \(evidence)/fork-opens-right-away.mp4", 3), ("Notes: \(evidence)/fork-latency.md", 4),
                ("Draft: \(repo)/.claude/release-notes.md", 60),
                ("See [PR #412 · Fork opens right away](https://github.com/eugenechantk/lfg/pull/412) and [TestFlight build 205](https://appstoreconnect.apple.com/apps/lfg/testflight)", 2),
            ]
            var extra: [SessionMessage] = []
            for (i, (text, minutes)) in mentions.enumerated() {
                extra.append(SessionMessage(id: "s2fx-files-\(i)", role: "assistant", kind: "text",
                                            text: text, ts: now - minutes * 60_000))
            }
            transcripts[id] = extra + (transcripts[id] ?? [])
            bumpTranscript(id)
            s2FixtureFileCount[id] = 5
        }
        if rawMode == "subagents" {
            // Board `s2-subagents`: one running, two done with results, one failed.
            childAgentsBySession[id] = [
                ChildAgentSession(id: "s2fx-c1", description: "Check the desktop fork menu", agentType: "general-purpose",
                                  status: .running, startedAt: now - 72_000),
                ChildAgentSession(id: "s2fx-c2", description: "Find every fork caller", agentType: "Explore",
                                  status: .completed, startedAt: now - 400_000, finishedAt: now - 352_000,
                                  result: "Found 6 callers in 4 files"),
                ChildAgentSession(id: "s2fx-c3", description: "Audit the fork tests", agentType: "general-purpose",
                                  status: .completed, startedAt: now - 600_000, finishedAt: now - 475_000,
                                  result: "All 12 fork tests pass"),
                ChildAgentSession(id: "s2fx-c4", description: "Measure fork latency on Air", agentType: "general-purpose",
                                  status: .failed, startedAt: now - 700_000, finishedAt: now - 670_000,
                                  result: "Host Air was unreachable"),
            ]
        }
        return true
    }

    /// The Files pill's count for fixture sessions whose transcript names no files.
    func s2FixtureFiles(_ id: String) -> Int? { s2FixtureFileCount[id] }
    #endif

    /// Resolve `/api/info` for any host missing its friendly name, folding the
    /// identity back into settings (used for the host chip + dedupe).
    /// Fan out, never serialize. A sequential loop here made an unreachable host block
    /// every host after it for a full 15s timeout — an offline Tailscale peer black-holes
    /// packets rather than refusing, so `info()` against one hangs the whole loop and the
    /// reachable machines' host chips stay unlabelled until it gives up.
    func resolveHostIdentities() async {
        let pending = settings.hosts.filter { ($0.name ?? "").isEmpty }
        guard !pending.isEmpty else { return }
        let resolved = await withTaskGroup(of: (String, HostInfo?).self) { group -> [(String, HostInfo?)] in
            for host in pending {
                guard let client = settings.client(for: host) else { continue }
                let id = host.id
                group.addTask { (id, try? await client.info()) }
            }
            var out: [(String, HostInfo?)] = []
            for await r in group { out.append(r) }
            return out
        }
        for (id, info) in resolved {
            guard let info else { continue }
            settings.updateHostInfo(id, info: info)
        }
    }

    func loadCreateMetadata() async {
        guard let client else { return }
        async let d = try? client.dirs()
        async let u = try? client.users()
        async let g = try? client.usage()
        if let dirs = await d {
            repos = dirs.repos; root = dirs.root; inbox = dirs.inbox
            metadataLoaded = true
        }
        users = (await u) ?? []
        usage = await g
    }

    func modelCatalog(for host: Host?) -> ModelCatalogResponse {
        let target = host ?? agnosticHost
        return target.flatMap { modelCatalogByHost[$0.id] } ?? .fallback
    }

    /// Whether `modelCatalog(for:)` would answer with this host's own catalog
    /// (fetched now or saved from an earlier answer) rather than the bundled
    /// fallback. Reconciling against the fallback erases every model newer than
    /// this build, so callers about to reconcile load first.
    func hasModelCatalog(for host: Host?) -> Bool {
        (host ?? agnosticHost).map { modelCatalogByHost[$0.id] != nil } ?? false
    }

    func modelCatalog(forSession sessionID: String) -> ModelCatalogResponse {
        modelCatalog(for: host(forSession: sessionID))
    }

    /// Refresh on explicit picker/detail entry and on launch/foreground
    /// (`refreshModelCatalogs`), never in the session poll. The host briefly
    /// caches discovery and serves its last good list on failure, so this is
    /// cheap and self-heals after either CLI updates without app/server code.
    func loadModelCatalog(for host: Host?, refresh: Bool = true) async {
        guard let target = host ?? agnosticHost,
              let client = settings.client(for: target),
              let catalog = try? await client.models(refresh: refresh) else { return }
        noteModelCatalog(catalog, for: target.id)
    }

    /// Ask every configured host for its catalog. Runs on launch and foreground,
    /// so the saved catalogs track CLI updates without a picker being opened.
    /// One task per host, each saved as it lands: an offline host's timeout
    /// must not delay the others, and only that host's next refresh waits on it.
    func refreshModelCatalogs() {
        for host in settings.hosts where !modelCatalogRefreshing.contains(host.id) {
            guard let client = settings.client(for: host) else { continue }
            let id = host.id
            modelCatalogRefreshing.insert(id)
            Task { [weak self] in
                let catalog = try? await client.models()
                guard let self else { return }
                self.modelCatalogRefreshing.remove(id)
                if let catalog { self.noteModelCatalog(catalog, for: id) }
            }
        }
    }

    private func noteModelCatalog(_ catalog: ModelCatalogResponse, for hostID: String) {
        modelCatalogByHost[hostID] = catalog
        modelCatalogCache.record(catalog, for: hostID, at: Date())
        modelCatalogCache = modelCatalogCache.pruned(keeping: Set(settings.hosts.map(\.id)))
        UserDefaults.standard.set(modelCatalogCache.encoded(), forKey: ModelCatalogCache.defaultsKey)
    }

    func loadModelCatalog(forSession sessionID: String, refresh: Bool = true) async {
        await loadModelCatalog(for: host(forSession: sessionID), refresh: refresh)
    }

    func createDirectory(_ name: String) async -> Repo? {
        guard let client else { return nil }
        do {
            let dir = try await client.createDir(name: name)
            await loadCreateMetadata()
            return dir
        } catch {
            lastError = "Create directory failed: \(error.localizedDescription)"
            return nil
        }
    }

    func setInbox(_ path: String) async {
        guard let client else { return }
        if let updated = try? await client.setInbox(path: path) { inbox = updated }
    }

    // MARK: Live stream

    /// Track the currently-open session (read-marking + unread suppression).
    /// Note what is ABSENT here: the old code rebuilt the host's SSE stream on
    /// focus to force the opened session into the 24-id window — i.e. opening a
    /// session could drop the live connection. HostLinks stream every session
    /// on the host, so focusing is now pure bookkeeping (Phase 1 SC1).
    func focus(_ id: String?) {
        if let id {
            // Latch the resolved detail immediately, before any refresh can
            // transiently omit its list row. Previously the snapshot was only
            // populated by a later successful refresh; a deep-link could open,
            // then collapse to "Opening session…" if membership churn won that
            // race. Prefer the authoritative live row, then any valid fallback
            // (deep link/search/remap) that already resolved this detail.
            if let live = SessionFocus.snapshotCandidate(
                id,
                candidates: sessions,
                id: { $0.sessionId }
            ) {
                focusedSnapshot = live
            } else if let resolved = session(id) {
                focusedSnapshot = resolved
            }
            let updated = ManualUnread.afterOpening(id, flags: manualUnread)
            if updated != manualUnread {
                manualUnread = updated
                persistManualUnread()
            }
            markOpened(id)
            // A session opened from a search result lives only in `searchResults`,
            // which is rebuilt on every keystroke and emptied the moment the query
            // is cleared. Latch a display copy now, or editing the search field
            // while its detail view is on screen collapses that view back to
            // "Opening session…". Only when nothing more authoritative holds it.
            if !sessions.contains(where: { $0.sessionId == id }),
               deepLinkSession?.sessionId != id,
               let hit = searchResults.first(where: { $0.sessionId == id }) {
                deepLinkSession = hit
            }
            if searchResults.contains(where: { $0.sessionId == id }),
               let source = settings.hosts.first(where: { host in
                   searchPagesByHost[host.id]?.contains(where: { $0.sessionId == id }) == true
               }) {
                deepLinkTranscriptSource = (id, source.id)
            }
        }
        guard focusedID != id else { return }
        focusedID = id
    }

    /// Release focus when a detail view leaves the screen. Guarded so a stale
    /// view's disappearance can't blur a newer session's focus. Without this,
    /// `focusedID` outlived the detail view and every later streamed message got
    /// auto-marked seen — idle sessions never surfaced as Unread.
    func blur(_ id: String) {
        guard !id.isEmpty else { return }
        focusedID = SessionFocus.afterDisappearing(id, focusedID: focusedID)
    }

    /// Mark a session's newest known message as seen, and persist. Called when the
    /// session is opened and as it streams while on screen, so it clears from the
    /// "Unread" group. No-op for local placeholder ids (not real sessions yet).
    ///
    /// The list preview and loaded transcript can each be fresher than the other:
    /// history may lag the row the user just tapped, while the live stream may run
    /// ahead of the next list poll. `ReadState` orders their actual messages by
    /// timestamp and uses the list row as the conservative tie/fallback.
    private func markOpened(_ id: String) {
        guard !id.hasPrefix("local-") else { return }
        let newest = ReadState.messageIDToMarkSeen(
            sessionLatest: session(id)?.last,
            loadedTranscriptLatest: transcripts[id]?.last
        )
        markSeen(id, messageID: newest)
    }

    /// Record `messageID` as the newest message seen for `id`. A nil id means the
    /// session has no messages yet — nothing to mark, and `isUnread` already treats
    /// that as read.
    private func markSeen(_ id: String, messageID: String?) {
        guard let messageID, !messageID.isEmpty else { return }
        guard lastSeenMessageID[id] != messageID else { return }   // no redundant writes
        lastSeenMessageID[id] = messageID
        persistSeen(mirroredUpdates: [(id, messageID)])
    }

    private func persistSeen(mirroredUpdates: [(String, String)] = []) {
        UserDefaults.standard.set(lastSeenMessageID, forKey: Self.lastSeenKey)
        for (sessionID, messageID) in mirroredUpdates {
            mirrorReadState(sessionID: sessionID, messageID: messageID)
        }
    }

    private func persistManualUnread() {
        UserDefaults.standard.set(Array(manualUnread), forKey: Self.manualUnreadKey)
    }

    func isManuallyUnread(_ id: String) -> Bool {
        manualUnread.contains(id)
    }

    func markUnread(_ id: String) {
        guard ManualUnread.canMarkUnread(id) else { return }
        guard manualUnread.insert(id).inserted else { return }
        persistManualUnread()
        if id == focusedID { focusedID = nil }
    }

    func markRead(_ id: String) {
        let removed = manualUnread.remove(id) != nil
        if removed { persistManualUnread() }
        markOpened(id)
    }

    /// Mark every currently-unread session's newest message as seen, clearing the
    /// "Unread" group in one tap. Persists once. Drives the list's "Mark all read".
    func markAllRead() {
        var updates: [(String, String)] = []
        let unreadSessions = sessions.filter { group(for: $0) == .unread }
        if !manualUnread.isEmpty {
            manualUnread.removeAll()
            persistManualUnread()
        }
        for s in unreadSessions {
            guard let sid = s.sessionId, let mid = s.last?.id, !mid.isEmpty else { continue }
            lastSeenMessageID[sid] = mid
            updates.append((sid, mid))
        }
        if !updates.isEmpty { persistSeen(mirroredUpdates: updates) }
    }

    /// One-shot migration off the old mtime-based read-state (`lfg.lastOpenedAt`).
    ///
    /// For each session the viewer had opened, decide read-ness the way the old
    /// scheme *meant* to — comparing the last **message** timestamp against the open
    /// time, not the transcript's mtime — and seed `lastSeenMessageID` accordingly.
    /// Sessions that were genuinely unread stay unread; sessions that only looked
    /// unread because their file was touched become read, which is the whole point.
    /// Runs on the first refresh that has sessions, then never again.
    private func migrateReadState() {
        guard needsReadStateMigration, !sessions.isEmpty else { return }
        var updates: [(String, String)] = []
        for s in sessions {
            guard let sid = s.sessionId, let opened = lastOpenedAt[sid] else { continue }
            guard let mid = s.last?.id, !mid.isEmpty else { continue }
            guard lastSeenMessageID[sid] == nil else { continue }   // never clobber
            if !ReadState.isUnread(lastMessageAt: s.last?.ts, lastOpenedAt: opened) {
                lastSeenMessageID[sid] = mid
                updates.append((sid, mid))
            }
        }
        persistSeen(mirroredUpdates: updates)
        UserDefaults.standard.set(true, forKey: Self.migratedKey)
        needsReadStateMigration = false
    }

    /// Internal (not private) so `LFGTests` can drive it.
    func apply(_ event: LiveEvent) {
        switch event {
        case .message(let sid, let m):
            var set = seen[sid] ?? []
            let key = m.stableID
            if set.contains(key) { return }
            set.insert(key); seen[sid] = set
            transcripts[sid, default: []].append(m)
            bumpTranscript(sid)
            writeThrough { store in
                try await store.appendMessages(sessionId: sid, [m])
            }
            // Keep the session on screen marked read as its output streams in, so
            // a turn that completes while you're watching doesn't resurface it as
            // unread when you leave the detail view.
            if SessionFocus.isFocused(sid, focusedID: focusedID) {
                // The event itself is authoritative and may be ahead of both the
                // REST row and a history page merge. Mark it directly so the next
                // lagging list poll cannot resurrect it as unread.
                markSeen(sid, messageID: m.id)
            }
            // A real user turn just landed — drop any optimistic bubble it fulfils.
            if m.role == "user" { reconcilePending(sid) }
        case .reset(let sid):
            if transcripts[sid]?.isEmpty == false { loadHistory(sid) }
        case .prompt(let sid, let prompt):
            // Equality-guarded: an unconditional write dirties `prompts` for
            // @Observable even when nothing changed, and every dirty fires
            // SessionDetailView's `onChange(of: prompt)` → animated scrollTo over
            // a LazyVStack holding the whole transcript. The server no longer
            // republishes a prompt whose only difference is its pane-scraped
            // `context`, but this is the cheap defence in depth: a repeat prompt
            // event must cost the open session nothing. See
            // `.claude/diagnosis-needs-input-slow-transcript-20260806.md`.
            // Stamp before the equality guard: a repeated assertion is still the
            // journal speaking, and it must keep out-voting the REST baseline
            // (which is only a fallback for what the journal never said).
            promptStatedAt[sid] = Date()
            guard prompts[sid] != prompt else { return }
            if let prompt { prompts[sid] = prompt } else { prompts[sid] = nil }
        case .busy(let sid, let value):
            busy[sid] = value
            // Remember WHEN the journal spoke, so the REST baseline stands down —
            // but only for as long as this value can still be the fresher one.
            // See `busyStatedAt`.
            busyStatedAt[sid] = Date()
        case .queue(let sid, let q):
            queues[sid] = q
            correlatePending(sid, q)
        case .queueAck(let sid, let ack):
            applyQueueAck(sid: sid, ack: ack)
        case .browserFrame(let frame):
            guard Self.browserPreviewEnabled else { break }
            browserFrames[frame.sessionId] = frame
        case .heartbeat:
            break
        }
    }

    // MARK: Derived view state

    enum Group: Int, CaseIterable {
        // `restarting` sits next to `working` on purpose: that's the section the
        // row lands in seconds later, so a revived session moves one hop rather
        // than jumping the length of the list.
        case needsInput, blocked, restarting, working, unread, idle, closed
        var title: String {
            switch self {
            case .needsInput: return "Needs you"
            case .blocked: return "Paused"
            case .restarting: return "Restarting"
            case .working: return "Working"
            case .unread: return "Unread"
            case .idle: return "Idle"
            case .closed: return "Closed"
            }
        }
    }

    func group(for s: Session) -> Group {
        // Two tiers sit OUTSIDE the shared ladder because nothing else can compute
        // them: `closed` needs the cross-host live set, and `unread` is
        // device-local (it depends on what THIS device has seen and is focused on).
        // Everything between them is the one ladder in `SessionDisplayState`,
        // shared with `FleetActivitySnapshot` and mirrored on the server — so the
        // list and the Live Activity can no longer disagree.
        let sid = s.sessionId
        if let sid, isEnding(sid), let group = endingGroups[sid] { return group }
        // Ahead of `closed` for the same reason `closed` sits outside the shared
        // ladder — only this client knows a revival is in flight. Without it, a
        // session you just woke reads "Closed" for the whole resume round-trip
        // (up to ~6s of server-side pidfile polling) and the tap looks ignored.
        if let sid, restarts.isRestarting(sid, now: Date()) { return .restarting }
        if s.closed { return .closed }
        switch SessionDisplayState.resolve(
            promptPresent: sid.map { prompts[$0] != nil } ?? false,
            blocked: s.isBlocked,
            busy: ChildAgentActivity.parentIsRunning(
                parentBusy: sid.map { busy[$0] == true } ?? false,
                agents: sid.flatMap { childAgentsBySession[$0] } ?? [],
                reportedRunningCount: s.runningChildAgentCount
            )
        ) {
        case .needsInput: return .needsInput
        case .blocked: return .blocked
        case .working: return .working
        case .idle: break // fall through to the device-local unread tiers
        }
        if let sid, manualUnread.contains(sid) { return .unread }
        // Completed (idle) but its newest message isn't the newest one this device
        // has seen → "Unread". The session on screen is excluded (you're reading it
        // right now, even before its stream stamps it read).
        if let sid = s.sessionId, !SessionFocus.isFocused(sid, focusedID: focusedID),
           ReadState.isUnread(lastMessageID: s.last?.id, lastSeenMessageID: lastSeenMessageID[sid]) {
            return .unread
        }
        return .idle
    }

    var filteredSessions: [Session] {
        // A scheduled task's edit chat lives in the task's chat sheet, not in Sessions.
        sessions.filter { !sessionCloses.isEnded($0.id) && settings.userFilter.matches($0) && !settings.hiddenDirs.hides(cwd: $0.cwd) && $0.purpose != "task-edit" }
    }

    /// Sessions-tab population. Chat state remains in filteredSessions for its
    /// own badges, notification handling and direct navigation.
    var sessionListSessions: [Session] {
        filteredSessions.filter { belongsInSessionList($0) }
    }

    func belongsInSessionList(_ session: Session) -> Bool {
        SessionListMembership.includes(kind: session.kind, sessionID: session.sessionId,
            parentSessionID: session.parentSessionId, purpose: session.purpose, cwd: session.cwd,
            hideChatSessions: settings.hideChatSessions)
    }

    /// How many LIVE sessions the directory mute list is holding back — the same
    /// population "N running" describes.
    ///
    /// Closed sessions are excluded deliberately. Counting them made the header
    /// read "63 hidden" against a handful of live agents, and worse, the number
    /// climbed every time the closed list paginated — a disclosure that changes
    /// when you scroll teaches the user to ignore it.
    var hiddenLiveSessionCount: Int {
        guard !settings.hiddenDirs.isEmpty else { return 0 }
        return sessions.filter {
            !$0.closed && belongsInSessionList($0) && settings.userFilter.matches($0) && settings.hiddenDirs.hides(cwd: $0.cwd)
        }.count
    }

    /// Every working directory this client has seen a session in — live, optimistic
    /// or closed, across all hosts. Feeds the Settings picker so muting `~/.gbrain`
    /// is a tap on a directory you can see rather than a typed path. Hidden
    /// directories are included, since they are exactly the ones being managed.
    var knownDirectories: [String] {
        var seen = Set<String>()
        for s in sessions {
            guard let p = s.cwd.flatMap(HiddenDirs.normalize) else { continue }
            seen.insert(p)
        }
        return seen.sorted {
            (HiddenDirs.displayName(for: $0).lowercased(), $0) < (HiddenDirs.displayName(for: $1).lowercased(), $1)
        }
    }

    /// Number of sessions currently working (busy) — shown in the top bar.
    ///
    /// Reads the FILTERED list: a count sitting above a list must agree with the
    /// list. (It used to read `sessions`, which also made it disagree with
    /// `unreadCount` whenever a user filter was set.)
    var runningCount: Int {
        sessionListSessions.filter { group(for: $0) == .working }.count
    }

    /// Matches the user filter and status grouping. Host filtering is owned by
    /// `SessionListView`, so the global app badge remains user-filtered only.
    var unreadCount: Int {
        filteredSessions.filter { group(for: $0) == .unread }.count
    }

    func grouped() -> [(Group, [Session])] {
        let visible = sessionListSessions
        return Group.allCases.compactMap { g in
            let items = visible.filter { group(for: $0) == g }
                .sorted { ($0.lastActivityAt ?? 0) > ($1.lastActivityAt ?? 0) }
            return items.isEmpty ? nil : (g, items)
        }
    }

    /// Last live copy of the focused session, retained so its detail view +
    /// composer survive the session dropping out of the live list (its pane was
    /// reaped while idle — box reboot, host restart). Without this the detail
    /// snaps to "No session selected" the instant the session closes and the
    /// user can't send. A send to this carried-forward session auto-resumes the
    /// conversation server-side and the next refresh replaces it with the live
    /// copy. Not added to `sessions`, so it never shows as a stale list card.
    private var focusedSnapshot: Session?

    /// A closed session being held open because it exists nowhere else the detail
    /// view can find it — `sessions` only holds the closed pages actually paged
    /// in. Two things fill it: a notification deep-link (`openFromNotification`)
    /// and focusing a session that was reached through search (`focus`). Both are
    /// the same need — keep a display copy alive so `session(_:)` can answer.
    private var deepLinkSession: Session?
    /// Read location for the most recent deep link, independent of live ownership.
    private var deepLinkTranscriptSource: (sessionID: String, hostID: String)?

    func session(_ id: String) -> Session? {
        if let s = sessions.first(where: { $0.sessionId == id }) { return s }
        // A placeholder that has just been remapped to its server id: resolve
        // through, so the detail view keeps rendering across the swap instead of
        // falling back to "Opening session…".
        if let real = remappedIds[id], let s = sessions.first(where: { $0.sessionId == real }) { return s }
        if id == focusedID, let snap = focusedSnapshot, snap.sessionId == id { return snap }
        if let dl = deepLinkSession, dl.sessionId == id { return dl }
        // Reached through search. `SessionListView` renders a UNION of
        // `filteredSessions` and `searchResults` — the host matches over every
        // transcript it has, not over the pages in memory — so a row can be
        // tappable while existing in NEITHER `sessions` nor any slot above.
        // Without this the tap set a selection that resolved to nil and the
        // detail column sat on `DetailLoading` ("Opening session…") forever, with
        // nothing to retry it. Deliberately LAST: a session that is also live
        // must resolve to its live copy, never to a closed stand-in.
        if let hit = searchResults.first(where: { $0.sessionId == id }) { return hit }
        return nil
    }

    // MARK: Steering actions (optimistic where useful, then refresh)

    private var historyTasks: [String: Task<Void, Never>] = [:]

    /// Kick off a full-history load in a *store-owned* task so it runs to
    /// completion even if the detail view churns or the user navigates away
    /// mid-load (a view-bound `.task` would cancel the in-flight request,
    /// leaving only the live-stream backfill — i.e. "only a few messages").
    func loadHistory(_ id: String) {
        #if DEBUG
        if seedS2ViewFixture(id) { return }
        #endif
        // Placeholder sessions have no server-side transcript yet — skip the
        // fetch (it would 404) until the create reconciles to a real id.
        guard !id.isEmpty, !id.hasPrefix("local-"), historyTasks[id] == nil else { return }
        historyTasks[id] = Task { [weak self] in
            await self?.ensureHistory(id)
            self?.historyTasks[id] = nil
        }
    }

    /// Load the session's full transcript and merge it with anything the live
    /// stream already delivered (deduped by stable id, sorted by timestamp).
    /// Loads the whole history — not just a recent window — so the user's own
    /// prompts show even in long, tool-heavy sessions where they'd otherwise be
    /// older than the live-stream backfill window.
    func ensureHistory(_ id: String) async {
        #if DEBUG
        if Self.s2ViewFixtureMode != nil, id.hasPrefix("s2fx-") { return }
        #endif
        beginHistoryLoad(id)
        defer { endHistoryLoad(id) }

        // Paint from disk BEFORE touching the network.
        //
        // This used to run only when no host was reachable or after a page
        // failed — i.e. the local copy was treated as a fallback for being
        // offline. But the slowest open is not the offline one, it is the
        // online-but-far-away one: a cold launch on a relayed path showed
        // "Connecting to live transcript…" for as long as the first page took,
        // while a complete copy of that transcript sat in GRDB. Reading it first
        // costs one local query and makes a previously-opened session paint
        // immediately whether or not the network is up; the network pages then
        // merge on top, deduped by stable id (`TranscriptMerge`), so nothing is
        // lost and nothing doubles.
        await hydrateTranscriptFromStoreIfEmpty(id)

        // A READ: route to any reachable host, not to the (possibly down) owner.
        guard let client = readClient(forSession: id) else { return }
        do {
            try await consumeHistoryPages(from: client, sessionID: id)
        } catch {
            // The paging iterator already retried the failed cursor once. Do not
            // create another iterator here: that would restart at the newest page
            // and amplify a slow older-page timeout by redownloading everything.
            ConnectionLog.shared.log(
                .probe, "history page retry failed for \(id.prefix(8)) — \(LFGClient.describe(error))")
            await hydrateTranscriptFromStoreIfEmpty(id)
            return
        }
    }

    func isHistoryLoading(_ id: String) -> Bool {
        historyLoadingSessionIDs.contains(id)
    }

    private func beginHistoryLoad(_ id: String) {
        historyLoadCounts[id, default: 0] += 1
        historyLoadingSessionIDs.insert(id)
    }

    private func endHistoryLoad(_ id: String) {
        let remaining = max(0, (historyLoadCounts[id] ?? 1) - 1)
        if remaining == 0 {
            historyLoadCounts[id] = nil
            historyLoadingSessionIDs.remove(id)
        } else {
            historyLoadCounts[id] = remaining
        }
    }

    /// Consume one bounded network response at a time. `MessageHistoryPages` is
    /// pull-based, so this merge completes before the older-page request starts:
    /// a long Cloudflare transcript becomes visible after its newest page rather
    /// than after the entire multi-megabyte history has crossed the tunnel.
    private func consumeHistoryPages(from client: LFGClient, sessionID id: String) async throws {
        for try await page in client.messageHistoryPages(id, limit: 5_000, pageSize: 500) {
            mergeHistoryPage(page, sessionID: id)
        }
    }

    /// Merge one history page into the rendered transcript.
    ///
    /// This used to rebuild a `[String: SessionMessage]` of the WHOLE transcript
    /// and re-sort all of it, for every page — O(n log n) plus two full
    /// allocations per page, on the MainActor, while the user was scrolling, and
    /// growing more expensive with each page. `TranscriptMerge` does it in O(m)
    /// for the ordinary "older page prepends" case (and O(n + m) if timestamps
    /// genuinely interleave) by using the fact that both sides are already
    /// ordered. `seen` is carried through the same call instead of being rebuilt
    /// from the merged keys, which was the other per-page O(n) pass.
    private func mergeHistoryPage(_ messages: [SessionMessage], sessionID id: String) {
        let result = TranscriptMerge.merge(
            existing: transcripts[id] ?? [],
            existingIDs: seen[id] ?? [],
            page: messages
        )
        transcripts[id] = result.messages
        bumpTranscript(id)
        seen[id] = result.ids
        writeThrough { store in
            try await store.appendMessages(sessionId: id, messages)
        }
        reconcilePending(id)
    }

    // MARK: Optimistic sends

    /// Build a display `Session` for a closed/resumable transcript. `closed` marks
    /// it so `group(for:)` files it under "Closed" and the send path treats a
    /// message to it as a wake-up (server auto-resumes on send).
    ///
    /// `closed` is carried from the server's `ResumableSession.closed` rather than
    /// hardcoded, so the server stays the one authority on session state — the
    /// same as `busy` and `status`. Callers must pass rows that already survived
    /// `MultiHost.reconcileResumable`, which is what turns the server's
    /// "closed on this host" into "closed anywhere".
    private static func closedSession(from r: ResumableSession) -> Session {
        var session = Session(
            sessionId: r.sessionId,
            title: (r.title?.isEmpty == false ? r.title! : "Session"),
            agent: r.agent ?? "claude",
            // Carried through so the new-session screen can default its model
            // from a directory whose sessions have all ended — the common case
            // when you are starting a new one. See `AgentModelSelection.inferred`.
            model: r.model,
            project: r.project,
            cwd: r.cwd,
            lastUserText: r.lastUserText,
            lastActivityAt: r.mtime,
            closed: r.closed,
            task: r.task)
        // A closed task edit chat keeps its tag, so Sessions still leaves it out.
        session.purpose = r.purpose
        return session
    }

    /// Remove optimistic bubbles whose text now appears as a real user turn in the
    /// transcript — the live message took over, so the placeholder is done.
    private func reconcilePending(_ sid: String) {
        guard let pend = pendingSends[sid], !pend.isEmpty else { return }
        let remaining = pend.filter { p in
            !OptimisticSendReconciliation.containsMatchingUserTurn(
                matchText: p.matchText,
                sentAt: p.ts,
                in: transcripts[sid] ?? [])
        }
        if remaining.count != pend.count {
            let kept = Set(remaining.map(\.id))
            for p in pend where !kept.contains(p.id) { retireOutbox(p) }
            pendingSends[sid] = remaining
        }
    }

    /// Drive optimistic bubbles from the server's outbound-queue status, but only
    /// remove a bubble after the matching user turn is present in this client's
    /// local transcript. The server marks an item `delivered` when it has reached
    /// the server-side transcript; the local live stream/history fetch may lag
    /// behind that, so delivered/vanished queue items trigger a history fetch
    /// instead of creating a visible gap.
    private func correlatePending(_ sid: String, _ q: [QueueItem]) {
        guard let pend = pendingSends[sid], !pend.isEmpty else { return }
        var needsHistory = false
        var retired: [PendingSend] = []
        let remaining: [PendingSend] = pend.compactMap { p in
            guard let item = OptimisticSendReconciliation.matchingQueueItem(
                matchText: p.matchText,
                in: q
            ) else {
                guard p.serverQueueID != nil else { return p }
                if OptimisticSendReconciliation.containsMatchingUserTurn(
                    matchText: p.matchText,
                    sentAt: p.ts,
                    in: transcripts[sid] ?? []) {
                    retired.append(p)
                    return nil
                }
                // A previously linked queue item vanished before the matching
                // local turn arrived. Keep the optimistic bubble and fetch the
                // transcript; the poll safety net will retry if this fetch races.
                needsHistory = true
                return p
            }
            if item.status == "delivered" {
                if OptimisticSendReconciliation.containsMatchingUserTurn(
                    matchText: p.matchText,
                    sentAt: p.ts,
                    in: transcripts[sid] ?? []) {
                    retired.append(p)
                    return nil
                }
                needsHistory = true
            }
            var p2 = p
            p2.serverQueueID = item.id
            p2.failed = item.isFailed
            return p2
        }
        for p in retired { retireOutbox(p) }
        if remaining != pend { pendingSends[sid] = remaining }
        if needsHistory { loadHistory(sid) }
    }

    /// Apply a journal `queue` ack to the matching optimistic row.
    ///
    /// `delivered` does NOT unconditionally drop the row — it defers to
    /// `QueueAckResolution`, the same "only once the turn is in THIS client's
    /// transcript" rule `correlatePending` follows. The resume path is why:
    /// the server records a woken session's kickoff message as `delivered` and
    /// acks it the moment it accepts the resume (`recordImmediateMessage`),
    /// which is seconds before the revived agent writes the turn — and, for
    /// Claude, into a different sessionId. Removing on the ack alone left the
    /// message showing nowhere at all until history caught up.
    private func applyQueueAck(sid: String?, ack: QueueAck) {
        let preferredSid = sid ?? ack.sid
        let location = pendingLocation(clientId: ack.clientId, preferredSid: preferredSid)
        let landed = location.map { loc in
            OptimisticSendReconciliation.containsMatchingUserTurn(
                matchText: pendingSends[loc.sid]?.first { $0.id == loc.pid }?.matchText ?? "",
                sentAt: pendingSends[loc.sid]?.first { $0.id == loc.pid }?.ts,
                in: transcripts[loc.sid] ?? [])
        } ?? false

        switch QueueAckResolution.resolve(ackKind: ack.kind, transcriptHasMatchingUserTurn: landed) {
        case .remove:
            if let location {
                removePending(location.sid, location.pid)
                loadHistory(location.sid)
            }
            markOutboxStateEventually(ack.clientId, state: "delivered")
        case .awaitTranscript:
            // Keep the row exactly as it is (queued, in the strip) and pull the
            // transcript; the stream or this fetch brings the turn, and
            // reconcile retires the row in the same pass the real bubble appears.
            if let target = location?.sid ?? preferredSid, !target.isEmpty { loadHistory(target) }
            markOutboxStateEventually(ack.clientId, state: "delivered")
        case .markFailed:
            if let location {
                mutatePending(location.sid, location.pid) {
                    $0.failed = true
                    $0.confirmed = true
                    $0.queuedForResume = false
                    if let msgId = ack.msgId { $0.serverQueueID = msgId }
                }
            }
            markOutboxStateEventually(ack.clientId, state: "failed")
        case .ignore:
            break
        }
    }

    /// Poll-based safety net (runs on the 3s refresh): for any session with
    /// outstanding optimistic sends, fetch its queue directly and reconcile.
    /// Catches deliveries even when the live `queue` event was missed (stream
    /// stalled/reconnecting), so a pending bar can't get stuck after the agent
    /// has actually picked the message up. Also refreshes the transcript for a
    /// session whose pending just cleared, so the real user bubble is present.
    private func reconcilePendingViaQueue() async {
        let sids = Array(pendingSends.keys)
        for sid in sids {
            guard pendingSends[sid]?.isEmpty == false else { continue }
            // Skip sessions whose owning host is down: this loop is sequential, and a
            // black-holed host would stall every later session behind a full timeout.
            if let owner = host(forSession: sid), hostStateByHost[owner.id]?.isLive != true { continue }
            guard let client = client(forSession: sid) else { continue }
            guard let q = try? await client.queue(sid) else { continue }
            queues[sid] = q
            correlatePending(sid, q)
        }
    }

    /// Per-send history pollers, keyed by the send's clientId. See
    /// `watchForTurnLanding`.
    private var resumeLandingWatchers: [String: Task<Void, Never>] = [:]
    private static let resumeLandingInterval: Duration = .seconds(2)
    private static let resumeLandingTicks = 30   // → give up after ~60s
    /// The first few ticks run fast, because the window this closes for a kickoff
    /// is only about a second wide (the transcript 404s for ~1s after create) and
    /// the agent's first output can land inside it — a 2s first look is long enough
    /// for the user to watch their own message sit under the reply.
    private static let landingWarmupInterval: Duration = .milliseconds(500)
    private static let landingWarmupTicks = 4

    /// Poll a session's history until this send's user turn shows up — nothing
    /// else will do it. Used for the two sends whose turn the journal structurally
    /// cannot announce: a resume, and a brand-new session's kickoff.
    ///
    /// **Resume.** The journal doesn't reliably announce the revived agent's first
    /// turns: the pane the pump was watching was reaped, and after an **id-stable**
    /// resume the session keeps its id, so the pump's message baseline for it can
    /// already sit past the bytes the new pane writes — no `message` event is
    /// emitted at all. Verified live: the turn and the agent's reply were on disk
    /// within seconds while the client sat on a stale two-message transcript until
    /// something forced a re-read.
    ///
    /// **Kickoff.** `journal-pump.ts` starts a session it has just discovered at
    /// the file's CURRENT size ("journal only what's next"), and the harness has
    /// already written the kickoff user turn by then — so that turn is *never*
    /// journaled. The one history fetch the detail view makes can't cover it
    /// either: measured live, `POST /api/sessions/new` returns in ~300ms and the
    /// messages endpoint 404s ("session transcript not found") for ~1s after that,
    /// so the fetch lands in the gap and `ensureHistory` gives up silently. The
    /// kickoff bubble then hung below the assistant output streaming in above it —
    /// the user's own message rendered at the *bottom* of the conversation — until
    /// leaving and re-entering the session re-ran the fetch.
    ///
    /// In both cases the client's other safety net, `reconcilePendingViaQueue`,
    /// structurally skips the row: it only fetches history for a row that carries a
    /// server queue id, and neither of these has one (their text was the process's
    /// kickoff argument, never a queue entry).
    ///
    /// Bounded and self-cancelling: it stops the moment the row is gone (the
    /// transcript landed and `reconcilePending` retired it), and gives up after
    /// ~60s, leaving the row visibly queued and tappable rather than pretending
    /// the message was received.
    private func watchForTurnLanding(clientId: String) {
        resumeLandingWatchers[clientId]?.cancel()
        resumeLandingWatchers[clientId] = Task { [weak self] in
            for tick in 0 ..< (Self.landingWarmupTicks + Self.resumeLandingTicks) {
                try? await Task.sleep(
                    for: tick < Self.landingWarmupTicks
                        ? Self.landingWarmupInterval
                        : Self.resumeLandingInterval)
                if Task.isCancelled { break }
                guard let self else { return }
                // The row moves id when Claude resumes into a new sessionId, and
                // again when an optimistic create remaps its `local-…` placeholder,
                // so re-resolve it every tick rather than capturing the send-time id.
                guard let loc = self.pendingLocation(clientId: clientId) else { break }
                self.loadHistory(loc.sid)
            }
            self?.resumeLandingWatchers[clientId] = nil
        }
    }

    /// Fold a successful send response into the optimistic row.
    ///
    /// A `resumed` response is deliberately NOT a promotion. All the host has
    /// said is "I have started waking that pane" — the revived agent hasn't
    /// written anything yet, and for Claude the turn will land in a different
    /// sessionId's transcript entirely. Flipping to the accent colour here is
    /// what used to make a woken session's message read as received seconds
    /// before it was; the row stays queued and `reconcilePending` retires it
    /// when the reopened transcript actually carries the turn.
    ///
    /// The converse matters too: a send classified as a resume that comes back
    /// as an ordinary send (the pane turned out to be live) drops the resume
    /// framing and takes the normal rules.
    static func applyAcceptance(_ pending: inout PendingSend, _ resp: SendResponse) {
        guard resp.resumed != true else { return }
        pending.queuedForResume = false
        pending.confirmed = true
        // Acceptance retires every failure marker a previous attempt left behind.
        //
        // This is what produced "Not sent" warnings with no queued message: a
        // first attempt fails transiently, `settleSendFailure` marks the row
        // `failed`/`queuedOffline`, a later redelivery SUCCEEDS and lands here —
        // and the row stayed flagged, because acceptance only ever set
        // `confirmed`. `retryOutboxRow`'s own success path cleared them by hand;
        // every other success path did not. The server taking the message is
        // proof it is no longer un-sent, so clear it here, once, for all callers.
        pending.failed = false
        pending.queuedOffline = false
        pending.failureReason = nil
        // Link to the server queue id right away so the message can be
        // removed / edited / sent-now while it's still pending.
        if let qid = resp.msg?.id { pending.serverQueueID = qid }
        // The response is the authority on whether this actually queued: a queue
        // id means it waits for the current turn, no queue id means the agent
        // took it directly. Corrects the optimistic guess made from local `busy`
        // at send time.
        pending.queuedBehindTurn = resp.msg?.id != nil
    }

    private func mutatePending(_ sid: String, _ pid: String, _ body: (inout PendingSend) -> Void) {
        guard var pend = pendingSends[sid], let i = pend.firstIndex(where: { $0.id == pid }) else { return }
        body(&pend[i]); pendingSends[sid] = pend
    }

    private func removePending(_ sid: String, _ pid: String) {
        pendingSends[sid]?.removeAll { $0.id == pid }
    }

    /// Show a just-started (or resumed) session's kickoff prompt optimistically —
    /// the same pending → user-bubble handoff as an in-session send — so the first
    /// message appears as the user's message right away instead of only once the
    /// agent records it. The session is created with this text as its prompt, so
    /// the real user turn lands shortly and reconciles the placeholder away.
    ///
    /// Returns the row's id so the caller can watch it land
    /// (`watchForTurnLanding`); nil when there was nothing to add.
    @discardableResult
    func addPending(_ sid: String, text: String, displayText: String? = nil) -> String? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = displayText?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? typed
        guard !display.isEmpty else { return nil }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let pid = UUID().uuidString
        pendingSends[sid, default: []].append(
            PendingSend(id: pid, displayText: display, matchText: typed, ts: nowMs, showSent: true))
        reconcilePending(sid)
        return pendingSends[sid]?.contains { $0.id == pid } == true ? pid : nil
    }

    /// Resend a failed optimistic message. If we know its server queue id, retry
    /// that queued entry; otherwise (the original HTTP send never landed) resend.
    /// - Parameter trigger: defaults to `.userInitiated` because the Retry and
    ///   "Send now" buttons are the callers a reader expects. The one automatic
    ///   caller — `resendFailedSends` — must say so, and that is the whole point:
    ///   this function is the second POST boundary for outbox rows, and it was
    ///   the unguarded one that delivered a three-day-old message into a live
    ///   session on cold launch.
    func retryPending(
        _ sid: String,
        _ pending: PendingSend,
        trigger: OutboxSendTrigger = .userInitiated
    ) async {
        // A placeholder whose session never got created: re-attempt the create,
        // not a send (there's no session on the server to send to yet).
        if let req = pendingCreates[sid] {
            mutatePending(sid, pending.id) { $0.failed = false }
            busy[sid] = true
            await attemptCreate(
                sid,
                req,
                on: pendingCreateHost[sid],
                attachments: pendingCreateAttachments[sid] ?? []
            )
            return
        }
        let clientId = pending.clientId ?? pending.id
        #if DEBUG
        // Fixture sessions (`s2fx-*`) do not exist on any host: never send them.
        if sid.hasPrefix("s2fx-") { return }
        #endif
        // Boundary check — before any state is mutated, so a refused row keeps
        // its failed/Retry chrome exactly as the user left it.
        guard await outboxSendPermitted(clientId: clientId, trigger: trigger) else { return }
        mutatePending(sid, pending.id) {
            $0.clientId = clientId
            $0.failed = false
            // Show the attempt as in-flight. An offline-queued row reaches here
            // via "Send now"; leaving it on the static "Queued" capsule would
            // make the tap look like it did nothing.
            $0.queuedOffline = false
        }
        // An upload failure leaves the original bytes in durable sidecars. Retry
        // must re-enter the upload pipeline before it can POST the message; using
        // `pending.matchText` here would resend only the typed text (or nothing).
        if !outboxAttachmentFiles(clientId: clientId).isEmpty,
           let store = localStore,
           let row = try? await store.outbox(clientId: clientId) {
            await retryOutboxRow(row, trigger: trigger)
            return
        }
        if let qid = pending.serverQueueID {
            guard let hostId = routeHostId(forSession: sid),
                  await enqueueOutboxForTransport(clientId: clientId, sessionId: sid, hostId: hostId, text: pending.matchText) else {
                mutatePending(sid, pending.id) { $0.failed = true }
                return
            }
            let ok = await run("Retry", for: sid) { try await $0.retryQueued(sid, messageID: qid) }
            if ok { await markOutboxState(clientId, state: "sent") }
            else {
                // `run` swallowed the error, but a queue retry that threw is the
                // same ambiguous shape as any other: the host may well have
                // taken it. The probe finds the queue entry and resolves.
                await settleSendFailure(clientId: clientId, hostId: hostId, evidence: .from(nil))
            }
        } else if let client = client(forSession: sid) {
            do {
                // Same background transport as the composer send — a retry must
                // survive suspension/kill just like the original attempt.
                guard let hostId = routeHostId(forSession: sid),
                      await enqueueOutboxForTransport(clientId: clientId, sessionId: sid, hostId: hostId, text: pending.matchText) else {
                    mutatePending(sid, pending.id) { $0.failed = true }
                    return
                }
                let req = try client.sendMessageRequest(sid, text: pending.matchText, clientId: clientId)
                let respData = try await BackgroundSender.shared.post(req, label: clientId)
                let resp = LFGClient.decodeSendResponse(respData)
                await markOutboxState(clientId, state: "sent")
                applyResume(from: sid, resp, on: hostId)
                let eff = (resp.resumed == true ? resp.sessionId : nil) ?? sid
                mutatePending(eff, pending.id) {
                    $0.clientId = clientId
                    Self.applyAcceptance(&$0, resp)
                }
                if resp.resumed == true { watchForTurnLanding(clientId: clientId) }
                await refresh(); reconcilePending(eff)
            } catch {
                await settleSendFailure(clientId: clientId, hostId: routeHostId(forSession: sid),
                                        evidence: .from(error))
            }
        }
    }

    /// Run a per-session steering op against the host that OWNS the session, then
    /// refresh. Routing through `client(forSession:)` is what makes every action
    /// (send/close/interrupt/…) hit the right machine in a multi-host setup.
    @discardableResult
    func run(_ label: String, for id: String, _ op: @escaping (LFGClient) async throws -> Void) async -> Bool {
        // A routing miss used to return `false` in silence, which is the worst
        // of the invisible-failure cases: the action never left the phone, so
        // there is not even a server-side trace to find later.
        guard let client = client(forSession: id) else {
            lastError = "\(label) failed: no host is currently routed for this session."
            return false
        }
        do { try await op(client); await refresh(); return true }
        catch { lastError = "\(label) failed: \(error.localizedDescription)"; return false }
    }

    /// If a send auto-resumed a session whose pane had been reaped, carry a live
    /// display copy forward immediately. Claude returns a new id, so keyed state
    /// must be remapped; codex resumes in place, so the id-stable path still has
    /// to flip `closed` off and suppress the stale closed row until polling sees
    /// the live pane.
    private func applyResume(from old: String, _ resp: SendResponse, on hostId: String) {
        guard resp.resumed == true else { return }
        carryForwardResume(from: old, to: resp.sessionId, on: hostId)
    }

    /// Resume responses mean the session is no longer just a closed transcript,
    /// regardless of whether the agent minted a new id. Keep the detail/list from
    /// rendering "Closed" during the 1-6s gap before the revived pane appears in
    /// `/api/sessions`.
    private func carryForwardResume(from old: String, to returnedId: String?, on hostId: String) {
        let new = (returnedId?.isEmpty == false ? returnedId : nil) ?? old
        sessionCloses.clearEnded(old)
        sessionCloses.clearEnded(new)
        // A closed session is host-agnostic, but the resume response tells us
        // exactly which host now owns the revived pane. Persist that ownership
        // before any follow-up action can run. Codex resumes with the SAME id;
        // without this assignment, End/Stop immediately after resume had no
        // route, returned false locally, and never reached the server.
        hostBySession[new] = hostId
        // Carry the just-resumed session forward under its new live id so the open
        // detail doesn't blank out during the 1–6s the revived pane takes to
        // appear in the live list. Cleared on the next refresh once it's live.
        if var carried = session(old) {
            carried.sessionId = new
            carried.closed = false
            deepLinkSession = carried
        }
        if old == new {
            resumedIds.insert(old)
            pendingResumes[old] = Date()
            if let i = sessions.firstIndex(where: { $0.sessionId == old }) {
                sessions[i].closed = false   // id-stable resume: same row is now reviving
            }
        } else {
            remap(from: old, to: new)
        }
        requestSelection(new)   // move/open the detail at the live id
    }

    func send(_ id: String, _ text: String) async {
        guard let client = client(forSession: id) else { return }
        let clientId = UUID().uuidString
        guard let hostId = routeHostId(forSession: id),
              await enqueueOutboxForTransport(clientId: clientId, sessionId: id, hostId: hostId, text: text) else {
            return
        }
        do {
            let resp = try await client.sendMessage(id, text: text, clientId: clientId)
            await markOutboxState(clientId, state: "sent")
            applyResume(from: id, resp, on: hostId)
            await refresh()
        } catch {
            lastError = "Send failed: \(error.localizedDescription)"
            await markOutboxState(clientId, state: "failed")
        }
    }

    // Sends in flight, keyed so the store retains them. A send must outlive the
    // view that started it: leaving the session view, popping the nav stack, or
    // backgrounding the app must NOT drop the message mid-delivery.
    private var inflightSends: [UUID: Task<Void, Never>] = [:]

    /// Fire a send that is owned by the store (app-lifetime), not the calling
    /// view. The work is retained in `inflightSends` so leaving the session view
    /// or popping the nav stack can't cancel it. Crucially, the background-task
    /// assertion is taken SYNCHRONOUSLY here — before this returns and before the
    /// app can be suspended — so pressing Home the instant after tapping send
    /// still grants the in-flight POST a grace period to finish. (Taking it
    /// inside the async Task would race the suspension and lose the message.)
    func dispatchSend(_ id: String, text: String, attachments: [ComposerAttachment]) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["LFG_SEND_FOLLOW_FIXTURE"] == "1" {
            dispatchSendFollowFixture(id, text: text)
            return
        }
        #endif

        // Snapshot how this send should present BEFORE the optimistic busy write
        // below. Reading `busy[id]` later inside the Task classifies every idle
        // send as queued-behind-turn, briefly inserts a pending strip, and grows
        // the measured bottom chrome under the transcript.
        let presentationAtDispatch = outgoingSendPresentation(for: id)
        // Optimistic "running", matching the optimistic bubble that already
        // appears. Measured on a live host: the keystrokes land at ~740ms and the
        // journal pump reports the turn at ~1490ms, so without this the row sits
        // visibly idle for a second and a half after you hit send — long enough
        // to read as "it didn't take". The authoritative busy event overwrites
        // this within the second either way.
        //
        // Not for a host that is known down: that send is queued, not run, and
        // claiming otherwise would contradict the "will send when it's back"
        // notice sitting directly above the composer.
        let ownerKnownDown = host(forSession: id).map { !isNotKnownDown($0) } ?? false
        if !ownerKnownDown { busy[id] = true }
        // Sending is the user moving on from the previous turn, which is what
        // makes that turn's finished child agents stale. Stamped even when the
        // host is down: the send is queued and will run, and either way the
        // user has stopped caring about the last turn's agents.
        lastUserSendAt[id] = Date().timeIntervalSince1970 * 1000
        let app = UIApplication.shared
        var bg: UIBackgroundTaskIdentifier = .invalid
        bg = app.beginBackgroundTask(withName: "lfg.send") {
            if bg != .invalid { app.endBackgroundTask(bg); bg = .invalid }
        }
        let key = UUID()
        inflightSends[key] = Task { [weak self] in
            await self?.sendWithAttachments(
                id,
                text: text,
                attachments: attachments,
                presentationAtDispatch: presentationAtDispatch
            )
            self?.inflightSends[key] = nil
            if bg != .invalid { app.endBackgroundTask(bg); bg = .invalid }
        }
    }

    #if DEBUG
    /// Seed two idle sessions without touching a host. The first deliberately has
    /// a stale loaded transcript behind its list preview, reproducing the unread
    /// resurrection that occurred after navigating away from its detail.
    func installUnreadSessionFixture() {
        let unreadID = "fixture-unread-session"
        let otherID = "fixture-other-session"
        let stale = SessionMessage(
            id: "fixture-unread-message-1",
            role: "assistant",
            kind: "text",
            text: "An older locally loaded reply.",
            ts: 1
        )
        let latest = SessionMessage(
            id: "fixture-unread-message-2",
            role: "assistant",
            kind: "text",
            text: "The latest reply shown by the session list.",
            ts: 2
        )
        let other = SessionMessage(
            id: "fixture-other-message-1",
            role: "assistant",
            kind: "text",
            text: "A second session used to navigate away and back.",
            ts: 1
        )

        sessions = [
            Session(
                sessionId: unreadID,
                title: "Unread persistence regression",
                agent: "claude",
                cwd: "/tmp/lfg-unread-fixture",
                lastActivityAt: 2,
                busy: false,
                last: latest
            ),
            Session(
                sessionId: otherID,
                title: "Other idle session",
                agent: "codex",
                cwd: "/tmp/lfg-unread-fixture",
                lastActivityAt: 1,
                busy: false,
                last: other
            )
        ]
        transcripts[unreadID] = [stale]
        transcripts[otherID] = [other]
        bumpTranscript(unreadID); bumpTranscript(otherID)
        seen[unreadID] = [stale.stableID]
        seen[otherID] = [other.stableID]
        lastSeenMessageID[unreadID] = stale.id
        lastSeenMessageID[otherID] = other.id
        manualUnread.remove(unreadID)
        manualUnread.remove(otherID)
        persistSeen(mirroredUpdates: [
            (unreadID, stale.id ?? ""),
            (otherID, other.id ?? "")
        ])
        persistManualUnread()
        bumpTranscript(unreadID)
        bumpTranscript(otherID)
    }

    /// Seed the real detail view without touching a host. The companion launch
    /// mode exercises composer focus, optimistic insertion, scroll targeting,
    /// and real-turn reconciliation through the shipping view hierarchy.
    func installSendFollowFixture() -> Session {
        let id = "local-send-follow-fixture"
        var fixtureMessages: [SessionMessage] = []
        for index in 1...36 {
            fixtureMessages.append(SessionMessage(
                id: "fixture-user-\(index)",
                role: "user",
                kind: "text",
                text: "Earlier user message \(index)",
                ts: Double(index * 2)
            ))
            fixtureMessages.append(SessionMessage(
                id: "fixture-assistant-\(index)",
                role: "assistant",
                kind: "text",
                text: "Earlier assistant response \(index). This fixture is intentionally long enough to scroll away from the newest turn.",
                ts: Double(index * 2 + 1)
            ))
        }
        if ProcessInfo.processInfo.environment["LFG_FOLLOWUP_FIXTURE"] == "1" {
            fixtureMessages.append(SessionMessage(
                id: "fixture-followups",
                role: "assistant",
                kind: "text",
                text: """
                I completed the available sections of the form.

                :codex-followup[Complete personal fields]{prompt="Add my date and place of birth, Chinese personal name, and previous-name status to the PDF."}
                • :codex-followup[Prepare signing copy]{prompt="Review the entire form and prepare the final signing copy with all available fields completed."}
                • :codex-followup[Draft return email]{prompt="Draft the email returning this form to View Well and asking them to confirm the remaining fields and charges."}
                """,
                ts: 100
            ))
        }
        let fixture = Session(
            sessionId: id,
            title: "Send follows latest user message",
            agent: "codex",
            cwd: "/tmp/lfg-send-follow-fixture",
            busy: false,
            last: fixtureMessages.last
        )
        sessions = [fixture]
        transcripts[id] = fixtureMessages
        bumpTranscript(id)
        pendingSends[id] = []
        busy[id] = false
        if let overlayMode = ProcessInfo.processInfo.environment["LFG_SESSION_OVERLAY_FIXTURE"] {
            childAgentsBySession[id] = overlayMode == "none" ? [] : [
                ChildAgentSession(id: "fixture-child-active", description: "Check session overlays",
                                  status: overlayMode == "running" ? .running : .completed),
                ChildAgentSession(id: "fixture-child-done", description: "Read the transcript", status: .completed),
                ChildAgentSession(id: "fixture-child-failed", description: "Check an unavailable host", status: .failed),
            ]
            pendingSends[id] = [PendingSend(
                id: "fixture-overlay-queued", displayText: "Keep this queued message above the scrolling transcript",
                matchText: "Keep this queued message above the scrolling transcript",
                ts: Date().timeIntervalSince1970 * 1_000, queuedBehindTurn: true, confirmed: false
            )]
            busy[id] = true
        }
        bumpTranscript(id)
        return fixture
    }

    private func dispatchSendFollowFixture(_ id: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pendingID = "fixture-pending-\(UUID().uuidString)"
        let timestamp = Date().timeIntervalSince1970 * 1_000
        // `LFG_SEND_FOLLOW_FIXTURE_QUEUED=1` sends the way a mid-turn message
        // does: into the pending strip above the composer instead of a bubble,
        // which grows the bottom chrome in the same transaction as the send.
        let queued = ProcessInfo.processInfo.environment["LFG_SEND_FOLLOW_FIXTURE_QUEUED"] == "1"
        pendingSends[id, default: []].append(PendingSend(
            id: pendingID,
            clientId: pendingID,
            displayText: trimmed,
            matchText: trimmed,
            ts: timestamp,
            showSent: !queued,
            queuedBehindTurn: queued,
            confirmed: true
        ))
        busy[id] = true

        Task { @MainActor [weak self] in
            // UI evidence needs enough time to inspect the queued row and open
            // its source-anchored menu. This DEBUG-only flag keeps that state
            // stable without changing the normal fixture or production send.
            let holdQueued = queued
                && ProcessInfo.processInfo.environment[
                    "LFG_SEND_FOLLOW_FIXTURE_HOLD_QUEUED"
                ] == "1"
            try? await Task.sleep(for: holdQueued
                ? .seconds(60)
                : .milliseconds(queued ? 4_000 : 700))
            guard let self else { return }
            self.transcripts[id, default: []].append(SessionMessage(
                id: "fixture-landed-\(pendingID)",
                role: "user",
                kind: "text",
                text: trimmed,
                ts: timestamp + 1
            ))
            self.bumpTranscript(id)
            self.reconcilePending(id)
            self.busy[id] = false
        }
    }
    #endif

    /// Upload any image attachments, then send the text with their paths appended
    /// (Claude Code reads local image paths as image input). The message shows as
    /// an optimistic user bubble immediately — before uploads or the network
    /// round-trip — and is reconciled away once the agent records the real turn.
    private func outgoingSendPresentation(for id: String) -> OutgoingSendPresentation {
        let isClosed = session(id)?.closed == true
        let needsResume = isClosed
            || (!sessions.contains { $0.sessionId == id }
                && (focusedSnapshot?.sessionId == id || deepLinkSession?.sessionId == id))
        return OutgoingSendPresentation.classify(
            hostUnreachable: isOffline(id),
            sessionNeedsResume: needsResume,
            agentBusy: busy[id] == true,
            awaitingPrompt: prompts[id] != nil
        )
    }

    func sendWithAttachments(
        _ id: String,
        text: String,
        attachments: [ComposerAttachment],
        presentationAtDispatch presentation: OutgoingSendPresentation
    ) async {
        guard let client = client(forSession: id) else { return }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !attachments.isEmpty else { return }

        // 1) Show something right now, before any await. `OutgoingSendPresentation`
        //    decides WHICH surface: a send the agent will take immediately becomes
        //    a finished user bubble in the transcript, while a send that has to
        //    wait — mid-turn, sitting on a prompt, waking a closed session, or
        //    held for an unreachable host — waits in the one-line pending bar
        //    above the composer and only becomes a blue bubble once the real user
        //    turn comes back from the host. Keeping the two distinct is the point:
        //    an accent-coloured bubble means received.
        //
        //    The presentation was captured synchronously at dispatch, before the
        //    store's optimistic busy write could contaminate the classification.
        let offlineAtSend = presentation == .offlineQueued
        // A send that has to wake the session is a restart request — the list
        // should say so from the tap, not from the response. (`.queuedForResume`
        // already excludes the offline case, where nothing leaves the phone.)
        if presentation == .queuedForResume { restarts.mark(id, at: Date()) }
        let clientId = UUID().uuidString
        let pid = clientId
        let nowMs = Date().timeIntervalSince1970 * 1000
        pendingSends[id, default: []].append(
            PendingSend(id: pid,
                        clientId: clientId,
                        // An attachment-only send should say WHAT was sent. A bare
                        // "📎 Attachment" is fine for a photo you just picked, but
                        // useless once you can send three PDFs in a row.
                        displayText: typed.isEmpty ? Self.attachmentSummary(attachments) : typed,
                        matchText: typed,
                        ts: nowMs,
                        queuedOffline: presentation == .offlineQueued,
                        showSent: presentation.showsAsBubble,
                        queuedBehindTurn: presentation == .queuedBehindTurn,
                        queuedForResume: presentation == .queuedForResume,
                        confirmed: presentation.isConfirmed))

        // 2) Persist the send before the first upload. The old online path kept
        //    attachment bytes only in this task and used `try?` for each upload:
        //    an attachment-only failure vanished, while a mixed send continued as
        //    text-only. Sidecars make the original intent durable and retryable.
        do {
            try persistOutboxAttachments(attachments, clientId: clientId)
        } catch {
            let reason = "Couldn't save attachments for sending: \(error.localizedDescription)"
            mutatePending(id, pid) { $0.failed = true; $0.failureReason = reason }
            lastError = reason
            return
        }

        guard let hostId = routeHostId(forSession: id),
              await enqueueOutboxForTransport(
                clientId: clientId,
                sessionId: id,
                hostId: hostId,
                text: typed
              ) else {
            mutatePending(id, pid) { $0.failed = true }
            return
        }

        if offlineAtSend {
            // Nothing has reached a host, so this cannot read as received: it
            // waits in the pending bar ("Queued") until the reconnect replay
            // sends it, whatever the session looked like at send time. The
            // classification above already put it there; only `matchText` still
            // needs settling (attachment paths are baked in at replay).
            mutatePending(id, pid) { $0.matchText = typed }
            return
        }

        // 3) Online sends require every upload, then assemble one exact agent
        //    message. A partial upload is a failed send, never permission to
        //    change the user's message.
        let full: String
        do {
            var paths: [String] = []
            for att in attachments {
                paths.append(try await client.upload(
                    id,
                    data: att.data,
                    contentType: att.meta.contentType,
                    filename: att.meta.filename
                ))
            }
            full = try OutgoingAttachmentMessage.assemble(
                text: typed,
                uploadedPaths: paths,
                expectedAttachmentCount: attachments.count
            )
        } catch {
            let reason = Self.pendingFailureReason(error)
            mutatePending(id, pid) { $0.failureReason = reason }
            await markOutboxState(clientId, state: "failed")
            markPendingFailed(clientId: clientId)
            return
        }
        mutatePending(id, pid) { $0.matchText = full }

        // 4) Replace the typed-only draft with the exact upload-backed payload.
        //    Delete sidecars only after that durable update succeeds; after this
        //    point Retry can reuse host paths without uploading again.
        guard await enqueueOutboxForTransport(
            clientId: clientId,
            sessionId: id,
            hostId: hostId,
            text: full
        ) else {
            mutatePending(id, pid) { $0.failed = true }
            return
        }
        deleteOutboxAttachments(clientId: clientId)

        // 5) Send. On failure mark the bubble failed (Retry); on success let the
        //    queue/transcript reconcile it.
        do {
            // Background URLSession transport (Phase 2 Task C): the system
            // finishes this POST even if we're suspended or killed mid-transfer.
            // While alive, the await resolves normally and everything below is
            // unchanged; if we die, the message still lands and the next
            // launch's queue/transcript reconcile resolves the outcome.
            let req = try client.sendMessageRequest(id, text: full, clientId: clientId)
            let respData = try await BackgroundSender.shared.post(req, label: pid)
            let resp = LFGClient.decodeSendResponse(respData)
            await markOutboxState(clientId, state: "sent")
            applyResume(from: id, resp, on: hostId)
            let eff = (resp.resumed == true ? resp.sessionId : nil) ?? id
            mutatePending(eff, pid) { Self.applyAcceptance(&$0, resp) }
            if resp.resumed == true { watchForTurnLanding(clientId: pid) }
            await refresh()
            reconcilePending(eff)
        } catch {
            // No banner here either — this throw may well be a queued message.
            // `settleSendFailure` below decides, and announces only if it is
            // giving the message back to the user.
            //
            // Nothing was revived — stop claiming a restart that isn't happening.
            // (Harmless when this send wasn't a wake-up: the id isn't marked.)
            restarts.clear(id)
            let reason = Self.pendingFailureReason(error)
            mutatePending(id, pid) { $0.failureReason = reason }
            // The host may have gone down between `isOffline(id)` reading false
            // at the top of this function and the POST landing — in which case
            // this is a queued message, not a failed one.
            await settleSendFailure(clientId: clientId, hostId: hostId, evidence: .from(error))
        }
    }

    // MARK: Queued-message actions

    /// Remove a message only while LFG can still guarantee that it will not run.
    /// The host confirms native retraction. If delivery wins the race, retain
    /// the local bubble and surface the request error.
    func removeQueued(_ sid: String, _ pending: PendingSend) async {
        let outcome = await askHostToRemoveQueued(sid, pending)
        guard QueuedMessageRemovalResolution.resolve(outcome: outcome) == .removeLocally
        else { return }
        if let clientId = pending.clientId { await deleteOutbox(clientId) }
        removePending(sid, pending.id)
    }

    /// Ask the owning host to drop a queue row, distinguishing the three answers
    /// that mean different things for the bubble on screen: removed / never
    /// heard of it (both final) versus still committed to the agent, or a
    /// request that never got an answer (both must keep the row).
    ///
    /// A 404 used to be lumped in with "rejected", which made a bubble whose
    /// queue row the host had already pruned permanently undeletable — the exact
    /// dead end reported for `cy-011521-59885`.
    private func askHostToRemoveQueued(
        _ sid: String, _ pending: PendingSend, forEditing: Bool = false
    ) async -> QueuedMessageRemovalOutcome {
        guard let qid = pending.serverQueueID else { return .noServerRow }
        guard let client = client(forSession: sid) else { return .requestFailed }
        do {
            try await client.removeQueued(sid, qid, forEditing: forEditing)
            await refresh()
            return .removed
        } catch LFGError.http(let status, _) where status == 404 {
            await refresh()
            return .unknownToServer
        } catch LFGError.http(let status, let body) where status == 409 {
            lastError = "Remove failed: \(body.isEmpty ? "the message is already running" : body)"
            return .rejected
        } catch {
            lastError = "Remove failed: \(LFGClient.describe(error))"
            return .requestFailed
        }
    }

    /// Return the original text only after the provider retracts it. A consumed
    /// message stays visible instead of becoming a duplicate editable draft.
    @discardableResult
    func editQueued(_ sid: String, _ pending: PendingSend) async -> String? {
        let outcome = await askHostToRemoveQueued(sid, pending, forEditing: true)
        guard QueuedMessageRemovalResolution.resolve(outcome: outcome) == .removeLocally
        else { return nil }
        if let clientId = pending.clientId { await deleteOutbox(clientId) }
        removePending(sid, pending.id)
        return pending.displayText
    }

    /// Interrupt the current turn and deliver this queued message immediately.
    ///
    /// A message queued while the host was OFFLINE has no server queue entry to
    /// promote — it never left the phone. "Send now" there means "stop waiting
    /// for the reconnect drain and try the host right now", which is exactly
    /// `retryPending`. Early-returning instead (the old behaviour) made the
    /// button a no-op precisely when the user had the least other recourse.
    func sendQueuedNow(_ sid: String, _ pending: PendingSend) async {
        guard let qid = pending.serverQueueID else {
            await retryPending(sid, pending)
            return
        }
        await run("Send now", for: sid) { try await $0.sendQueuedNow(sid, qid) }
    }
    func answer(_ id: String, _ index: Int) async { await run("Answer", for: id) { try await $0.answer(id, index: index) } }
    /// A typed answer to a question (server B5).
    func answer(_ id: String, text: String) async { await run("Answer", for: id) { try await $0.answer(id, text: text) } }
    func dismissPrompt(_ id: String) async { await run("Dismiss", for: id) { try await $0.dismiss(id) } }
    /// Stop the current turn, and say so when it didn't stop.
    ///
    /// The server now confirms the interrupt against the pane instead of reporting
    /// `tmux send-keys`' exit code, so a wedged agent that swallows the Escape is
    /// finally distinguishable from one that acted on it. Reporting that is the
    /// whole point: silently "succeeding" is what made Stop feel broken.
    func interrupt(_ id: String) async {
        guard let client = client(forSession: id) else {
            lastError = "Stop failed: no host is currently routed for this session."
            return
        }
        do {
            let stopped = try await client.interrupt(id)
            await refresh()
            if stopped == false {
                lastError = "Stop didn't take — the agent isn't responding. Try ending the session."
            }
        } catch {
            lastError = "Stop failed: \(error.localizedDescription)"
        }
    }
    func setModel(_ id: String, _ model: String) async { await run("Switch model", for: id) { try await $0.setModel(id, model: model) } }
    func rename(_ id: String, _ title: String) async { await run("Rename", for: id) { try await $0.rename(id, title: title) } }
    /// End the session. Returns whether it actually ended — the server now 502s
    /// when a pane survives the kill, so callers must not dismiss the UI on a
    /// failure (see `SessionDetailView`'s "End session" button).
    @discardableResult
    func close(_ id: String) async -> Bool {
        guard !isEnding(id), let session = session(id), SessionCloseTracking.canEnd(session) else { return false }
        guard let client = client(forSession: id) else {
            lastError = "End session failed: no host is currently routed for this session."
            return false
        }
        let originalGroup = group(for: session)
        guard sessionCloses.begin(session) else { return false }
        endingGroups[id] = originalGroup
        defer { endingGroups[id] = nil }
        do {
            try await client.close(id)
            sessionCloses.finish(id, succeeded: true)
            deferredSourceCloses.forget(session: id)
            // The acknowledgement is enough to dismiss. A slow unrelated host
            // must not hold the detail open during the fleet refresh.
            Task { await refresh() }
            return true
        } catch {
            sessionCloses.finish(id, succeeded: false)
            lastError = "End session failed: \(error.localizedDescription)"
            return false
        }
    }
    func retry(_ id: String, _ messageID: String) async { await run("Retry", for: id) { try await $0.retryQueued(id, messageID: messageID) } }

    /// Create a session on a specific host (defaults to the reachable default —
    /// see `agnosticHost`, which skips a marked-default host that is down). The
    /// chosen host is where the agent's pane spawns.
    func create(_ req: NewSessionRequest, on host: Host? = nil) async -> String? {
        guard let client = (host ?? agnosticHost).flatMap({ settings.client(for: $0) }) else { return nil }
        do {
            let resp = try await client.newSession(req)
            await refresh()
            return resp.sessionId
        } catch { lastError = "Create failed: \(error.localizedDescription)"; return nil }
    }

    /// Create a session optimistically: synthesize a placeholder session plus its
    /// kickoff bubble and return a temporary id so the UI can navigate to it the
    /// instant the user hits send, then fire `POST /new` in the background and
    /// reconcile the placeholder id to the server's once it lands. This is the
    /// session-level twin of an optimistic in-session send — the kickoff message
    /// shows as a finished user bubble right away instead of waiting on the
    /// create round-trip.
    @discardableResult
    func startOptimistic(_ req: NewSessionRequest, on host: Host? = nil, attachments: [ComposerAttachment] = []) -> String {
        // Resolve the landing host up front (skipping a down marked-default) so the
        // placeholder's routing entry names the machine the pane will actually spawn
        // on — otherwise an early op on the placeholder would target the dead host.
        let host = host ?? agnosticHost
        let placeholder = "local-" + UUID().uuidString
        let nowMs = Date().timeIntervalSince1970 * 1000
        let typed = req.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayText = typed.isEmpty ? Self.attachmentSummary(attachments) : typed
        let firstLine = displayText.split(whereSeparator: \.isNewline).first.map(String.init) ?? "New session"
        let optimistic = Session(
            sessionId: placeholder,
            title: String(firstLine.prefix(60)),
            agent: req.agent ?? "claude",
            model: req.model,
            effort: req.effort,
            cwd: req.cwd,
            status: "ok",
            assignedUser: req.user,
            lastUserText: displayText,
            startedAt: nowMs,
            lastActivityAt: nowMs)
        optimisticSessions.append(optimistic)
        sessions.append(optimistic)
        pendingCreates[placeholder] = req
        pendingCreateAttachments[placeholder] = attachments
        pendingCreateHost[placeholder] = host
        // Route any early op on the placeholder to the chosen host (until refresh
        // maps the real id).
        if let host { hostBySession[placeholder] = host.id }
        busy[placeholder] = true            // the agent is spinning up on this prompt
        // Finished (showSent) kickoff bubble, plus a watcher that re-reads the
        // transcript until the real user turn is in it. Without the watcher this
        // bubble can outlive the whole first turn: the pump never journals a
        // kickoff (it starts a new session's tail at EOF) and the detail view's one
        // history fetch races the transcript into existence — see
        // `watchForTurnLanding`.
        if let pid = addPending(placeholder, text: typed, displayText: displayText) {
            watchForTurnLanding(clientId: pid)
        }
        Task { await attemptCreate(placeholder, req, on: host, attachments: attachments) }
        return placeholder
    }

    /// Run the real create for a placeholder, then remap all of its state to the
    /// server-assigned id and point navigation at it. On failure, surface the
    /// kickoff bubble's Retry (which re-enters here).
    private func attemptCreate(_ placeholder: String, _ req: NewSessionRequest, on host: Host?, attachments: [ComposerAttachment]) async {
        guard let client = (host ?? agnosticHost).flatMap({ settings.client(for: $0) }) else {
            lastError = "Create failed: no host is available."
            busy[placeholder] = false
            if var pend = pendingSends[placeholder] {
                for i in pend.indices {
                    pend[i].failed = true
                    pend[i].failureReason = "No host is available."
                }
                pendingSends[placeholder] = pend
            }
            return
        }
        do {
            // Upload before `/new` so text and every attachment path become the
            // session's ONE kickoff prompt. The upload endpoint deliberately
            // uses a UUID namespace without requiring that a session already
            // exists, which also keeps this compatible with older LFG hosts.
            let uploadNamespace = UUID().uuidString
            var paths: [String] = []
            for att in attachments {
                paths.append(try await client.upload(
                    uploadNamespace,
                    data: att.data,
                    contentType: att.meta.contentType,
                    filename: att.meta.filename
                ))
            }
            let full = try OutgoingAttachmentMessage.assemble(
                text: req.prompt,
                uploadedPaths: paths,
                expectedAttachmentCount: attachments.count
            )
            if var pend = pendingSends[placeholder] {
                for i in pend.indices { pend[i].matchText = full }
                pendingSends[placeholder] = pend
            }
            var createRequest = req
            createRequest.prompt = full
            let resp = try await client.newSession(createRequest)
            guard let realId = resp.sessionId else {
                throw LFGError.http(status: 0, body: "Create returned no session id")
            }
            pendingCreates[placeholder] = nil
            pendingCreateAttachments[placeholder] = nil
            pendingCreateHost[placeholder] = nil
            // Deliberately no `requestSelection(realId)`: the detail is already
            // open on the placeholder, which `navID` keeps as this session's
            // navigation identity. Re-pointing navigation at the real id here is
            // what pushed a SECOND detail on top of the first.
            remap(from: placeholder, to: realId, aliasNavigation: true)
            await refresh()
        } catch {
            lastError = "Create failed: \(error.localizedDescription)"
            busy[placeholder] = false
            let reason = Self.pendingFailureReason(error)
            if var pend = pendingSends[placeholder] {
                for i in pend.indices {
                    pend[i].failed = true
                    pend[i].failureReason = reason
                }
                pendingSends[placeholder] = pend
            }
        }
    }

    /// Move every per-session keyed value from a placeholder id to the
    /// server-assigned id once an optimistic create lands, then drop the
    /// placeholder session so only the real one remains.
    /// Move every piece of per-session state from `old` to `new`.
    ///
    /// `aliasNavigation` is for create and host moves: the detail is already open
    /// on `old`, so `old` stays this session's navigation id (`navID`) and the
    /// swap becomes invisible to the navigation stack. Explicit resume can still
    /// re-point navigation at the new id.
    private func remap(from old: String, to new: String, aliasNavigation: Bool = false) {
        guard old != new else { return }
        if aliasNavigation { navAliasByRealID[new] = navID(old) }

        // A resumed closed session's old transcript lingers on disk; remember it
        // so the merge in `refresh` doesn't re-add it as a stale "Closed" card.
        resumedIds.insert(old)
        // Remember where this id went. `selection` in RootView still points at the
        // placeholder for one update after the remap, and `session(_:)` returning
        // nil in that window is what put "Opening session…" over a detail view that
        // already had its optimistic bubble. A redirect makes the swap invisible.
        remappedIds = SessionTransfer.redirectedSessionIDs(remappedIds, from: old, to: new)
        // Host-wide SSE can deliver real-id events while `/api/sessions/new` is
        // still waiting for the agent's first transcript write. Preserve that
        // destination state instead of replacing it with placeholder/resume state.
        if let moved = transcripts.removeValue(forKey: old) {
            let merged = TranscriptMerge.unionByStableID(moved, transcripts[new] ?? [])
            transcripts[new] = merged
            bumpTranscript(new); bumpTranscript(old)
            seen[new] = Set(merged.map(\.stableID))
        }
        // A kickoff send is stamped against the placeholder id; carry it so the
        // reconciled session does not forget the user already sent something.
        if let v = lastUserSendAt.removeValue(forKey: old) {
            lastUserSendAt[new] = max(v, lastUserSendAt[new] ?? 0)
        }
        if let v = prompts.removeValue(forKey: old), prompts[new] == nil { prompts[new] = v }
        if let v = busy.removeValue(forKey: old), busy[new] == nil { busy[new] = v }
        if let v = queues.removeValue(forKey: old), queues[new] == nil { queues[new] = v }
        if let v = pendingSends.removeValue(forKey: old) {
            pendingSends[new, default: []].insert(contentsOf: v, at: 0)
        }
        let movedSeen = seen.removeValue(forKey: old)
        if let merged = transcripts[new] {
            seen[new] = Set(merged.map(\.stableID))
        } else if let movedSeen {
            seen[new, default: []].formUnion(movedSeen)
        }
        if let v = hostBySession.removeValue(forKey: old), hostBySession[new] == nil {
            hostBySession[new] = v
        }
        // Claude resumes into a NEW sessionId, so an in-flight restart has to
        // follow the row here or the card reverts mid-revival.
        restarts.move(from: old, to: new)
        reconcilePending(new)
        // Rename the optimistic copy rather than dropping it: the refresh that
        // follows a create routinely returns a server list that doesn't carry the
        // brand-new session yet, and losing the row there made the already-open
        // detail flash "Opening session…" for a beat. `reconcileSessionList`
        // retires this entry by itself once the live list does carry the id.
        if let i = optimisticSessions.firstIndex(where: { $0.sessionId == old }) {
            optimisticSessions[i].sessionId = new
        }
        // Rename the session in place (rather than removing it) so it stays
        // visible under the new id with no "no session selected" flash before
        // the authoritative copy arrives on the next refresh.
        if let i = sessions.firstIndex(where: { $0.sessionId == old }) {
            sessions[i].sessionId = new
            sessions[i].closed = false   // it's reviving — no longer a closed card
        }
        if focusedID == old { focus(new) }
    }

    /// Resume a closed session. Defaults to the reachable default host (so a closed
    /// session still restarts while the marked default is down); pass `on:` to
    /// revive the (synced) transcript on a specific machine — the basis of transfer.
    func resume(_ req: ResumeRequest, on host: Host? = nil) async -> String? {
        guard let target = host ?? agnosticHost,
              let client = settings.client(for: target) else { return nil }
        // Before the POST, not after it: the server spends up to ~6s polling for
        // the revived pane's pidfile before it answers, and for all of that the
        // card would otherwise still read "Closed".
        restarts.mark(req.sessionId, at: Date())
        do {
            let resp = try await client.resume(req)
            carryForwardResume(from: req.sessionId, to: resp.sessionId, on: target.id)
            await refresh()
            return resp.sessionId ?? req.sessionId
        } catch {
            restarts.clear(req.sessionId)
            lastError = "Resume failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Fork a session into a new branch and return the new session's id (nil on
    /// failure). The source is untouched; the caller focuses the returned id so
    /// the detail view deep-links straight into the fork. Routed to the source
    /// session's host.
    func fork(_ req: ForkRequest) async -> String? {
        let source = session(req.sessionId)
        let owner = host(forSession: req.sessionId)
        guard let client = client(forSession: req.sessionId) else { return nil }
        forkingSessionIds.insert(req.sessionId)
        defer { forkingSessionIds.remove(req.sessionId) }
        do {
            let resp = try await client.fork(req)
            await refresh()
            guard let id = resp.sessionId else { return nil }

            // A regular poll can overlap the server's short-lived app-server
            // fork and cache the new id as `external` before its managed TUI is
            // attached. The successful fork response is the ownership handoff:
            // publish that stronger fact now so navigation lands on a writable
            // composer instead of another "Continue in LFG" notice.
            if let index = sessions.firstIndex(where: { $0.sessionId == id }) {
                sessions[index].markAsLFGFork(
                    sessionId: id, tmuxName: resp.tmuxName, cwd: resp.cwd)
            } else if var branch = source {
                branch.markAsLFGFork(
                    sessionId: id, tmuxName: resp.tmuxName, cwd: resp.cwd)
                sessions.append(branch)
            }
            if let owner { hostBySession[id] = owner.id }
            // The fork has no submitted turn. Clear the state the views and
            // send path actually read, including a busy event received while
            // the host was bootstrapping the branch. The timestamps also keep
            // an older in-flight snapshot from restoring that stale activity;
            // the next real turn can update these values normally.
            let forkedAt = Date()
            busy[id] = false
            busyStatedAt[id] = forkedAt
            prompts[id] = nil
            promptStatedAt[id] = forkedAt
            childAgentsBySession[id] = nil
            return id
        } catch { lastError = "Fork failed: \(error.localizedDescription)"; return nil }
    }

    /// Sources with a fork request in flight. The title bar shows "Forking…"
    /// from this, so both entry points (the ••• menu and "Continue in LFG")
    /// get the same status without sharing view state.
    private(set) var forkingSessionIds: Set<String> = []

    func isForking(_ id: String) -> Bool {
        let navigationID = navID(id)
        return forkingSessionIds.contains { navID($0) == navigationID }
    }

    private(set) var switchingModelSessionIds: Set<String> = []
    /// Destination provider for an in-flight model switch. The title bar uses
    /// this to name cross-provider handoffs while the options menu is dismissed.
    private(set) var switchingModelTargetsBySession: [String: AgentKind] = [:]

    /// Sessions with an effort change in flight. The options menu disables its
    /// levels meanwhile (a Claude change relaunches the pane).
    private(set) var changingEffortSessionIds: Set<String> = []

    func setEffort(_ id: String, to effort: String) async {
        guard !changingEffortSessionIds.contains(id) else { return }
        changingEffortSessionIds.insert(id)
        defer { changingEffortSessionIds.remove(id) }
        await run("Change effort", for: id) { try await $0.setEffort(id, effort: effort) }
    }

    func switchModel(_ sourceID: String, to selection: AgentModelSelection) async -> String? {
        guard !switchingModelSessionIds.contains(sourceID),
              let source = session(sourceID), let sourceAgent = AgentKind(rawValue: source.agent) else { return nil }
        let host = SessionHandoff.sourceHost(
            sessionId: sourceID, liveOwner: host(forSession: sourceID),
            copies: settings.hosts.map { host in
                (host, (closedFirstPageByHost[host.id] ?? [])
                    + (closedExtraPagesByHost[host.id] ?? [])
                    + (searchPagesByHost[host.id] ?? []))
            }, isReachable: isReachable)
        guard let host, let client = settings.client(for: host) else {
            lastError = "No reachable host has this session's transcript."
            return nil
        }
        switchingModelSessionIds.insert(sourceID)
        switchingModelTargetsBySession[sourceID] = selection.agent
        defer {
            switchingModelSessionIds.remove(sourceID)
            switchingModelTargetsBySession.removeValue(forKey: sourceID)
        }
        do {
            let route = SessionHandoff.modelSwitchRoute(from: sourceAgent, to: selection.agent, closed: source.closed)
            if route == .inPlace {
                try await client.setModel(sourceID, model: selection.model)
                await refresh()
                return nil
            }
            if route == .resume {
                let response = try await client.resume(ResumeRequest(sessionId: sourceID, model: selection.model, user: settings.defaultOwner))
                carryForwardResume(from: sourceID, to: response.sessionId, on: host.id)
                if selection.agent == .codex {
                    try await client.setModel(response.sessionId ?? sourceID, model: selection.model)
                }
                await refresh()
                return response.sessionId ?? sourceID
            }
            let response = try await client.handoff(sessionId: sourceID, to: selection, user: settings.defaultOwner)
            guard let id = response.sessionId else { return nil }
            hostBySession[id] = host.id
            let created = Session(sessionId: id, title: "Switching model", agent: selection.agent.rawValue, model: selection.model,
                cwd: response.cwd, tmuxName: response.tmuxName, managed: true)
            optimisticSessions.append(created)
            sessions.append(created)
            deepLinkSession = created
            // The source's transcript, draft and pending sends retain their own id.
            await refresh()
            return id
        } catch {
            lastError = "Switch model failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Ask a prospective transfer target about its copy of the transcript. Never
    /// touches the source. A 404 is an older server without the route and means
    /// "unknown" (proceed as before), not "missing"; any other failure means the
    /// target can't be reached, which would sink the move anyway.
    func transferPreflight(_ id: String, to target: Host) async -> SessionTransfer.Preflight {
        preparingTransferSessionIds.insert(id)
        defer { preparingTransferSessionIds.remove(id) }
        guard let client = settings.client(for: target) else { return .targetUnreachable("invalid host") }
        do {
            let status = try await client.transcriptStatus(id)
            return SessionTransfer.preflight(status: status, sourceLastActivityAt: session(id)?.lastActivityAt)
        } catch LFGError.http(let status, _) where status == 404 {
            return .unknown
        } catch {
            return .targetUnreachable(error.localizedDescription)
        }
    }

    /// Transfer a live session to another host: stop its pane on the SOURCE host,
    /// then resume the (synced) transcript on the TARGET host, and point routing +
    /// navigation at the new live id. Returns the new sessionId, or nil on failure
    /// (the source close having already happened — the session is then resumable
    /// on the target and can be retried). See `.claude/brainstorm/multi-host-plan.md`.
    ///
    /// The source close is NOT a precondition. When the source host is known
    /// down — or the close itself dies at the transport layer — the move goes
    /// ahead without it: the target is asked to resume with `force` (its lease
    /// veto would otherwise refuse, since nothing can release the offline
    /// host's still-fresh lease), and the source-side close is deferred until
    /// that host is next reachable. Being unable to reach a host is exactly why
    /// a session gets moved, so refusing in that case defeated the feature.
    /// Rules live in `SessionTransfer` (tested in LFGCore).
    ///
    /// Before anything touches the source, the TARGET is asked whether it holds
    /// the synced transcript and how fresh it is (`transferPreflight`). The move
    /// is only ever "resume from the target's copy", so a target without the
    /// file, without the cwd, or with an old copy is refused (or, for an old
    /// copy, confirmed by the user in the view) while the source is still live.
    /// Pass `preflight` when the view already ran it — `.ready` after the user
    /// confirmed a stale copy.
    @discardableResult
    func transfer(_ id: String, to target: Host, preflight: SessionTransfer.Preflight? = nil) async -> String? {
        guard let source = host(forSession: id) else {
            lastError = "Transfer: unknown source host for session"; return nil
        }
        guard source.id != target.id else { return id }   // already there
        guard let sourceClient = settings.client(for: source),
              let targetClient = settings.client(for: target) else {
            lastError = "Transfer: invalid host"; return nil
        }
        guard transferringSessionIds.insert(id).inserted else { return nil }
        movingHostSources[id] = source
        defer {
            transferringSessionIds.remove(id)
            movingHostSources[id] = nil
            // The source may have recovered while resume was pending, after its
            // recovery callback checked an empty queue. Replay it now too.
            for hostId in deferredSourceCloses.byHost.keys where hostStateByHost[hostId]?.isLive == true {
                Task { await self.replayDeferredSourceCloses(forHost: hostId) }
            }
        }
        // A prior cleanup already sent to the destination must settle before a
        // move back resumes that same ID there. New cleanup skips in-flight moves.
        if let cleanup = deferredSourceCloseTasks[target.id] { await cleanup.value }
        let original = session(id)
        let check: SessionTransfer.Preflight
        if let preflight { check = preflight } else { check = await transferPreflight(id, to: target) }
        switch check {
        case .missing:
            lastError = "Transfer: \(target.label) doesn't have this transcript yet — the synced copy hasn't arrived. Try again in a few minutes."
            return nil
        case .cwdMissing(let cwd):
            lastError = "Transfer: \(target.label) has no \(cwd) — this session's directory only exists on \(source.label)."
            return nil
        case .targetUnreachable(let why):
            lastError = "Transfer: can't reach \(target.label): \(why)"
            return nil
        case .behind(let seconds):
            // The view is expected to confirm and call back with `.ready`.
            lastError = "Transfer: \(target.label)'s copy is \(SessionTransfer.behindLabel(seconds)) behind \(source.label). Confirm the move to continue."
            return nil
        case .unknown, .ready:
            break
        }
        do {
            // An idle session moves without its source host: resume here, re-point
            // the view, close the original whenever that host is reachable
            // (`movesWithoutSource`). Only a turn in flight makes the source go first.
            let completion = try await SessionTransfer.perform(
                id,
                sourceKnownDown: SessionTransfer.movesWithoutSource(
                    sourceKnownDown: !isNotKnownDown(source),
                    busy: busy[id] == true,
                    promptPending: prompts[id] != nil),
                source: sourceClient, target: targetClient,
                onResuming: { self.restarts.mark(id, at: Date()) })
            let resp = completion.response
            let plan = completion.plan
            let newId = resp.sessionId.flatMap { $0.isEmpty ? nil : $0 } ?? id
            transferSnapshotFence.record(hosts: [source.id, target.id], at: Date())
            deferredSourceCloses.remove(host: target.id, session: newId)
            signal(target.id, .probeSucceeded)
            failuresByHost[target.id] = 0
            // Only once the target has actually taken over: a failed forced
            // resume must not leave a close queued against a session that is
            // still the user's only live copy.
            if plan.deferSourceClose { deferredSourceCloses.add(host: source.id, session: id) }
            if let original {
                lastSessionsByHost = SessionTransfer.completedSnapshots(
                    lastSessionsByHost, session: original, sourceHost: source.id,
                    targetHost: target.id, response: resp)
                let sourceRows = lastSessionsByHost[source.id] ?? []
                let targetRows = lastSessionsByHost[target.id] ?? []
                writeThrough { store in
                    try await store.replaceSessions(targetRows, hostId: target.id)
                    try await store.replaceSessions(sourceRows, hostId: source.id)
                }
            }
            if newId != id { remap(from: id, to: newId, aliasNavigation: true) }
            hostBySession[newId] = target.id
            movingHostSources[id] = nil
            rebuildSessions()
            // A coalesced refresh may have started before the move. Drain it,
            // then start a new one whose snapshots pass the transfer fence.
            if let inFlight = refreshTask {
                await inFlight.value
                if refreshTask == inFlight { refreshTask = nil }
            }
            await refresh()
            // Keep the current detail and its draft mounted. A changed server
            // ID redirects through the existing row/navigation alias above.
            return newId
        } catch {
            restarts.clear(id)
            if case SessionTransfer.Failure.sourceClose(let cause) = error {
                lastError = "Transfer: closing on \(source.label) failed: \(cause.localizedDescription)"
            } else if case LFGError.http(let status, _) = error, status == 409 {
                // The target's lease veto (server predating `force`, or a source
                // we did not know was down): the source's synced lease is still
                // fresh. It goes stale ~90s after the source's last heartbeat.
                lastError = "Transfer: \(target.label) still sees this session running on \(source.label). Try again in a minute."
            } else {
                lastError = "Transfer: resuming on \(target.label) failed: \(error.localizedDescription)"
            }
            return nil
        }
    }
}
