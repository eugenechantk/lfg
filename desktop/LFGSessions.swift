// LFG Sessions — a minimal macOS desktop app that lists every Claude Code /
// Codex session across all configured lfg hosts and reopens any of them in
// iTerm2 with one click.
//
//   - Session on THIS machine with a tmux pane  -> iTerm2 window attached to
//     that same tmux session (`tmux attach -t <name>`).
//   - Session on ANOTHER machine with a tmux pane -> iTerm2 window attached to
//     that same remote tmux session over mosh (falling back to ssh when mosh
//     isn't installed). mosh survives IP changes, sleep, and packet loss, so
//     the window outlives roaming between networks.
//   - Closed session with no tmux pane -> iTerm2 window with a fresh local tmux
//     session running the matching agent's native resume command in the
//     session's cwd. A live non-tmux process is deliberately not openable:
//     resuming it would create a second process for an already-running session.
//
// Opened iTerm2 windows are resized to span the full height of the desktop
// (screen) they appear on.
//
// Like the iOS client, the list has a search field and a segmented control to
// group by Status (Working / Paused / Idle) or by Directory (collapsible
// sections with running/idle tallies).
//
// Hosts are read from ~/.config/lfg-desktop/hosts.json:
//   { "hosts": ["http://localhost:8766", {"url": "http://100.75.162.40:8766", "ssh": "user@air"}] }
//
// Built by build.sh (swiftc, no Xcode project).

import SwiftUI
import AppKit
import Darwin
import Dispatch
import Security

// MARK: - Destination switcher

/// Sessions | Tasks with "needs you" badges, as on the dA2 boards: a faint track, the pick on a lighter pill.
/// A native segmented control cannot carry the badges.
struct DesktopDestinationSwitcher: View {
    @Binding var showingTasks: Bool
    var messages: Binding<Bool>? = nil
    let sessionsBadge: Int
    let tasksBadge: Int
    var messagesBadge = 0
    var compact = false

    var body: some View {
        HStack(spacing: 0) {
            segment("Sessions", badge: sessionsBadge, tasks: false)
            segment("Tasks", badge: tasksBadge, tasks: true)
            if let messages {
                Button { messages.wrappedValue = true } label: {
                    HStack(spacing: compact ? 4 : 6) {
                        Text("Message").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(messages.wrappedValue ? S2Desk.switcherInk : S2Desk.switcherInkOff)
                        if messagesBadge > 0 {
                            Text("\(messagesBadge)").font(.system(size: 10, weight: .heavy).monospacedDigit())
                                .foregroundStyle(Color(red: 0.10, green: 0.07, blue: 0.02)).padding(.horizontal, 4)
                                .frame(minWidth: 16, minHeight: 16).background(TaskColors.warningFill, in: Capsule())
                        }
                    }.padding(.horizontal, compact ? 7 : 11).frame(height: 26)
                        .background(messages.wrappedValue ? S2Desk.controlSelected : Color.clear, in: Capsule())
                }.buttonStyle(.plain)
                    .accessibilityLabel(messagesBadge > 0 ? "Message, \(messagesBadge) need you" : "Message")
                    .accessibilityIdentifier("destination_message")
            }
        }
        .padding(3)
        .background(S2Desk.control, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("list_destination_picker")
    }

    private func segment(_ title: String, badge: Int, tasks: Bool) -> some View {
        let on = showingTasks == tasks && messages?.wrappedValue != true
        return Button { messages?.wrappedValue = false; showingTasks = tasks } label: {
            HStack(spacing: compact ? 4 : 6) {
                // Board: both labels semibold; the pick is near-white, the other grey.
                Text(title).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(on ? S2Desk.switcherInk : S2Desk.switcherInkOff)
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 10, weight: .heavy).monospacedDigit())
                        .foregroundStyle(Color(red: 0.10, green: 0.07, blue: 0.02))
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(TaskColors.warningFill.opacity(on ? 1 : 0.9), in: Capsule())
                }
            }
            .padding(.horizontal, compact ? 7 : 11)
            .frame(height: 26)
            .background(on ? S2Desk.controlSelected : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge > 0 ? "\(title), \(badge) need you" : title)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(tasks ? "destination_tasks" : "destination_sessions")
        .help(title)
    }
}

// MARK: - API models (subset of lfg's Session type)

struct APISession: Decodable, Identifiable, Hashable {
    var kind: String? = nil
    let agent: String
    let pid: Int
    let cwd: String?
    let project: String
    let title: String
    let sessionId: String?
    let busy: Bool
    let lastActivityAt: Double?
    let tmuxName: String?
    let model: String?
    let status: String?
    let parentSessionId: String?
    let lastUserText: String?
    let closed: Bool
    /// "task-edit" for a task's edit chat, which lives behind the task's Change with chat button.
    var purpose: String? = nil
    /// The question the session is parked on (S2 row line "Asks: …").
    var prompt: DesktopPrompt? = nil
    /// The scheduled task that started this session (S2 meta "from a task").
    var task: TaskOrigin? = nil
    var notification: DesktopSessionNotice? = nil
    var completionNotification: DesktopSessionNotice? = nil
    var last: DesktopAssistantPreview? = nil
    var lastUserAt: Double? = nil
    var suppressCompletionNotification = false

    var id: String { sessionId ?? "pid-\(pid)" }

    init(agent: String, pid: Int, cwd: String?, project: String, title: String,
         sessionId: String?, busy: Bool, lastActivityAt: Double?, tmuxName: String?,
         model: String?, status: String?, parentSessionId: String? = nil,
         lastUserText: String?, closed: Bool = false, purpose: String? = nil, task: TaskOrigin? = nil) {
        self.purpose = purpose
        self.task = task
        self.agent = agent
        self.pid = pid
        self.cwd = cwd
        self.project = project
        self.title = title
        self.sessionId = sessionId
        self.busy = busy
        self.lastActivityAt = lastActivityAt
        self.tmuxName = tmuxName
        self.model = model
        self.status = status
        self.parentSessionId = parentSessionId
        self.lastUserText = lastUserText
        self.closed = closed
    }

    enum CodingKeys: String, CodingKey {
        case agent, pid, cwd, project, title, sessionId, busy, lastActivityAt, tmuxName, model, status, parentSessionId, lastUserText, purpose
        case prompt, task, kind, notification, completionNotification, last, lastUserAt, suppressCompletionNotification
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        agent = try c.decode(String.self, forKey: .agent)
        pid = try c.decode(Int.self, forKey: .pid)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        project = try c.decode(String.self, forKey: .project)
        title = try c.decode(String.self, forKey: .title)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        busy = try c.decode(Bool.self, forKey: .busy)
        lastActivityAt = try c.decodeIfPresent(Double.self, forKey: .lastActivityAt)
        tmuxName = try c.decodeIfPresent(String.self, forKey: .tmuxName)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        parentSessionId = try c.decodeIfPresent(String.self, forKey: .parentSessionId)
        lastUserText = try c.decodeIfPresent(String.self, forKey: .lastUserText)
        purpose = try? c.decodeIfPresent(String.self, forKey: .purpose)
        prompt = (try? c.decodeIfPresent(DesktopPrompt.self, forKey: .prompt)) ?? nil
        task = (try? c.decodeIfPresent(TaskOrigin.self, forKey: .task)) ?? nil
        notification = try? c.decodeIfPresent(DesktopSessionNotice.self, forKey: .notification)
        completionNotification = try? c.decodeIfPresent(DesktopSessionNotice.self, forKey: .completionNotification)
        last = try? c.decodeIfPresent(DesktopAssistantPreview.self, forKey: .last)
        lastUserAt = try? c.decodeIfPresent(Double.self, forKey: .lastUserAt)
        suppressCompletionNotification = (try? c.decodeIfPresent(Bool.self, forKey: .suppressCompletionNotification)) ?? false
        closed = false
    }
}

/// The part of a session's `prompt` the S2 row line needs. Lenient: any field
/// may be missing on an older host.
struct DesktopPrompt: Decodable, Hashable, Sendable {
    var question: String?
    var kind: String?
    var command: String?
    var website: String?
    var askedAt: Double?

    private enum CodingKeys: String, CodingKey { case question, kind, permission, signIn, askedAt }
    private struct Permission: Decodable { var command: String? }
    private struct SignIn: Decodable { var website: String? }

    init(question: String? = nil, kind: String? = nil, command: String? = nil, website: String? = nil,
         askedAt: Double? = nil) {
        self.question = question; self.kind = kind; self.command = command; self.website = website
        self.askedAt = askedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try? c.decodeIfPresent(String.self, forKey: .question)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        command = (try? c.decodeIfPresent(Permission.self, forKey: .permission))??.command
        website = (try? c.decodeIfPresent(SignIn.self, forKey: .signIn))??.website
        askedAt = try? c.decodeIfPresent(Double.self, forKey: .askedAt)
    }
}

struct SessionsResponse: Decodable { let sessions: [APISession] }
struct ResumableAPISession: Decodable {
    let sessionId: String
    let cwd: String?
    let project: String?
    let title: String
    let lastActivityAt: Double?
    let lastUserText: String?
    let agent: String
    let model: String?
    let searchMatched: Bool?
    let rank: Double?
    /// When the answering host last ran this session (ms, from its own lease),
    /// so the row can go to the host that ran it last — see `ClosedRowOwner`.
    /// nil if it never ran it there, or from an older host.
    let lastRunHereAt: Double?
    /// "task-edit" for a closed scheduled-task edit chat; Sessions leaves it out.
    var purpose: String? = nil
    var task: TaskOrigin? = nil

    init(
        sessionId: String,
        cwd: String?,
        project: String?,
        title: String,
        lastActivityAt: Double?,
        lastUserText: String?,
        agent: String = "claude",
        model: String? = nil,
        searchMatched: Bool? = nil,
        rank: Double? = nil,
        lastRunHereAt: Double? = nil
    ) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.project = project
        self.title = title
        self.lastActivityAt = lastActivityAt
        self.lastUserText = lastUserText
        self.agent = agent
        self.model = model
        self.searchMatched = searchMatched
        self.rank = rank
        self.lastRunHereAt = lastRunHereAt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, cwd, project, title, lastActivityAt, lastUserText, agent, model, searchMatched, rank,
             lastRunHereAt, purpose, task
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        title = try c.decode(String.self, forKey: .title)
        lastActivityAt = try c.decodeIfPresent(Double.self, forKey: .lastActivityAt)
        lastUserText = try c.decodeIfPresent(String.self, forKey: .lastUserText)
        // Hosts predating Codex resume omitted `agent`; every row they emitted
        // was Claude, so that is the only backward-compatible default.
        agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? "claude"
        model = try c.decodeIfPresent(String.self, forKey: .model)
        searchMatched = try c.decodeIfPresent(Bool.self, forKey: .searchMatched)
        rank = try c.decodeIfPresent(Double.self, forKey: .rank)
        lastRunHereAt = try c.decodeIfPresent(Double.self, forKey: .lastRunHereAt)
        purpose = try? c.decodeIfPresent(String.self, forKey: .purpose)
        task = try? c.decodeIfPresent(TaskOrigin.self, forKey: .task)
    }
}

/// Which host a closed row belongs to. `~/.claude/projects` and
/// `~/.codex/sessions` are synced, so EVERY host lists every closed transcript;
/// the row used to go to whichever host came first in hosts.json, so a session
/// last run on the Air became a Pro row and forking it ran on the Pro. Lease
/// files are not synced, so each host can only say when IT last ran the
/// session (`lastRunHereAt`). The row goes to the host with the latest answer,
/// else to the first host in config order, so no row is dropped.
enum ClosedRowOwner {
    /// `hosts` in config order, each with the closed rows it listed and when it
    /// last ran each one (nil: never, as far as its lease knows). Returns
    /// sessionId → host URL.
    static func assign(hosts: [(url: String, rows: [(id: String, ranHereAt: Double?)])]) -> [String: String] {
        var owner: [String: String] = [:]
        var latest: [String: Double] = [:]
        for host in hosts {
            for row in host.rows {
                if owner[row.id] == nil { owner[row.id] = host.url }
                if let at = row.ranHereAt, at > (latest[row.id] ?? -.infinity) {
                    latest[row.id] = at
                    owner[row.id] = host.url
                }
            }
        }
        return owner
    }
}
struct ResumableResponse: Decodable {
    let sessions: [ResumableAPISession]
    /// Cursor for the next page, or nil when this page exhausted the matches.
    /// Optional because an older host omits it entirely.
    let nextBefore: Double?
    /// B12: every closed session the host would page through (first page only;
    /// nil from an older host or before its background count lands).
    var total: Int? = nil
}
struct RankedSearchResponse: Decodable {
    let sessions: [ResumableAPISession]
    let nextCursor: String?
}
struct HostInfoResponse: Decodable { let hostId: String; let hostName: String }
struct SessionStatesResponse: Decodable { let needsInputSessionIds: [String] }
struct DesktopDirsResponse: Decodable { let inbox: String }
struct DesktopNewSessionResponse: Decodable {
    let ok: Bool?
    let sessionId: String?
    let tmuxName: String?
    let cwd: String?
    let agent: String?
}

enum RemoteTransport: String, Codable {
    /// Real mosh when it's installed locally, plain ssh otherwise. Right for
    /// hosts with a direct UDP path (LAN, a mesh VPN).
    case automatic
    /// Plain ssh, always.
    case ssh
    /// mosh with its UDP carried inside the ssh stream (`scripts/mosh-bridged`):
    /// predictive local echo and roaming over a TCP-only path such as the
    /// Cloudflare Access ssh aliases. Falls back to ssh if the wrapper is
    /// missing locally.
    case moshBridged = "mosh-bridged"
}

struct DesktopCloudflareCredential: Codable, Equatable {
    let clientID: String
    let clientSecret: String
}

enum DesktopCredentialStore {
    private static let service = "com.eugenechan.lfg-desktop.cloudflare-access"
    private static let fallbackFileName = "lfg-access-service-token.private.json"

    private struct PrivatePayload: Decodable {
        let hostURL: String?
        let hostURLs: [String]?
        let clientID: String
        let clientSecret: String
    }

    static func origin(for rawURL: String) -> String? {
        guard var components = URLComponents(string: rawURL),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              scheme == "https" else { return nil }
        components.scheme = scheme
        components.host = host
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func load(for rawURL: String) -> DesktopCloudflareCredential? {
        guard let account = origin(for: rawURL) else { return nil }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let credential = try? JSONDecoder().decode(DesktopCloudflareCredential.self, from: data) {
            return credential
        }
        return privateFallback(for: account)
    }

    static func privateFallback(
        for rawURL: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> DesktopCloudflareCredential? {
        guard let requestedOrigin = origin(for: rawURL) else { return nil }
        let file = homeDirectory
            .appendingPathComponent(".cloudflared", isDirectory: true)
            .appendingPathComponent(fallbackFileName)
        guard let data = try? Data(contentsOf: file),
              let payload = try? JSONDecoder().decode(PrivatePayload.self, from: data),
              (payload.hostURLs ?? payload.hostURL.map { [$0] } ?? [])
                .contains(where: { origin(for: $0) == requestedOrigin }),
              !payload.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !payload.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return DesktopCloudflareCredential(
            clientID: payload.clientID,
            clientSecret: payload.clientSecret
        )
    }

    static func save(_ credential: DesktopCloudflareCredential, for rawURL: String) throws {
        guard let account = origin(for: rawURL),
              !credential.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !credential.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CredentialError.invalid
        }
        let data = try JSONEncoder().encode(credential)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let update: [CFString: Any] = [kSecValueData: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData] = data
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw CredentialError.keychain(addStatus) }
        } else if status != errSecSuccess {
            throw CredentialError.keychain(status)
        }
    }

    enum CredentialError: LocalizedError {
        case invalid
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalid: return "Credential requires an HTTPS host URL, client ID, and client secret."
            case .keychain(let status): return "Keychain error \(status)."
            }
        }
    }
}

enum DesktopAPI {
    static func request(_ url: URL, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let credential = DesktopCredentialStore.load(for: url.absoluteString) {
            authorize(&request, credential: credential)
        }
        return request
    }

    static func authorize(_ request: inout URLRequest, credential: DesktopCloudflareCredential) {
        request.setValue(credential.clientID, forHTTPHeaderField: "CF-Access-Client-Id")
        request.setValue(credential.clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
    }
}

// MARK: - Host state

struct HostState: Identifiable {
    let url: String
    let sshTarget: String?
    var remoteTransport: RemoteTransport = .automatic
    var displayName: String?
    var info: HostInfoResponse?
    var sessions: [APISession] = []
    var closedSessions: [APISession] = []
    /// sessionId → when THIS host last ran it, for `closedSessions` (ClosedRowOwner).
    var closedRanHereAt: [String: Double] = [:]
    /// Cursor for the page after `closedSessions`, from the host's `nextBefore`.
    /// nil when the host's closed corpus is exhausted (or predates paging).
    var closedNextBefore: Double? = nil
    /// B12: how many closed sessions this host lists in all (nil when unknown).
    var closedTotal: Int? = nil
    var needsInputSessionIds: Set<String> = []
    var error: String?
    var isLocal: Bool = false

    var id: String { url }

    var label: String {
        Config.HostEntry(url: url, displayName: displayName)
            .displayLabel(reportedHostName: info?.hostName)
    }
}

enum HostConnectionStatus: Equatable {
    case connected, connecting, offline

    var label: String {
        switch self {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .offline: return "Offline"
        }
    }
}

/// Pure connection-presentation rules shared by the title-bar UI and the
/// desktop feature tests. An unresolved host is connecting, never offline.
enum ConnectionPresentation {
    static func status(resolved: Bool, reachable: Bool) -> HostConnectionStatus {
        guard resolved else { return .connecting }
        return reachable ? .connected : .offline
    }

    static func aggregate(configured: Int, resolved: Int, reachable: Int) -> HostConnectionStatus {
        guard configured > 0, resolved >= configured else { return .connecting }
        return reachable > 0 ? .connected : .offline
    }
}

/// One session joined with the host it lives on — the unit the list renders.
struct SessionItem: Identifiable {
    let session: APISession
    let hostURL: String
    let hostId: String
    let hostLabel: String
    let hostIsLocal: Bool
    let hostSSHTarget: String?
    let hostRemoteTransport: RemoteTransport
    let needsInput: Bool
    /// The host did not answer the last refresh; this is its last good row
    /// (DF5: kept, dimmed, in Recent).
    let hostOffline: Bool

    init(
        session: APISession,
        hostURL: String,
        hostId: String,
        hostLabel: String,
        hostIsLocal: Bool,
        hostSSHTarget: String?,
        hostRemoteTransport: RemoteTransport = .automatic,
        needsInput: Bool = false,
        hostOffline: Bool = false
    ) {
        self.hostOffline = hostOffline
        self.session = session
        self.hostURL = hostURL
        self.hostId = hostId
        self.hostLabel = hostLabel
        self.hostIsLocal = hostIsLocal
        self.hostSSHTarget = hostSSHTarget
        self.hostRemoteTransport = hostRemoteTransport
        self.needsInput = needsInput
    }

    var id: String { "\(hostId)-\(session.id)" }

    var canOpen: Bool {
        session.tmuxName != nil || opensByResume
    }

    var opensByResume: Bool {
        session.closed
            && session.tmuxName == nil
            && session.sessionId != nil
            && Opener.canResume(agent: session.agent)
    }

    var canFork: Bool {
        session.sessionId?.isEmpty == false
            && (session.agent == "claude" || session.agent == "codex")
    }

    enum Status: Int, CaseIterable {
        case needsInput, paused, working, idle, closed
        var title: String {
            switch self {
            case .needsInput: return "Needs Input"
            case .paused: return "Paused"
            case .working: return "Working"
            case .idle: return "Idle"
            case .closed: return "Closed"
            }
        }
    }

    var status: Status {
        if session.closed { return .closed }
        // A down host's last row is not known to be working or waiting any more.
        if hostOffline { return .idle }
        if needsInput { return .needsInput }
        if session.status == "blocked" { return .paused }
        if session.busy { return .working }
        return .idle
    }
}

/// Compact, deterministic slices for the menu-bar window. A row appears once:
/// actionable first, then active, then the most recent remainder.
struct MenuBarSessionProjection {
    static let activeLimit = 4
    static let recentLimit = 5

    let needsInput: [SessionItem]
    let running: [SessionItem]
    let recent: [SessionItem]
    let needsInputCount: Int
    let runningCount: Int
    let recentCount: Int

    init(items: [SessionItem], query: String = "") {
        let terms = SessionSearch.terms(query)
        let searchFirst: (SessionItem, SessionItem) -> Bool = { SessionSearch.precedes($0, $1, terms: terms) }
        let matchingItems = items.filter { SessionSearch.matches($0, query: query) }
        let actionable = matchingItems.filter { $0.status == .needsInput }
            .sorted(by: terms.isEmpty ? Self.oldestFirst : searchFirst)
        let active = matchingItems.filter { $0.status == .working }
            .sorted(by: terms.isEmpty ? Self.newestFirst : searchFirst)
        let remainder = matchingItems.filter { $0.status != .needsInput && $0.status != .working }
            .sorted(by: terms.isEmpty ? Self.newestFirst : searchFirst)

        needsInputCount = actionable.count
        runningCount = active.count
        recentCount = remainder.count
        needsInput = Array(actionable.prefix(Self.activeLimit))
        running = Array(active.prefix(Self.activeLimit))
        recent = Array(remainder.prefix(Self.recentLimit))
    }

    private static func oldestFirst(_ lhs: SessionItem, _ rhs: SessionItem) -> Bool {
        let left = lhs.session.lastActivityAt ?? 0
        let right = rhs.session.lastActivityAt ?? 0
        return left == right ? lhs.id < rhs.id : left < right
    }

    private static func newestFirst(_ lhs: SessionItem, _ rhs: SessionItem) -> Bool {
        let left = lhs.session.lastActivityAt ?? 0
        let right = rhs.session.lastActivityAt ?? 0
        return left == right ? lhs.id < rhs.id : left > right
    }
}

/// How a typed query is matched against a session.
///
/// Two callers, and they have to agree. The host matches closed sessions across
/// its whole corpus (`GET /api/sessions/resumable?q=`, see `src/session-index.ts`)
/// while live sessions are matched here, because the app already holds all of
/// them and asking the host again would only duplicate rows. Different rules
/// would mean `fix preamble` finding the closed conversations about both words
/// and silently dropping the live one.
///
/// The rule, mirroring the host: lowercase, split on whitespace, every term must
/// appear somewhere. Terms AND and may land in different fields.
enum SessionSearch {
    static func terms(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    static func matches(_ item: SessionItem, query: String) -> Bool {
        matches(item, terms: terms(query))
    }

    static func matches(_ item: SessionItem, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        let session = item.session
        return matches(fields: [session.title, session.project, session.cwd, session.lastUserText,
                                session.model, session.agent, item.hostLabel, session.sessionId],
                       terms: terms)
    }

    static func matches(_ session: ResumableAPISession, terms: [String]) -> Bool {
        if session.searchMatched == true { return true }
        return matches(fields: [session.title, session.project, session.cwd, session.lastUserText,
                         session.model, session.agent, session.sessionId],
                terms: terms)
    }

    static func precedes(_ lhs: SessionItem, _ rhs: SessionItem, terms: [String]) -> Bool {
        SessionSearchOrder.precedes(
            priority: SessionSearchOrder.priority(terms: terms, cwd: lhs.session.cwd,
                                                 project: lhs.session.project, title: lhs.session.title),
            activity: lhs.session.lastActivityAt, id: lhs.id,
            otherPriority: SessionSearchOrder.priority(terms: terms, cwd: rhs.session.cwd,
                                                      project: rhs.session.project, title: rhs.session.title),
            otherActivity: rhs.session.lastActivityAt, otherID: rhs.id)
    }

    static func ordered(_ items: [SessionItem], terms: [String]) -> [SessionItem] {
        items.sorted { precedes($0, $1, terms: terms) }
    }

    private static func matches(fields: [String?], terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        let hay = fields.compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: "\n").lowercased()
        guard !hay.isEmpty else { return false }
        return terms.allSatisfy { hay.contains($0) }
    }
}

// MARK: - New-session planning

/// The complete, deterministic decision needed before the API call. Keeping it
/// value-only makes the search-to-directory behavior headlessly testable.
struct DesktopNewSessionPlan: Equatable {
    let hostURL: String
    let cwd: String
    let agent: String
    let model: String
}

enum DesktopNewSessionPlanner {
    /// Catalogs mirror `LFGCore.AgentKind` in the iOS client. A transcript may
    /// carry a retired model, so restore through the current catalog before a
    /// create request reaches the server's allowlist.
    private static let modelsByAgent: [String: [String]] = [
        "claude": ["claude-opus-5", "claude-fable-5", "claude-sonnet-5",
                   "claude-haiku-4-5", "opus", "fable", "sonnet", "haiku"],
        "codex": ["gpt-6.1-sol", "gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
                  "gpt-5.3-codex-spark"],
    ]

    static let defaultAgent = "claude"
    static var defaultModel: String { "" }

    static func plan(
        query rawQuery: String,
        items: [SessionItem],
        defaultHostURL: String?,
        inbox: String?
    ) -> DesktopNewSessionPlan? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            guard let hostURL = nonempty(defaultHostURL), let cwd = normalizedPath(inbox) else {
                return nil
            }
            return DesktopNewSessionPlan(
                hostURL: hostURL, cwd: cwd, agent: defaultAgent, model: defaultModel)
        }

        let terms = SessionSearch.terms(query)
        let matching = items.filter {
            normalizedPath($0.session.cwd) != nil && SessionSearch.matches($0, terms: terms)
        }
        guard let directorySource = matching.max(by: {
            let left = directoryScore($0, query: query, terms: terms)
            let right = directoryScore($1, query: query, terms: terms)
            if left != right { return left < right }
            let leftActivity = $0.session.lastActivityAt ?? 0
            let rightActivity = $1.session.lastActivityAt ?? 0
            return leftActivity == rightActivity ? $0.id > $1.id : leftActivity < rightActivity
        }), let cwd = normalizedPath(directorySource.session.cwd) else {
            return nil
        }

        // Once the query identifies a directory, model inference is deliberately
        // broader than the matches: the newest session in that exact cwd is the
        // source of truth even when its title did not contain the query.
        let history = items
            .filter {
                $0.hostURL == directorySource.hostURL
                    && normalizedPath($0.session.cwd) == cwd
                    && modelsByAgent[$0.session.agent] != nil
            }
            .sorted {
                let left = $0.session.lastActivityAt ?? 0
                let right = $1.session.lastActivityAt ?? 0
                return left == right ? $0.id < $1.id : left > right
            }
        // Same two-tier rule as iOS: prefer the newest readable model in the
        // directory; only when none is readable use the newest known agent's
        // current default. A newer metadata-only row must not erase a model we
        // can still recover from the next transcript.
        let selection = history.first(where: { nonempty($0.session.model) != nil })
            .map(restoredSelection(for:))
            ?? history.first.map(restoredSelection(for:))
            ?? (agent: defaultAgent, model: defaultModel)
        return DesktopNewSessionPlan(
            hostURL: directorySource.hostURL,
            cwd: cwd,
            agent: selection.agent,
            model: selection.model
        )
    }

    private static func directoryScore(_ item: SessionItem, query: String, terms: [String]) -> Int {
        guard let cwd = normalizedPath(item.session.cwd) else { return Int.min }
        let q = query.lowercased()
        let path = cwd.lowercased()
        let leaf = (cwd as NSString).lastPathComponent.lowercased()
        let project = item.session.project.lowercased()
        if path == q || leaf == q { return 4 }
        if project == q { return 3 }
        if leaf.hasPrefix(q) || project.hasPrefix(q) { return 2 }
        if terms.allSatisfy({ path.contains($0) || project.contains($0) }) { return 1 }
        return 0
    }

    private static func restoredSelection(for item: SessionItem) -> (agent: String, model: String) {
        let agent = item.session.agent
        guard modelsByAgent[agent] != nil else {
            return (defaultAgent, defaultModel)
        }
        // Keep any id the server accepts, not just this build's list. The row
        // ran on that host, so its model exists there; checking the hardcoded
        // list swapped every newer model (gpt-6.1-sol) for the agent default.
        guard let model = nonempty(item.session.model), isSafeModelID(model) else {
            return (agent, "")
        }
        return (agent, model)
    }

    /// Mirrors the server's `isSafeModelId` (`^[A-Za-z0-9_.:-]{1,80}$`), the
    /// only check `POST /api/sessions/new` applies to a model.
    private static func isSafeModelID(_ model: String) -> Bool {
        guard model.utf8.count <= 80 else { return false }
        return model.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 48...57, 65...90, 97...122, 45, 46, 58, 95: return true
            default: return false
            }
        }
    }

    private static func normalizedPath(_ raw: String?) -> String? {
        guard var path = nonempty(raw) else { return nil }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func nonempty(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}

// MARK: - Config

enum Config {
    static var dir: URL {
        var environment = ProcessInfo.processInfo.environment
        #if DEBUG
        // FlowDeck's macOS launcher currently omits custom environment and
        // arguments. A development-only wrapper can scope verification through
        // its own Info.plist, without editing the user's host list.
        if environment["LFG_DESKTOP_CONFIG_DIR"] == nil,
           let path = Bundle.main.object(forInfoDictionaryKey: "LFGDevelopmentConfigDirectory") as? String {
            environment["LFG_DESKTOP_CONFIG_DIR"] = path
        }
        #endif
        return directory(
            environment: environment,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser
        )
    }
    static var hostsFile: URL { dir.appendingPathComponent("hosts.json") }
    static var hiddenDirsFile: URL { dir.appendingPathComponent("hidden-dirs.json") }

    struct HostEntry: Codable, Equatable, Identifiable {
        var url: String
        var ssh: String?
        var displayName: String?
        var transport: RemoteTransport

        var id: String { url }

        enum CodingKeys: String, CodingKey { case url, ssh, displayName, transport }

        init(
            url: String,
            ssh: String? = nil,
            displayName: String? = nil,
            transport: RemoteTransport = .automatic
        ) {
            self.url = url
            self.ssh = ssh
            self.displayName = displayName
            self.transport = transport
        }

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let url = try? single.decode(String.self) {
                self.url = url
                self.ssh = nil
                self.displayName = nil
                self.transport = .automatic
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = try c.decode(String.self, forKey: .url)
            ssh = try c.decodeIfPresent(String.self, forKey: .ssh)
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
            transport = try c.decodeIfPresent(RemoteTransport.self, forKey: .transport) ?? .automatic
        }

        func encode(to encoder: Encoder) throws {
            let name = Config.normalizedDisplayName(displayName)
            if ssh == nil && name == nil && transport == .automatic {
                var single = encoder.singleValueContainer()
                try single.encode(url)
                return
            }
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(url, forKey: .url)
            try c.encodeIfPresent(ssh, forKey: .ssh)
            try c.encodeIfPresent(name, forKey: .displayName)
            if transport != .automatic {
                try c.encode(transport, forKey: .transport)
            }
        }

        func displayLabel(reportedHostName: String?) -> String {
            if let displayName = Config.normalizedDisplayName(displayName) {
                return displayName
            }
            if let reportedHostName, !reportedHostName.isEmpty {
                return String(reportedHostName.split(separator: ".").first ?? Substring(reportedHostName))
            }
            if let components = URLComponents(string: url), let host = components.host {
                return components.port.map { "\(host):\($0)" } ?? host
            }
            if let range = url.range(of: "://") { return String(url[range.upperBound...]) }
            return url
        }
    }

    struct HostsFile: Codable { var hosts: [HostEntry] }

    /// Canonical private remotes included on a fresh install. Existing non-empty
    /// host files remain authoritative and are never silently rewritten.
    static let bundledHosts = [
        HostEntry(
            url: "https://lfg-pro.eugenechantk.me",
            ssh: "pro",
            displayName: "Pro",
            transport: .moshBridged
        ),
        HostEntry(
            url: "https://lfg-air.eugenechantk.me",
            ssh: "air",
            displayName: "Air",
            transport: .moshBridged
        ),
    ]

    static let preferredHost = bundledHosts[0]

    static func entryForNewHost(url: String, ssh: String?) -> HostEntry {
        guard let bundled = bundledHosts.first(where: { $0.url == url }) else {
            return HostEntry(url: url, ssh: ssh)
        }
        return HostEntry(
            url: url,
            ssh: ssh ?? bundled.ssh,
            displayName: bundled.displayName,
            transport: bundled.transport
        )
    }

    /// Production uses the standard home-directory location. The explicit
    /// override gives UI automation a disposable config root so it never has
    /// to edit the user's real host list.
    static func directory(environment: [String: String], homeDirectory: URL) -> URL {
        if let override = environment["LFG_DESKTOP_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return homeDirectory.appendingPathComponent(".config/lfg-desktop", isDirectory: true)
    }

    static func loadHosts() -> [HostEntry] {
        loadOrSeedHosts(in: dir)
    }

    static func loadOrSeedHosts(in directory: URL) -> [HostEntry] {
        if let hosts = loadHosts(from: directory), !hosts.isEmpty { return hosts }
        try? saveHosts(bundledHosts, to: directory)
        return bundledHosts
    }

    static func sshTarget(for entry: HostEntry) -> String? {
        if let ssh = entry.ssh?.trimmingCharacters(in: .whitespacesAndNewlines), !ssh.isEmpty {
            return ssh
        }
        guard let host = URL(string: entry.url)?.host, !host.isEmpty else { return nil }
        return "\(NSUserName())@\(host)"
    }

    static func saveHosts(_ hosts: [HostEntry]) throws {
        try saveHosts(hosts, to: dir)
    }

    static func loadHosts(from directory: URL) -> [HostEntry]? {
        let file = directory.appendingPathComponent("hosts.json")
        guard let data = try? Data(contentsOf: file) else { return nil }
        return decodeHosts(data)
    }

    static func saveHosts(_ hosts: [HostEntry], to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try encodeHosts(hosts)
        try data.write(to: directory.appendingPathComponent("hosts.json"), options: .atomic)
    }

    static func decodeHosts(_ data: Data) -> [HostEntry]? {
        guard let hosts = try? JSONDecoder().decode(HostsFile.self, from: data).hosts else { return nil }
        return hosts.map(migrateBundledTransport)
    }

    /// The bundled Cloudflare hosts shipped with `"transport": "ssh"` while that
    /// path could not carry mosh; `mosh-bridged` lifted that. An on-disk entry
    /// for one of those URLs that still says `ssh` is the old default, not a
    /// choice, so it reads as bridged mosh. Any other URL's `ssh` is respected.
    /// The file itself is not rewritten here.
    static func migrateBundledTransport(_ entry: HostEntry) -> HostEntry {
        guard entry.transport == .ssh,
              bundledHosts.contains(where: { $0.url == entry.url }) else { return entry }
        var migrated = entry
        migrated.transport = .moshBridged
        return migrated
    }

    static func encodeHosts(_ hosts: [HostEntry]) throws -> Data {
        let normalized = hosts.map {
            HostEntry(
                url: $0.url,
                ssh: $0.ssh,
                displayName: normalizedDisplayName($0.displayName),
                transport: $0.transport
            )
        }
        return try JSONEncoder().encode(HostsFile(hosts: normalized))
    }

    static func normalizedDisplayName(_ name: String?) -> String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Hidden directories

    /// The directory mute list, persisted beside `hosts.json` in the same
    /// config dir — so `LFG_DESKTOP_CONFIG_DIR` isolates it for UI automation
    /// exactly like the host list, and it is a plain editable file.
    ///
    /// Deliberately NOT shared with the iOS client: hiding is a per-device
    /// viewing preference, and the whole point of the desktop app is to be the
    /// surface where you can still see everything.
    struct HiddenDirsFile: Codable { var hidden: [String] }

    static func loadHiddenDirs() -> HiddenDirs { loadHiddenDirs(from: dir) }

    static func loadHiddenDirs(from directory: URL) -> HiddenDirs {
        let file = directory.appendingPathComponent("hidden-dirs.json")
        guard let data = try? Data(contentsOf: file) else { return HiddenDirs() }
        return decodeHiddenDirs(data)
    }

    static func saveHiddenDirs(_ dirs: HiddenDirs) throws { try saveHiddenDirs(dirs, to: dir) }

    static func saveHiddenDirs(_ dirs: HiddenDirs, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encodeHiddenDirs(dirs)
            .write(to: directory.appendingPathComponent("hidden-dirs.json"), options: .atomic)
    }

    /// Tolerant of a hand-edited file: a bare JSON array works as well as the
    /// `{"hidden": […]}` object this writes, and `HiddenDirs` drops entries that
    /// aren't absolute paths or patterns rather than storing them broken.
    static func decodeHiddenDirs(_ data: Data) -> HiddenDirs {
        if let object = try? JSONDecoder().decode(HiddenDirsFile.self, from: data) {
            return HiddenDirs(object.hidden)
        }
        if let array = try? JSONDecoder().decode([String].self, from: data) {
            return HiddenDirs(array)
        }
        return HiddenDirs()
    }

    static func encodeHiddenDirs(_ dirs: HiddenDirs) throws -> Data {
        try JSONEncoder().encode(HiddenDirsFile(hidden: dirs.paths))
    }
}

// MARK: - Store

@MainActor
final class SessionStore: ObservableObject {
    @Published var showingScheduledTasks = false
    @Published var showingMessages = false
    @Published var configuredHosts: [Config.HostEntry] = Config.loadHosts()
    /// Directories muted on THIS Mac — see `Config.loadHiddenDirs`.
    @Published var hiddenDirs: HiddenDirs = Config.loadHiddenDirs()
    @Published var hosts: [HostState] = []
    @Published var duplicateHostsByURL: [String: HostState] = [:]
    @Published var refreshing = false
    let accountUsage = AccountUsageStore()

    func refreshAccountUsage() async {
        let entries = configuredHosts
        let hosts = entries.map { AccountUsageHost(id: $0.url, label: displayLabel(for: $0)) }
        // Build authorized requests on the main actor; credentials stay in the
        // existing credential store rather than a parallel usage client.
        let requests = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (String, URLRequest)? in
            guard let base = URL(string: entry.url) else { return nil }
            var request = DesktopAPI.request(base.appendingPathComponent("api/account-usage"))
            request.timeoutInterval = 20
            return (entry.url, request)
        })
        await accountUsage.refresh(hosts: hosts) { host in
            guard let request = requests[host.id] else { throw URLError(.badURL) }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(AccountUsageResponse.self, from: data)
        }
    }
    @Published var lastRefreshed: Date?
    // App-owned synchronization survives closed windows and the Tasks view.
    var statusFeed: DesktopSessionStatusFeed?
    var statusPollingTask: Task<Void, Never>?
    var statusReconciliation = DesktopStatusReconciliation()
    var notificationTracker = DesktopNotificationTracker()
    var onSessionNotification: ((DesktopSessionNotification) -> Void)?
    var notificationSettleTask: Task<Void, Never>?
    private var refreshingHosts: Set<String> = []
    private var refreshRequestedHosts: Set<String> = []
    var hostSnapshots: [String: HostState] = [:]
    private var historyTasks: [String: Task<Void, Never>] = [:]
    @Published var movingIds: Set<String> = []
    @Published var closingIds: Set<String> = []
    @Published var creatingSession = false
    @Published var handingOffIds: Set<String> = []
    @Published var forkingIds: Set<String> = []

    // MARK: Search across every session on every host
    //
    // The list holds each host's newest 100 closed sessions, so filtering
    // `items` locally could only ever find what that page happened to include —
    // a conversation from three weeks ago was unfindable no matter what you
    // typed. A query therefore goes to the hosts (`?q=`), which match across
    // every transcript they have and page the results with their own cursor.
    // Live sessions stay local: the app already has all of them.

    @Published var searchQuery = ""
    /// Closed matches from every host, deduped and live-filtered.
    @Published var searchClosed: [SessionItem] = []
    /// A query is typed but its first page hasn't landed — the list says so
    /// rather than showing "no results", which would be a lie mid-flight.
    @Published var searchLoading = false
    @Published var searchLoadingMore = false

    private var searchTask: Task<Void, Never>?
    private var searchPagesByHost: [String: [ResumableAPISession]] = [:]
    private var searchNextCursorByHost: [String: String] = [:]

    /// Debounce before a typed query hits the network — a normal word becomes
    /// one request per host instead of six.
    private static let searchDebounceNanos: UInt64 = 250_000_000
    /// Matches per host per page. The list has no infinite scroll, so this is
    /// deliberately larger than the iOS client's 60.
    static let searchPageSize = 100

    var canLoadMoreSearch: Bool {
        !searchQuery.isEmpty && !searchNextCursorByHost.isEmpty
    }

    /// Point the search at a new query. Cheap to call per keystroke: it
    /// debounces, and an unchanged query is a no-op.
    func setSearchQuery(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q != searchQuery else { return }
        searchQuery = q
        searchTask?.cancel()
        searchPagesByHost = [:]
        searchNextCursorByHost = [:]
        guard !q.isEmpty else {
            searchClosed = []
            searchLoading = false
            return
        }
        searchLoading = true
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.searchDebounceNanos)
            guard !Task.isCancelled else { return }
            await self?.performSearch(q)
        }
    }

    /// Ensure the host-backed search for the current text has landed before the
    /// create planner consumes it. A fast click immediately after typing should
    /// use the typed context, not whichever result page happened to be present.
    private func settleSearch(_ raw: String) async {
        setSearchQuery(raw)
        if let task = searchTask { await task.value }
    }

    /// Resolve, create, then hand the returned tmux session to the same opener
    /// every existing row uses. Returns user-facing error copy, or nil.
    func createSession(searchQuery rawQuery: String) async -> String? {
        guard !creatingSession else { return nil }
        creatingSession = true
        defer { creatingSession = false }

        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { await settleSearch(query) }

        guard let defaultHostURL = defaultCreationHostURL else {
            return "No host is configured for new sessions."
        }
        let inbox: String?
        if query.isEmpty {
            do {
                inbox = try await DesktopSessionCreator.fetchInbox(hostURL: defaultHostURL)
            } catch {
                return "Couldn't load Inbox: \(error.localizedDescription)"
            }
        } else {
            inbox = nil
        }

        let candidates = items + searchClosed
        guard let plan = DesktopNewSessionPlanner.plan(
            query: query,
            items: candidates,
            defaultHostURL: defaultHostURL,
            inbox: inbox
        ) else {
            return query.isEmpty
                ? "The default host did not provide an Inbox directory."
                : "No session with a working directory matches “\(query)”."
        }
        guard let host = creationHost(for: plan.hostURL) else {
            return "The host for \(plan.cwd) is no longer configured."
        }

        do {
            let created = try await DesktopSessionCreator.create(plan: plan, host: host)
            // Opening iTerm should not wait for every configured host to finish
            // its list refresh (one offline host can take several seconds).
            let opening = Task.detached { Opener.open(created) }
            await refresh()
            return await opening.value
        } catch {
            return "Create failed: \(error.localizedDescription)"
        }
    }

    private var defaultCreationHostURL: String? {
        for entry in configuredHosts {
            if let state = resolvedState(for: entry), state.error == nil { return entry.url }
        }
        return configuredHosts.first?.url ?? hosts.first?.url
    }

    func switchTool(_ item: SessionItem, agent: String) async -> String? {
        guard let id = item.session.sessionId,
              !handingOffIds.contains(id) else { return nil }
        guard let host = creationHost(for: item.hostURL) else { return "The source host is no longer configured." }
        handingOffIds.insert(id)
        defer { handingOffIds.remove(id) }
        do {
            let created = try await DesktopSessionCreator.switchTool(item: item, host: host, agent: agent)
            let opening = Task.detached { Opener.open(created) }
            await refresh()
            return await opening.value
        } catch { return "Switch tool failed: \(error.localizedDescription)" }
    }

    func canStartFork(_ item: SessionItem) -> Bool {
        guard item.canFork, let id = item.session.sessionId else { return false }
        return !forkingIds.contains(id)
    }

    func fork(_ item: SessionItem) async -> String? {
        guard canStartFork(item), let id = item.session.sessionId else { return nil }
        guard let host = creationHost(for: item.hostURL) else {
            return "The source host is no longer configured."
        }
        forkingIds.insert(id)
        defer { forkingIds.remove(id) }
        do {
            let created = try await DesktopSessionCreator.fork(item: item, host: host)
            let opening = Task.detached { Opener.open(created) }
            await refresh()
            return await opening.value
        } catch {
            return "Fork failed: \(error.localizedDescription)"
        }
    }

    private func creationHost(for url: String) -> HostState? {
        let resolved = hosts.first { $0.url == url } ?? duplicateHostsByURL[url]
        let entry = configuredHosts.first { $0.url == url }
        guard resolved != nil || entry != nil else { return nil }
        return HostState(
            url: url,
            sshTarget: entry.flatMap { Config.sshTarget(for: $0) } ?? resolved?.sshTarget,
            remoteTransport: entry?.transport ?? resolved?.remoteTransport ?? .automatic,
            displayName: entry?.displayName ?? resolved?.displayName,
            info: resolved?.info,
            error: resolved?.error,
            isLocal: resolved?.isLocal ?? isLocalURL(url)
        )
    }

    private func performSearch(_ q: String) async {
        let entries = Config.loadHosts()
        let excludes = hiddenDirs.paths
        var pages: [(String, [ResumableAPISession], String?, Bool)] = []
        await withTaskGroup(of: (String, [ResumableAPISession], String?, Bool).self) { group in
            for entry in entries {
                group.addTask {
                    let page = await Self.fetchRankedSearchPage(
                        entry: entry, query: q, cursor: nil, excludes: excludes)
                    return (entry.url, page.sessions, page.nextCursor, page.reset)
                }
            }
            for await r in group { pages.append(r) }
        }
        // A query that moved on while this was in flight owns the state now.
        guard q == searchQuery, !Task.isCancelled else { return }
        for (url, sessions, next, _) in pages {
            searchPagesByHost[url] = sessions
            searchNextCursorByHost[url] = next
        }
        searchLoading = false
        rebuildSearchResults()
    }

    func loadMoreSearch() async {
        guard !searchLoadingMore, !searchQuery.isEmpty else { return }
        let q = searchQuery
        let cursors = searchNextCursorByHost
        guard !cursors.isEmpty else { return }
        searchLoadingMore = true
        defer { searchLoadingMore = false }

        let entries = Config.loadHosts().filter { cursors[$0.url] != nil }
        let excludes = hiddenDirs.paths
        var pages: [(String, [ResumableAPISession], String?, Bool)] = []
        await withTaskGroup(of: (String, [ResumableAPISession], String?, Bool).self) { group in
            for entry in entries {
                let cursor = cursors[entry.url]
                group.addTask {
                    let page = await Self.fetchRankedSearchPage(
                        entry: entry, query: q, cursor: cursor, excludes: excludes)
                    return (entry.url, page.sessions, page.nextCursor, page.reset)
                }
            }
            for await r in group { pages.append(r) }
        }
        guard q == searchQuery else { return }
        for (url, sessions, next, reset) in pages {
            if reset { searchPagesByHost[url] = sessions }
            else { searchPagesByHost[url, default: []].append(contentsOf: sessions) }
            searchNextCursorByHost[url] = next
        }
        rebuildSearchResults()
    }

    // MARK: Closed-list paging (infinite scroll)
    //
    // `refreshHistory` loads each host's newest closed page independently;
    // reaching the bottom of the list pulls deeper pages here. Deeper pages
    // live OUTSIDE HostState so the periodic refresh replacing page 1 cannot
    // discard what the user scrolled down to. Cursor ownership: page 1's
    // `nextBefore` seeds a host's cursor, but once a deeper page has loaded,
    // the deepest page owns it — a refresh must not rewind the cursor or every
    // poll would re-fetch page 2 forever.

    @Published var closedLoadingMore = false
    /// Deeper closed pages per host URL, in load order (already row-shaped).
    private var moreClosedByHost: [String: [APISession]] = [:]
    /// host URL → sessionId → when that host last ran it, from every
    /// resumable/search page seen. Decides which host a closed row belongs to.
    private var closedRanHereAt: [String: [String: Double]] = [:]
    /// Where the next deeper page starts, per host URL.
    private var closedNextBeforeByHost: [String: Double] = [:]
    /// Hosts whose closed corpus was paged to the end. Terminal on purpose:
    /// anything that closes later is newer than every loaded row and arrives
    /// via page 1, never via a deeper page.
    private var closedExhaustedHosts: Set<String> = []

    var canLoadMoreClosed: Bool { !closedNextBeforeByHost.isEmpty }

    func loadMoreClosed() async {
        guard !closedLoadingMore else { return }
        let cursors = closedNextBeforeByHost
        guard !cursors.isEmpty else { return }
        closedLoadingMore = true
        defer { closedLoadingMore = false }

        let excludes = hiddenDirs.paths
        let entries = Config.loadHosts().filter { cursors[$0.url] != nil }
        var pages: [(String, [ResumableAPISession], Double?)] = []
        await withTaskGroup(of: (String, [ResumableAPISession], Double?).self) { group in
            for entry in entries {
                let before = cursors[entry.url]
                group.addTask {
                    // An empty query hits the host's plain (unsearched) closed
                    // list — same endpoint, same page shape, same cursor.
                    let page = await Self.fetchSearchPage(
                        entry: entry, query: "", before: before, excludes: excludes)
                    return (entry.url, page.sessions, page.nextBefore)
                }
            }
            for await r in group { pages.append(r) }
        }
        for (url, sessions, next) in pages {
            // A failed fetch looks like ([], nil). Leaving the cursor alone
            // retries on the next bottom-reach; marking exhausted here would
            // silently end paging on one flaky request.
            guard !sessions.isEmpty || next != nil else { continue }
            closedRanHereAt[url, default: [:]].merge(Self.ranHereAt(of: sessions)) { $1 }
            moreClosedByHost[url, default: []]
                .append(contentsOf: sessions.map(Self.closedSession(from:)))
            if let next {
                closedNextBeforeByHost[url] = next
            } else {
                closedNextBeforeByHost.removeValue(forKey: url)
                closedExhaustedHosts.insert(url)
            }
        }
        mergeDeeperClosedPages()
    }

    /// Fold the deeper pages into the already-built `hosts`, applying the same
    /// live/owner filters the refresh merge applies to page 1.
    private func mergeDeeperClosedPages() {
        guard !moreClosedByHost.isEmpty else { return }
        placeClosedRows(&hosts)
    }

    /// Give each closed row to exactly one host: drop rows live anywhere, then
    /// let `ClosedRowOwner` pick between the hosts that listed it. Rebuilt from
    /// page 1 plus deeper pages every time, so a row moves to its owner as soon
    /// as the owner lists it, even if another host listed it first.
    private func placeClosedRows(_ hostStates: inout [HostState]) {
        let liveIds = Self.liveSessionIDs(in: hostStates)
        let listed = hostStates.map { $0.closedSessions + (moreClosedByHost[$0.url] ?? []) }
        let owners = ClosedRowOwner.assign(hosts: hostStates.indices.map { i in
            let ranAt = closedRanHereAt[hostStates[i].url] ?? [:]
            return (url: hostStates[i].url,
                    rows: listed[i].compactMap(\.sessionId).filter { !liveIds.contains($0) }
                        .map { (id: $0, ranHereAt: ranAt[$0]) })
        })
        for i in hostStates.indices {
            var seen = Set<String>()
            let closed = listed[i].filter { session in
                guard let id = session.sessionId, owners[id] == hostStates[i].url else { return false }
                return seen.insert(id).inserted
            }
            hostStates[i].sessions = (hostStates[i].sessions.filter { !$0.closed } + closed).sorted {
                ($0.lastActivityAt ?? 0) > ($1.lastActivityAt ?? 0)
            }
        }
    }

    static func ranHereAt(of rows: [ResumableAPISession]) -> [String: Double] {
        Dictionary(rows.compactMap { r in r.lastRunHereAt.map { (r.sessionId, $0) } },
                   uniquingKeysWith: { _, newer in newer })
    }

    /// Published host lists include loaded history. Only actual live rows can
    /// suppress a closed search result or a synced transcript from another host.
    static func liveSessionIDs(in hosts: [HostState]) -> Set<String> {
        Set(hosts.flatMap { $0.sessions.filter { !$0.closed }.compactMap(\.sessionId) })
    }

    /// Collapse every host's search page into one list.
    ///
    /// Same three jobs as the normal closed merge — dedupe the transcripts both
    /// machines enumerate (`~/.claude/projects` is synced), drop anything live on
    /// ANY host, sort newest first — plus one specific to search: **re-apply the
    /// match**. `?q=` is a request, not a guarantee; a host on a build predating
    /// the parameter ignores it and answers with its ordinary newest-first page,
    /// and those rows would otherwise be shown as though they had matched.
    private func rebuildSearchResults() {
        let terms = SessionSearch.terms(searchQuery)
        let liveIds = Self.liveSessionIDs(in: hosts)
        let hostByURL = Dictionary(uniqueKeysWithValues: hosts.map { ($0.url, $0) })
        let entries = Config.loadHosts()
        for (url, page) in searchPagesByHost {
            closedRanHereAt[url, default: [:]].merge(Self.ranHereAt(of: page)) { $1 }
        }
        let owners = ClosedRowOwner.assign(hosts: entries.compactMap { entry in
            searchPagesByHost[entry.url].map { page in
                let ranAt = closedRanHereAt[entry.url] ?? [:]
                return (url: entry.url,
                        rows: page.filter { SessionSearch.matches($0, terms: terms) && !liveIds.contains($0.sessionId) }
                            .map { (id: $0.sessionId, ranHereAt: ranAt[$0.sessionId]) })
            }
        })
        var seen = Set<String>()
        var out: [SessionItem] = []
        for entry in entries {
            guard let page = searchPagesByHost[entry.url] else { continue }
            let host = hostByURL[entry.url]
            for r in page {
                guard SessionSearch.matches(r, terms: terms) else { continue }
                guard !liveIds.contains(r.sessionId), owners[r.sessionId] == entry.url,
                      seen.insert(r.sessionId).inserted else { continue }
                out.append(SessionItem(
                    session: Self.closedSession(from: r),
                    hostURL: entry.url,
                    hostId: host?.info?.hostId ?? entry.url,
                    hostLabel: host?.label ?? entry.url,
                    hostIsLocal: host?.isLocal ?? false,
                    hostSSHTarget: Config.sshTarget(for: entry),
                    hostRemoteTransport: entry.transport,
                    needsInput: false))
            }
        }
        // Search reaches every transcript each host has, not the pages already
        // loaded, so it needs the mute list applied independently — otherwise a
        // muted directory reappears the moment you type.
        searchClosed = Self.visible(
            SessionSearch.ordered(out, terms: terms),
            hiddenDirs: hiddenDirs)
    }

    var items: [SessionItem] {
        let all = hosts.flatMap { host in
            host.sessions.filter { $0.kind != "chat" }.map {
                SessionItem(
                    session: $0,
                    hostURL: host.url,
                    hostId: host.info?.hostId ?? host.url,
                    hostLabel: host.label,
                    hostIsLocal: host.isLocal,
                    hostSSHTarget: host.sshTarget,
                    hostRemoteTransport: host.remoteTransport,
                    needsInput: $0.sessionId.map(host.needsInputSessionIds.contains) ?? false,
                    hostOffline: host.error != nil
                )
            }
        }
        // A host can list one sessionId twice (e.g. a session resumed into a
        // new tmux pane while the old pane is still tracked). Duplicate row
        // IDs crash the AppKit-backed List on expand — keep the freshest.
        var byId: [String: SessionItem] = [:]
        var order: [String] = []
        for item in all {
            if let existing = byId[item.id] {
                if (item.session.lastActivityAt ?? 0) > (existing.session.lastActivityAt ?? 0) {
                    byId[item.id] = item
                }
            } else {
                byId[item.id] = item
                order.append(item.id)
            }
        }
        // The mute list is applied HERE, at the single point every surface
        // derives from — the main window's sections and counts, and the
        // menu-bar projection. Filtering per-view would have let the menu bar
        // keep advertising sessions the window refuses to show.
        return Self.visible(order.compactMap { byId[$0] }, hiddenDirs: hiddenDirs)
    }

    /// Pure so the feature test can exercise it without a live store or network.
    static func visible(_ items: [SessionItem], hiddenDirs: HiddenDirs) -> [SessionItem] {
        // A task's edit chat opens from that task's Change with chat button; Sessions leaves it out (as on the phone).
        let items = items.filter {
            let s = $0.session
            return SessionListMembership.includes(kind: s.kind, sessionID: s.sessionId,
                parentSessionID: s.parentSessionId, purpose: s.purpose, cwd: s.cwd)
        }
        guard !hiddenDirs.isEmpty else { return items }
        return items.filter { !hiddenDirs.hides(cwd: $0.session.cwd) }
    }

    /// A live session by id, ignoring the list's filters (mute list, task edit chats).
    func liveItem(sessionId: String) -> SessionItem? {
        for host in hosts {
            guard let s = host.sessions.first(where: { $0.sessionId == sessionId && !$0.closed }) else { continue }
            return SessionItem(session: s, hostURL: host.url, hostId: host.info?.hostId ?? host.url, hostLabel: host.label,
                               hostIsLocal: host.isLocal, hostSSHTarget: host.sshTarget, hostRemoteTransport: host.remoteTransport,
                               needsInput: host.needsInputSessionIds.contains(sessionId))
        }
        return nil
    }

    /// Live sessions the mute list is holding back — the number the disclosure
    /// shows. Closed rows are excluded: counting them would make the figure
    /// climb as closed pages load, and a count that moves on its own teaches
    /// you to ignore it.
    var hiddenLiveCount: Int {
        guard !hiddenDirs.isEmpty else { return 0 }
        return hosts
            .flatMap(\.sessions)
            .filter { !$0.closed && hiddenDirs.hides(cwd: $0.cwd) }
            .count
    }

    /// Every working directory this app has seen a session in, across all hosts,
    /// hidden ones included — they are the entries being managed. Feeds the
    /// settings picker so muting a directory is a click, not a typed path.
    var knownDirectories: [String] {
        var seen = Set<String>()
        for host in hosts {
            for session in host.sessions {
                if let p = session.cwd.flatMap(HiddenDirs.normalize) { seen.insert(p) }
            }
        }
        for item in searchClosed {
            if let p = item.session.cwd.flatMap(HiddenDirs.normalize) { seen.insert(p) }
        }
        return seen.sorted {
            (HiddenDirs.displayName(for: $0).lowercased(), $0)
                < (HiddenDirs.displayName(for: $1).lowercased(), $1)
        }
    }

    func hideDirectory(_ path: String) { setHiddenDirs(hiddenDirs.adding(path)) }
    func unhideDirectory(_ path: String) { setHiddenDirs(hiddenDirs.removing(path)) }

    private func setHiddenDirs(_ next: HiddenDirs) {
        guard next != hiddenDirs else { return }
        hiddenDirs = next
        try? Config.saveHiddenDirs(next)
    }

    var unreachableHosts: [String] {
        hosts.filter { $0.error != nil }.map(\.label)
    }

    var multipleHosts: Bool { hosts.filter { $0.error == nil }.count > 1 }

    var runningCount: Int { items.filter { $0.status == .working }.count }

    /// B12: how many closed sessions the hosts list in all, for "Recent N". The
    /// closed corpus is synced, so every host counts the same set: take the
    /// largest answer from a host that answered, nil when none sends it.
    var closedTotal: Int? {
        hosts.filter { $0.error == nil }.compactMap(\.closedTotal).max()
    }

    var connectionStatus: HostConnectionStatus {
        let states = configuredHosts.map(resolvedState(for:))
        return ConnectionPresentation.aggregate(
            configured: configuredHosts.count,
            resolved: states.compactMap { $0 }.count,
            reachable: states.compactMap { $0 }.filter { $0.error == nil }.count
        )
    }

    func connectionStatus(for entry: Config.HostEntry) -> HostConnectionStatus {
        let state = resolvedState(for: entry)
        return ConnectionPresentation.status(resolved: state != nil, reachable: state?.error == nil)
    }

    func displayLabel(for entry: Config.HostEntry) -> String {
        entry.displayLabel(reportedHostName: resolvedState(for: entry)?.info?.hostName)
    }

    func reloadConfiguration() {
        applyConfiguration(Config.loadHosts())
    }

    private var localHostname: String = {
        var name = ProcessInfo.processInfo.hostName.lowercased()
        for suffix in [".local", ".lan", ".home"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        return name
    }()

    struct MoveTarget: Identifiable, Hashable {
        let hostId: String
        let label: String
        let url: String

        var id: String { hostId }
    }

    func refresh(host requestedURL: String? = nil) async {
        let entries = Config.loadHosts()
        applyConfiguration(entries)
        statusFeed?.configure(urls: entries.map(\.url))
        let wanted = Set(entries.map(\.url))
        hostSnapshots = hostSnapshots.filter { wanted.contains($0.key) }
        for url in historyTasks.keys where !wanted.contains(url) {
            historyTasks.removeValue(forKey: url)?.cancel()
        }
        publishHostSnapshots()
        // Each host owns its in-flight snapshot. A slow/offline host cannot
        // hold up discovery or reconnect repair on a healthy host.
        await withTaskGroup(of: (HostState, UInt64).self) { group in
            for entry in entries where requestedURL == nil || entry.url == requestedURL {
                guard refreshingHosts.insert(entry.url).inserted else {
                    refreshRequestedHosts.insert(entry.url)
                    continue
                }
                let revision = statusReconciliation.revision
                group.addTask { (await Self.fetchHost(entry: entry), revision) }
            }
            refreshing = !refreshingHosts.isEmpty
            for await (result, revision) in group {
                let url = result.url
                refreshingHosts.remove(url)
                if configuredHosts.contains(where: { $0.url == url }) {
                    var state = result
                    if let last = hostSnapshots[url] {
                        // History has its own request and never delays live rows.
                        state.closedSessions = last.closedSessions
                        state.closedRanHereAt = last.closedRanHereAt
                        state.closedNextBefore = last.closedNextBefore
                        state.closedTotal = last.closedTotal
                        if state.error != nil, state.sessions.isEmpty {
                            state.sessions = last.sessions.filter { !$0.closed }
                            state.info = state.info ?? last.info
                            if statusFeed?.connected.contains(url) == true {
                                state.error = nil
                                state.needsInputSessionIds = last.needsInputSessionIds
                            }
                        }
                    }
                    statusReconciliation.apply(to: &state, after: revision)
                    if state.error == nil { statusReconciliation.discard(host: url, through: revision) }
                    hostSnapshots[url] = state
                    publishHostSnapshots()
                    lastRefreshed = Date()
                    if let entry = configuredHosts.first(where: { $0.url == url }), state.error == nil {
                        refreshHistory(entry: entry)
                    }
                }
                refreshing = !refreshingHosts.isEmpty
                if refreshRequestedHosts.remove(url) != nil {
                    Task { [weak self] in await self?.refresh(host: url) }
                }
            }
        }
    }

    private func refreshHistory(entry: Config.HostEntry) {
        guard historyTasks[entry.url] == nil else { return }
        let excludes = hiddenDirs.paths
        historyTasks[entry.url] = Task { [weak self] in
            let page = await Self.fetchHistory(entry: entry, excludes: excludes)
            guard !Task.isCancelled, let self else { return }
            self.historyTasks[entry.url] = nil
            guard self.configuredHosts.contains(where: { $0.url == entry.url }),
                  self.hiddenDirs.paths == excludes, let page,
                  var state = self.hostSnapshots[entry.url] else { return }
            state.closedSessions = page.sessions.map(Self.closedSession(from:))
            state.closedRanHereAt = Self.ranHereAt(of: page.sessions)
            state.closedNextBefore = page.nextBefore
            state.closedTotal = page.total
            self.hostSnapshots[entry.url] = state
            self.publishHostSnapshots()
        }
    }

    func publishHostSnapshots() {
        let ordered = configuredHosts.compactMap { entry -> HostState? in
            guard var state = hostSnapshots[entry.url] else { return nil }
            state.displayName = Config.normalizedDisplayName(entry.displayName)
            state.isLocal = isLocalURL(entry.url) || matchesLocalHostname(state.info?.hostName)
            return state
        }
        // Dedupe two URLs that reached the same machine (Tailscale IP + localhost).
        var hostsById: [String: HostState] = [:]
        var duplicates: [String: HostState] = [:]
        var uniqueHosts: [HostState] = []
        for state in ordered {
            guard let id = state.info?.hostId else {
                uniqueHosts.append(state)
                continue
            }
            if let existing = hostsById[id] {
                duplicates[state.url] = existing
            } else {
                hostsById[id] = state
                uniqueHosts.append(state)
            }
        }
        for host in uniqueHosts { closedRanHereAt[host.url, default: [:]].merge(host.closedRanHereAt) { $1 } }
        // Page 1 is fresh from this refresh; deeper pages the user already
        // scrolled to ride along so the rebuild can't shrink the list.
        placeClosedRows(&uniqueHosts)
        for i in uniqueHosts.indices {
            let url = uniqueHosts[i].url
            let deeper = moreClosedByHost[url] ?? []
            // Page 1 seeds the cursor only while no deeper page owns it —
            // rewinding on every poll would re-fetch page 2 forever. A host
            // paged to its end stays ended; later closures arrive via page 1.
            if !closedExhaustedHosts.contains(url), deeper.isEmpty {
                if let nb = uniqueHosts[i].closedNextBefore {
                    closedNextBeforeByHost[url] = nb
                } else {
                    closedNextBeforeByHost.removeValue(forKey: url)
                }
            }
        }
        duplicateHostsByURL = duplicates
        hosts = uniqueHosts
        observeNotifications()
        logListStateChanges()
    }

    /// One line per session whose list state changed since the last refresh, in
    /// `~/.config/lfg-desktop/desktop-list.log`. Eugene has seen a working session read "Ready
    /// for your next message" and a Recent row read "Working" (2026-10-16); neither
    /// reproduced on demand. With this, the next sighting can be traced against
    /// the host's journal by session id and time instead of re-deriving it.
    private var lastLoggedListState: [String: String] = [:]
    private func logListStateChanges() {
        var current: [String: String] = [:]
        var lines: [String] = []
        let stamp = ISO8601DateFormatter().string(from: Date())
        for item in items {
            guard let sid = item.session.sessionId else { continue }
            let state = "\(item.status.title) busy=\(item.session.busy) closed=\(item.session.closed) offline=\(item.hostOffline) group=\(item.s2Group.rawValue)"
            current[sid] = state
            if lastLoggedListState[sid] != state {
                let age = item.session.lastActivityAt.map { Int((Date().timeIntervalSince1970 * 1000 - $0) / 1000) } ?? -1
                lines.append("\(stamp) \(sid.prefix(8)) \(item.hostLabel) \(lastLoggedListState[sid] ?? "(new)") -> \(state) lastActivity=\(age)s")
            }
        }
        for (sid, old) in lastLoggedListState where current[sid] == nil {
            lines.append("\(stamp) \(sid.prefix(8)) \(old) -> (gone)")
        }
        lastLoggedListState = current
        guard !lines.isEmpty else { return }
        let url = Config.dir.appendingPathComponent("desktop-list.log")
        guard let data = (lines.joined(separator: "\n") + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    func moveTargets(for item: SessionItem) -> [MoveTarget] {
        guard let _ = item.session.sessionId,
              item.session.agent == "claude" else {
            return []
        }
        return hosts.compactMap { host in
            guard host.error == nil else { return nil }
            let hostId = host.info?.hostId ?? host.url
            guard hostId != item.hostId else { return nil }
            return MoveTarget(hostId: hostId, label: host.label, url: host.url)
        }
    }

    func move(item: SessionItem, to target: MoveTarget) async -> String? {
        guard let sessionId = item.session.sessionId else {
            return "Move failed: this session has no session id."
        }
        movingIds.insert(sessionId)
        defer { movingIds.remove(sessionId) }

        if let err = await MoveCoordinator.move(item: item, to: target) {
            return err
        }
        await refresh()
        return nil
    }

    /// Ends the session's live process on its host. The transcript survives, so a
    /// closed session stays resumable — this is "stop running", not "delete".
    func close(item: SessionItem) async -> String? {
        guard let sessionId = item.session.sessionId else {
            return "Close failed: this session has no session id."
        }
        closingIds.insert(sessionId)
        defer { closingIds.remove(sessionId) }

        if let err = await MoveCoordinator.close(item: item) {
            return err
        }
        await refresh()
        return nil
    }

    /// Sets the user title override on the session's own host. An empty title
    /// clears the override, and the server falls back to the first-prompt title.
    func rename(item: SessionItem, to title: String) async -> String? {
        guard item.session.sessionId != nil else {
            return "Rename failed: this session has no session id."
        }
        if let err = await MoveCoordinator.rename(item: item, to: title) {
            return err
        }
        await refresh()
        return nil
    }

    private func isLocalURL(_ url: String) -> Bool {
        Self.isLocalURL(url)
    }

    private func matchesLocalHostname(_ reported: String?) -> Bool {
        Self.matchesHostname(reported, localHostname: localHostname)
    }

    /// The same locality test `refresh` applies, for callers without a store.
    nonisolated static func isLocal(url: String, reportedHostName: String?) -> Bool {
        var local = ProcessInfo.processInfo.hostName.lowercased()
        for suffix in [".local", ".lan", ".home"] where local.hasSuffix(suffix) {
            local = String(local.dropLast(suffix.count))
        }
        return isLocalURL(url) || matchesHostname(reportedHostName, localHostname: local)
    }

    nonisolated private static func isLocalURL(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    nonisolated private static func matchesHostname(_ reported: String?, localHostname: String) -> Bool {
        guard let reported else { return false }
        var name = reported.lowercased()
        for suffix in [".local", ".lan", ".home"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        return name == localHostname
    }

    private func resolvedState(for entry: Config.HostEntry) -> HostState? {
        hosts.first { $0.url == entry.url } ?? duplicateHostsByURL[entry.url]
    }

    func applyConfiguration(_ entries: [Config.HostEntry]) {
        configuredHosts = entries
        var namesByURL: [String: String] = [:]
        for entry in entries {
            namesByURL[entry.url] = Config.normalizedDisplayName(entry.displayName)
        }
        for index in hosts.indices {
            hosts[index].displayName = namesByURL[hosts[index].url]
        }
    }

    /// `exclude` query items for the caller's hidden-dir globs, shared by the
    /// list fetch and search so the two can't drift.
    static func excludeQueryItems(_ excludes: [String]) -> [URLQueryItem] {
        excludes.map { URLQueryItem(name: "exclude", value: $0) }
    }

    static func fetchHost(entry: Config.HostEntry) async -> HostState {
        let url = entry.url
        var state = HostState(url: url, sshTarget: Config.sshTarget(for: entry),
                              remoteTransport: entry.transport,
                              displayName: Config.normalizedDisplayName(entry.displayName))
        let session = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 10
            return c
        }())
        defer { session.invalidateAndCancel() }
        do {
            guard let infoURL = URL(string: url + "/api/info"),
                  let sessURL = URL(string: url + "/api/sessions"),
                  let statesURL = URL(string: url + "/api/session-states") else {
                state.error = "bad URL"
                return state
            }
            // Fetch independent live metadata together; history is not on
            // the critical path to showing a running session.
            async let infoResult = session.data(for: DesktopAPI.request(infoURL))
            async let sessionsResult = session.data(for: DesktopAPI.request(sessURL))
            async let statesResult = try? session.data(for: DesktopAPI.request(statesURL))
            let (infoData, infoResponse) = try await infoResult
            let (sessData, sessResponse) = try await sessionsResult
            guard (infoResponse as? HTTPURLResponse)?.statusCode == 200,
                  (sessResponse as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            state.info = try JSONDecoder().decode(HostInfoResponse.self, from: infoData)
            state.isLocal = Self.isLocal(url: url, reportedHostName: state.info?.hostName)
            let parsed = try JSONDecoder().decode(SessionsResponse.self, from: sessData)
            state.sessions = parsed.sessions.sorted { ($0.lastActivityAt ?? 0) > ($1.lastActivityAt ?? 0) }
            if let (data, response) = await statesResult,
               (response as? HTTPURLResponse)?.statusCode == 200,
               let states = try? JSONDecoder().decode(SessionStatesResponse.self, from: data) {
                state.needsInputSessionIds = Set(states.needsInputSessionIds)
            }
        } catch {
            state.error = "unreachable"
        }
        return state
    }

    private static func fetchHistory(entry: Config.HostEntry, excludes: [String]) async -> ResumableResponse? {
        var components = URLComponents(string: entry.url + "/api/sessions/resumable")
        components?.queryItems = [URLQueryItem(name: "limit", value: "100")] + excludeQueryItems(excludes)
        guard let url = components?.url else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: DesktopAPI.request(url)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(ResumableResponse.self, from: data)
    }

    private static func projectName(for cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "Session" }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }

    /// A resumable row as a displayable closed session. Shared by the normal
    /// list fetch and by search so the two can't drift into different rows.
    static func closedSession(from r: ResumableAPISession) -> APISession {
        APISession(
            agent: r.agent,
            pid: -1,
            cwd: r.cwd,
            project: r.project ?? projectName(for: r.cwd),
            title: r.title,
            sessionId: r.sessionId,
            busy: false,
            lastActivityAt: r.lastActivityAt,
            tmuxName: nil,
            model: r.model,
            status: nil,
            lastUserText: r.lastUserText,
            closed: true,
            purpose: r.purpose,
            task: r.task
        )
    }

    /// One page of a host's matches. Isolated from `fetchHost` because search
    /// asks a different question and must not disturb the list's own state: a
    /// host that fails here simply contributes nothing to this query.
    static func fetchSearchPage(
        entry: Config.HostEntry,
        query: String,
        before: Double?,
        excludes: [String] = []
    ) async -> (sessions: [ResumableAPISession], nextBefore: Double?) {
        var comps = URLComponents(string: entry.url + "/api/sessions/resumable")
        var q = [
            URLQueryItem(name: "limit", value: String(searchPageSize)),
            URLQueryItem(name: "q", value: query),
        ]
        q += excludeQueryItems(excludes)
        if let before { q.append(URLQueryItem(name: "before", value: String(before))) }
        comps?.queryItems = q
        guard let url = comps?.url else { return ([], nil) }
        // Searching a large corpus costs the host a real read on the first
        // query, so this gets a longer budget than the 4s list poll.
        let session = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 20
            return c
        }())
        guard let (data, response) = try? await session.data(for: DesktopAPI.request(url)),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
              let page = try? JSONDecoder().decode(ResumableResponse.self, from: data) else {
            return ([], nil)
        }
        return (page.sessions, page.nextBefore)
    }

    static func fetchRankedSearchPage(
        entry: Config.HostEntry,
        query: String,
        cursor: String?,
        excludes: [String] = []
    ) async -> (sessions: [ResumableAPISession], nextCursor: String?, reset: Bool) {
        if let cursor, cursor.hasPrefix("legacy:") {
            let before = Double(String(cursor.dropFirst("legacy:".count)))
            let page = await fetchSearchPage(entry: entry, query: query,
                                             before: before, excludes: excludes)
            return (page.sessions, page.nextBefore.map { "legacy:\($0)" }, false)
        }
        var comps = URLComponents(string: entry.url + "/api/sessions/search")
        var queryItems = [URLQueryItem(name: "limit", value: String(searchPageSize)),
                          URLQueryItem(name: "q", value: query)]
        queryItems += excludeQueryItems(excludes)
        if let cursor { queryItems.append(URLQueryItem(name: "cursor", value: cursor)) }
        comps?.queryItems = queryItems
        guard let url = comps?.url else { return ([], nil, false) }
        let session = URLSession(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            return config
        }())
        for attempt in 0..<40 {
            guard let (data, response) = try? await session.data(for: DesktopAPI.request(url)),
                  let status = (response as? HTTPURLResponse)?.statusCode else {
                return ([], nil, false)
            }
            if status == 503 && attempt < 39 {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return ([], nil, false) }
                continue
            }
            if status == 409 && cursor != nil {
                let restarted = await fetchRankedSearchPage(entry: entry, query: query,
                                                            cursor: nil, excludes: excludes)
                return (restarted.sessions, restarted.nextCursor, true)
            }
            if status == 404 {
                let page = await fetchSearchPage(entry: entry, query: query,
                                                 before: nil, excludes: excludes)
                return (page.sessions, page.nextBefore.map { "legacy:\($0)" }, false)
            }
            guard (200..<300).contains(status),
                  let page = try? JSONDecoder().decode(RankedSearchResponse.self, from: data) else {
                return ([], nil, false)
            }
            return (page.sessions, page.nextCursor, false)
        }
        return ([], nil, false)
    }
}

// MARK: - Moving sessions between hosts

enum MoveCoordinator {
    private struct ResumeResponse: Decodable {
        let ok: Bool?
        let tmuxName: String?
        let sessionId: String?
        let error: String?
        let message: String?
        let alreadyLive: Bool?
    }

    static func move(item: SessionItem, to target: SessionStore.MoveTarget) async -> String? {
        guard let sessionId = item.session.sessionId else {
            return "Move failed: this session has no session id."
        }

        do {
            try await postClose(sourceURL: item.hostURL, sessionId: sessionId)
        } catch {
            return "Move failed at close: \(detail(for: error))"
        }

        let finalActivity = (try? await fetchResumable(baseURL: item.hostURL)
            .first { $0.sessionId == sessionId }?
            .lastActivityAt) ?? item.session.lastActivityAt

        do {
            let synced = try await waitForSync(
                targetURL: target.url,
                sessionId: sessionId,
                finalActivity: finalActivity
            )
            if !synced {
                return "Closed on \(item.hostLabel), but the transcript hasn't synced to \(target.label) yet. The session is safe — resume it there once sync catches up."
            }
        } catch {
            return "Move failed while waiting for sync: \(detail(for: error))"
        }

        do {
            try await postResume(targetURL: target.url, sessionId: sessionId)
        } catch {
            return "Move failed at resume: \(detail(for: error))"
        }
        return nil
    }

    /// Close without the move dance — no sync wait, no resume on a target host.
    static func close(item: SessionItem) async -> String? {
        guard let sessionId = item.session.sessionId else {
            return "Close failed: this session has no session id."
        }
        do {
            try await postClose(sourceURL: item.hostURL, sessionId: sessionId)
        } catch {
            return "Close failed: \(detail(for: error))"
        }
        return nil
    }

    /// The title override is stored per host (`~/.lfg/session-titles.json`), so it
    /// PUTs to the host the session actually lives on — not whichever host the
    /// list was last refreshed from.
    static func rename(item: SessionItem, to title: String) async -> String? {
        guard let sessionId = item.session.sessionId else {
            return "Rename failed: this session has no session id."
        }
        do {
            var req = try request(
                baseURL: item.hostURL,
                path: "/api/sessions/\(sessionId)/title",
                method: "PUT"
            )
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["title": title])
            let (data, response) = try await sharedSession.data(for: req)
            try validateHTTP(response, data: data)
        } catch {
            return "Rename failed: \(detail(for: error))"
        }
        return nil
    }

    private static func postClose(sourceURL: String, sessionId: String) async throws {
        let (data, response) = try await sharedSession.data(for: try request(
            baseURL: sourceURL,
            path: "/api/sessions/\(sessionId)/close",
            method: "POST"
        ))
        try validateHTTP(response, data: data)
    }

    private static func waitForSync(
        targetURL: String,
        sessionId: String,
        finalActivity: Double?
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(90)
        while true {
            if let sessions = try? await fetchResumable(baseURL: targetURL),
               let found = sessions.first(where: { $0.sessionId == sessionId }) {
                if let finalActivity {
                    if let targetActivity = found.lastActivityAt,
                       targetActivity >= finalActivity - 1.0 {
                        return true
                    }
                } else {
                    return true
                }
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            let sleepSeconds = min(3.0, remaining)
            try await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
        }
    }

    private static func postResume(targetURL: String, sessionId: String) async throws {
        var req = try request(baseURL: targetURL, path: "/api/sessions/resume", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["sessionId": sessionId])
        let (data, response) = try await sharedSession.data(for: req)
        try validateHTTP(response, data: data)
        let decoded = try? JSONDecoder().decode(ResumeResponse.self, from: data)
        if decoded?.ok == false {
            throw MoveError.server(decoded?.error ?? decoded?.message ?? "resume endpoint returned ok=false")
        }
        if let error = decoded?.error, !error.isEmpty {
            throw MoveError.server(error)
        }
        if decoded == nil,
           let text = try? JSONDecoder().decode(String.self, from: data),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw MoveError.server(text)
        }
        _ = decoded?.tmuxName
        _ = decoded?.sessionId
        _ = decoded?.alreadyLive
    }

    private static func fetchResumable(baseURL: String) async throws -> [ResumableAPISession] {
        let (data, response) = try await sharedSession.data(for: try request(
            baseURL: baseURL,
            path: "/api/sessions/resumable?limit=100",
            method: "GET"
        ))
        try validateHTTP(response, data: data)
        return try JSONDecoder().decode(ResumableResponse.self, from: data).sessions
    }

    private static let sharedSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }()

    private static func request(baseURL: String, path: String, method: String) throws -> URLRequest {
        let trimmed = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed + path) else {
            throw MoveError.server("bad URL: \(baseURL)")
        }
        return DesktopAPI.request(url, method: method)
    }

    private static func validateHTTP(_ response: URLResponse, data: Data = Data()) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw MoveError.server(body.isEmpty ? "HTTP \(http.statusCode)" : "HTTP \(http.statusCode): \(body)")
        }
    }

    private static func detail(for error: Error) -> String {
        if let moveError = error as? MoveError {
            return moveError.message
        }
        return error.localizedDescription
    }

    private enum MoveError: Error {
        case server(String)

        var message: String {
            switch self {
            case .server(let message): return message
            }
        }
    }
}

// MARK: - Headless move-flow test hook

enum MoveTestCLI {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.count > 1 else { return }
        if args[1] == "--rename-test" { runRenameTest(args) }
        if args[1] == "--switch-tool-test" { runHandoffTest(args) }
        guard args[1] == "--move-test" else { return }
        guard args.count == 5 else {
            writeResult(ok: false, error: "usage: lfg --move-test <sessionId> <sourceURL> <targetURL>")
            Darwin.exit(1)
        }

        let sessionId = args[2]
        let sourceURL = args[3]
        let targetURL = args[4]

        Task.detached {
            let ok = await run(sessionId: sessionId, sourceURL: sourceURL, targetURL: targetURL)
            Darwin.exit(ok ? 0 : 1)
        }
        dispatchMain()
    }

    /// Exercise the real desktop transport without opening or focusing iTerm.
    private static func runHandoffTest(_ args: [String]) -> Never {
        guard args.count == 5 else {
            writeResult(ok: false, error: "usage: lfg --switch-tool-test <sessionId> <hostURL> <agent>")
            Darwin.exit(1)
        }
        Task.detached {
            do {
                let host = HostState(url: args[3], sshTarget: nil, isLocal: true)
                let sourceSession = await fetchSourceSession(sessionId: args[2], sourceURL: args[3]) ?? fallbackSession(sessionId: args[2])
                let source = SessionItem(session: sourceSession,
                    hostURL: args[3], hostId: "source", hostLabel: "Source",
                    hostIsLocal: true, hostSSHTarget: nil)
                let created = try await DesktopSessionCreator.switchTool(item: source, host: host, agent: args[4])
                let data = try JSONSerialization.data(withJSONObject: [
                    "ok": true, "sessionId": created.session.sessionId ?? "",
                    "tmuxName": created.session.tmuxName ?? "", "agent": created.session.agent,
                    "cwd": created.session.cwd ?? "", "canOpen": created.canOpen,
                ])
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                Darwin.exit(0)
            } catch {
                writeResult(ok: false, error: error.localizedDescription)
                Darwin.exit(1)
            }
        }
        dispatchMain()
    }

    /// Exercises the same `MoveCoordinator.rename` the context menu calls, against a
    /// live host — the GUI gesture can't be driven while the login session is locked,
    /// and this keeps the network seam verifiable either way.
    private static func runRenameTest(_ args: [String]) -> Never {
        guard args.count == 5 else {
            writeResult(ok: false, error: "usage: lfg --rename-test <sessionId> <hostURL> <title>")
            Darwin.exit(1)
        }
        let sessionId = args[2]
        let hostURL = args[3]
        let title = args[4]

        Task.detached {
            let session = await fetchSourceSession(sessionId: sessionId, sourceURL: hostURL)
            let item = SessionItem(
                session: session ?? fallbackSession(sessionId: sessionId),
                hostURL: hostURL,
                hostId: "source",
                hostLabel: hostLabel(for: hostURL),
                hostIsLocal: false,
                hostSSHTarget: nil
            )
            if let error = await MoveCoordinator.rename(item: item, to: title) {
                writeResult(ok: false, error: error)
                Darwin.exit(1)
            }
            writeResult(ok: true, error: nil)
            Darwin.exit(0)
        }
        dispatchMain()
    }

    private static func run(sessionId: String, sourceURL: String, targetURL: String) async -> Bool {
        let sourceSession = await fetchSourceSession(sessionId: sessionId, sourceURL: sourceURL)
        let item = SessionItem(
            session: sourceSession ?? fallbackSession(sessionId: sessionId),
            hostURL: sourceURL,
            hostId: "source",
            hostLabel: hostLabel(for: sourceURL),
            hostIsLocal: false,
            hostSSHTarget: nil
        )
        let target = SessionStore.MoveTarget(
            hostId: await fetchHostId(targetURL) ?? "target",
            label: hostLabel(for: targetURL),
            url: targetURL
        )

        if let error = await MoveCoordinator.move(item: item, to: target) {
            writeResult(ok: false, error: error)
            return false
        }
        writeResult(ok: true, error: nil)
        return true
    }

    private static func fetchSourceSession(sessionId: String, sourceURL: String) async -> APISession? {
        guard let url = URL(string: sourceURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/sessions") else {
            return nil
        }
        do {
            let (data, response) = try await session.data(for: DesktopAPI.request(url))
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return nil
            }
            let parsed = try JSONDecoder().decode(SessionsResponse.self, from: data)
            return parsed.sessions.first { $0.sessionId == sessionId }
        } catch {
            return nil
        }
    }

    private static func fetchHostId(_ baseURL: String) async -> String? {
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/info"),
              let (data, response) = try? await session.data(for: DesktopAPI.request(url)),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let info = try? JSONDecoder().decode(HostInfoResponse.self, from: data) else {
            return nil
        }
        return info.hostId
    }

    private static func fallbackSession(sessionId: String) -> APISession {
        APISession(
            agent: "claude",
            pid: -1,
            cwd: nil,
            project: "Session",
            title: sessionId,
            sessionId: sessionId,
            busy: false,
            lastActivityAt: nil,
            tmuxName: nil,
            model: nil,
            status: nil,
            lastUserText: nil
        )
    }

    private static func hostLabel(for url: String) -> String {
        URL(string: url)?.host ?? url
    }

    private static func writeResult(ok: Bool, error: String?) {
        if ok {
            print("{\"ok\":true}")
        } else {
            print("{\"ok\":false,\"error\":\"\(jsonEscaped(error ?? ""))\"}")
        }
        fflush(stdout)
    }

    private static func jsonEscaped(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result += String(scalar)
                }
            }
        }
        return result
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }()
}

// MARK: - Headless desktop-feature tests

/// Deterministic coverage for host-config compatibility and connection-status
/// presentation. Kept in the production source because this app intentionally
/// has no Xcode project or separate test target.
enum DesktopFeatureTestCLI {
    @MainActor
    static func runIfRequested() {
        guard CommandLine.arguments.dropFirst().first == "--desktop-feature-test" else { return }
        do {
            try run()
            print("{\"ok\":true,\"tests\":\(assertionCount)}")
            fflush(stdout)
            Darwin.exit(0)
        } catch {
            print("{\"ok\":false,\"error\":\"\(error.localizedDescription)\"}")
            fflush(stdout)
            Darwin.exit(1)
        }
    }

    @MainActor
    private static func run() throws {
        assertionCount += try DesktopSessionSyncTests.run()
        assertionCount += try DesktopNotificationTests.run()
        let taskHost = HostState(url: "https://tasks.example", sshTarget: "tasks-host",
            remoteTransport: .ssh, displayName: "Tasks Host", isLocal: false)
        let oldTaskSession = ResumableAPISession(sessionId: "old-run", cwd: "/tmp/task",
            project: "task", title: "Earlier scheduled session", lastActivityAt: 1,
            lastUserText: nil, agent: "codex", model: "chosen-model")
        let wrongTaskSession = ResumableAPISession(sessionId: "other-run", cwd: "/tmp/other",
            project: "other", title: "Mentions old-run", lastActivityAt: 2, lastUserText: nil)
        let historical = ScheduledTaskSessionLookup.item(sessionID: "old-run", host: taskHost,
            archived: [wrongTaskSession, oldTaskSession])
        try expect(historical?.session.sessionId == "old-run", "task history selects the exact session, not a text match")
        try expect(historical?.opensByResume == true, "historical runs outside the loaded list can resume in iTerm")
        try expect(historical?.session.agent == "codex" && historical?.session.cwd == "/tmp/task",
                   "historical session lookup preserves its agent and working directory")
        try expect(historical?.hostSSHTarget == "tasks-host" && historical?.hostLabel == "Tasks Host",
                   "historical session lookup retains the owning host")
        try expect(ScheduledTaskSessionLookup.item(sessionID: "missing", host: taskHost,
            archived: [wrongTaskSession]) == nil, "missing task sessions never open an unrelated conversation")

        try expect(Config.preferredHost.url == "https://lfg-pro.eugenechantk.me",
                   "preferred desktop host uses the Pro Cloudflare tunnel")
        try expect(Config.preferredHost.displayName == "Pro",
                   "preferred desktop host has the Pro display name")
        try expect(Config.preferredHost.ssh == "pro" && Config.preferredHost.transport == .moshBridged,
                   "preferred desktop host uses the Cloudflare SSH alias with bridged mosh")
        try expect(Config.entryForNewHost(url: Config.preferredHost.url, ssh: nil).displayName == "Pro",
                   "adding the preferred URL persists its Pro name")
        try expect(Config.entryForNewHost(url: Config.preferredHost.url, ssh: nil).ssh == "pro",
                   "adding the preferred URL persists its Pro SSH alias")
        try expect(Config.entryForNewHost(url: Config.preferredHost.url, ssh: nil).transport == .moshBridged,
                   "adding the preferred URL uses bridged mosh, never raw mosh UDP")
        try expect(Config.bundledHosts == [
            Config.HostEntry(
                url: "https://lfg-pro.eugenechantk.me", ssh: "pro",
                displayName: "Pro", transport: .moshBridged),
            Config.HostEntry(
                url: "https://lfg-air.eugenechantk.me", ssh: "air",
                displayName: "Air", transport: .moshBridged),
        ], "fresh desktop installs bundle the Pro and Air Cloudflare hosts")
        try expect(
            Config.entryForNewHost(url: "https://lfg-air.eugenechantk.me", ssh: nil)
                == Config.bundledHosts[1],
            "adding the Air URL persists its name, SSH alias, and bridged-mosh transport"
        )

        // hosts.json written before mosh-bridged existed says "ssh" for the
        // bundled Cloudflare hosts — the old default, not a user choice.
        let preBridgeData = Data(#"{"hosts":[{"url":"https://lfg-pro.eugenechantk.me","ssh":"pro","transport":"ssh"},{"url":"http://studio:8766","ssh":"me@studio","transport":"ssh"},{"url":"https://lfg-air.eugenechantk.me","ssh":"air","transport":"mosh-bridged"}]}"#.utf8)
        let preBridge = try require(Config.decodeHosts(preBridgeData), "pre-bridge config decodes")
        try expect(preBridge[0].transport == .moshBridged,
                   "a bundled Cloudflare host still marked ssh on disk reads as bridged mosh")
        try expect(preBridge[1].transport == .ssh,
                   "an explicit ssh transport on any other host is respected")
        try expect(preBridge[2].transport == .moshBridged, "\"mosh-bridged\" decodes")
        let bridgedEncoded = try Config.encodeHosts([Config.bundledHosts[0]])
        let bridgedRoundTrip = try require(Config.decodeHosts(bridgedEncoded)?.first, "bridged host round-trips")
        try expect(bridgedRoundTrip.transport == .moshBridged, "bridged transport survives encode/decode")
        let bridgedJSON = String(decoding: bridgedEncoded, as: UTF8.self)
        try expect(bridgedJSON.contains("\"transport\":\"mosh-bridged\""),
                   "bridged transport is written with its stable on-disk name")
        try expect(Config.entryForNewHost(url: "http://air:8766", ssh: nil).displayName == nil,
                   "adding another URL preserves the existing unnamed behavior")

        let credential = DesktopCloudflareCredential(clientID: "desktop-id", clientSecret: "desktop-secret")
        var authorized = URLRequest(url: URL(string: "https://lfg.example.com/api/info")!)
        DesktopAPI.authorize(&authorized, credential: credential)
        try expect(authorized.value(forHTTPHeaderField: "CF-Access-Client-Id") == "desktop-id",
                   "desktop Access request carries the client ID")
        try expect(authorized.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "desktop-secret",
                   "desktop Access request carries the client secret")
        try expect(DesktopCredentialStore.origin(for: "https://LFG.Example.com/api/info?x=1") == "https://lfg.example.com",
                   "desktop credentials are keyed by canonical HTTPS origin")
        try expect(DesktopCredentialStore.origin(for: "http://lfg.example.com") == nil,
                   "desktop never associates an Access token with plain HTTP")
        let fallbackHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfg-desktop-fallback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: fallbackHome) }
        let fallbackDirectory = fallbackHome.appendingPathComponent(".cloudflared", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackDirectory, withIntermediateDirectories: true)
        try Data(#"{"hostURL":"https://lfg.example.com","clientID":"fallback-id","clientSecret":"fallback-secret"}"#.utf8)
            .write(to: fallbackDirectory.appendingPathComponent("lfg-access-service-token.private.json"))
        try expect(
            DesktopCredentialStore.privateFallback(
                for: "https://lfg.example.com/api/info",
                homeDirectory: fallbackHome
            ) == DesktopCloudflareCredential(clientID: "fallback-id", clientSecret: "fallback-secret"),
            "headless Macs can read an exact-origin private credential fallback"
        )
        try expect(
            DesktopCredentialStore.privateFallback(
                for: "https://other.example.com/api/info",
                homeDirectory: fallbackHome
            ) == nil,
            "private fallback credentials never cross origins"
        )
        try Data(#"{"hostURL":"https://lfg-pro.example.com","hostURLs":["https://lfg-pro.example.com","https://lfg-air.example.com"],"clientID":"multi-id","clientSecret":"multi-secret"}"#.utf8)
            .write(to: fallbackDirectory.appendingPathComponent("lfg-access-service-token.private.json"))
        let multiCredential = DesktopCloudflareCredential(
            clientID: "multi-id", clientSecret: "multi-secret")
        try expect(
            DesktopCredentialStore.privateFallback(
                for: "https://lfg-pro.example.com/api/info", homeDirectory: fallbackHome
            ) == multiCredential,
            "multi-origin fallback authorizes the declared Pro origin"
        )
        try expect(
            DesktopCredentialStore.privateFallback(
                for: "https://lfg-air.example.com/api/info", homeDirectory: fallbackHome
            ) == multiCredential,
            "multi-origin fallback authorizes the declared Air origin"
        )
        try expect(
            DesktopCredentialStore.privateFallback(
                for: "https://undeclared.example.com/api/info", homeDirectory: fallbackHome
            ) == nil,
            "multi-origin fallback remains restricted to its declared origins"
        )

        let seedDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfg-desktop-seed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: seedDirectory) }
        try expect(Config.loadOrSeedHosts(in: seedDirectory) == Config.bundledHosts,
                   "a missing desktop host file is seeded with both bundled hosts")
        try expect(Config.loadHosts(from: seedDirectory) == Config.bundledHosts,
                   "the bundled desktop hosts are persisted for later launches")
        let customHosts = [Config.HostEntry(url: "http://custom:8766", displayName: "Custom")]
        try Config.saveHosts(customHosts, to: seedDirectory)
        try expect(Config.loadOrSeedHosts(in: seedDirectory) == customHosts,
                   "an existing non-empty desktop host file is preserved")

        let legacyData = Data(#"{"hosts":["http://localhost:8766",{"url":"http://studio:8766","ssh":"me@studio"}]}"#.utf8)
        let legacy = try require(Config.decodeHosts(legacyData), "legacy config decodes")
        try expect(legacy.count == 2, "legacy string and object entries load")
        try expect(legacy[0].displayName == nil, "legacy string has no display name")
        try expect(legacy[1].ssh == "me@studio", "legacy object keeps SSH target")
        try expect(legacy.allSatisfy { $0.transport == .automatic },
                   "legacy entries retain automatic Mosh-or-SSH transport")
        let isolatedDirectory = Config.directory(
            environment: ["LFG_DESKTOP_CONFIG_DIR": "/tmp/lfg-desktop-ui-audit"],
            homeDirectory: URL(fileURLWithPath: "/Users/example")
        )
        try expect(isolatedDirectory.path == "/tmp/lfg-desktop-ui-audit",
                   "UI audit can isolate config from the user's home directory")

        let named = Config.HostEntry(
            url: "http://studio:8766",
            ssh: "me@studio",
            displayName: "  Creative Studio  "
        )
        let encoded = try Config.encodeHosts([named])
        let roundTripped = try require(Config.decodeHosts(encoded)?.first, "named config round-trips")
        try expect(roundTripped.displayName == "Creative Studio", "display name is normalized on persistence")
        try expect(roundTripped.ssh == "me@studio", "named config keeps SSH target")
        try expect(roundTripped.displayLabel(reportedHostName: "Mac-Studio.local") == "Creative Studio",
                   "display name wins over reported hostname")

        // Remote attach prefers mosh, and must wrap the remote command in an
        // explicit `sh -c`: mosh execs its `--` argv with no shell and sshd's
        // PATH has no Homebrew, so a bare `tmux` is not found.
        let moshAttach = Opener.remoteAttachCommand(
            sshTarget: "me@studio",
            tmuxName: "lfg-abc123",
            moshPath: "/opt/homebrew/bin/mosh"
        )
        try expect(moshAttach.hasPrefix("'/opt/homebrew/bin/mosh' "), "remote attach runs mosh when installed")
        try expect(moshAttach.contains("'--server=PATH=/opt/homebrew/bin:/usr/local/bin:$PATH exec mosh-server'"),
                   "mosh-server is resolved through the remote login shell's PATH")
        try expect(moshAttach.contains("'--ssh=ssh -o ConnectTimeout=5'"), "mosh keeps the fail-fast connect timeout")
        try expect(moshAttach.contains(" 'me@studio' -- /bin/sh -c "), "mosh wraps the remote command in a shell")
        try expect(moshAttach.contains("attach-session -t '\\''lfg-abc123'\\''"), "mosh attaches the requested tmux session")

        let sshAttach = Opener.remoteAttachCommand(
            sshTarget: "me@studio",
            tmuxName: "lfg-abc123",
            moshPath: nil
        )
        try expect(sshAttach.hasPrefix("ssh -t -o ConnectTimeout=5 'me@studio' "),
                   "remote attach falls back to ssh when mosh is missing")
        try expect(sshAttach.contains("attach-session -t '\\''lfg-abc123'\\''"), "ssh fallback attaches the same session")
        try expect(!sshAttach.contains("mosh"), "ssh fallback doesn't reference mosh")

        let cloudflareItem = SessionItem(
            session: APISession(
                agent: "claude", pid: 99, cwd: "/tmp/project", project: "project",
                title: "Cloudflare", sessionId: "cf-session", busy: true,
                lastActivityAt: 1, tmuxName: "lfg-cloudflare", model: "opus",
                status: nil, lastUserText: nil
            ),
            hostURL: Config.preferredHost.url,
            hostId: "pro",
            hostLabel: "Pro",
            hostIsLocal: false,
            hostSSHTarget: "pro",
            hostRemoteTransport: .ssh
        )
        try expect(Opener.transportPath(for: cloudflareItem, availableMoshPath: "/opt/homebrew/bin/mosh",
                                        availableMoshBridgedPath: "/Users/me/.local/bin/mosh-bridged") == nil,
                   "rows that force SSH stay SSH even when mosh and mosh-bridged are installed")

        // Bridged mosh: the wrapper takes mosh's flags, so the attach command is
        // the mosh one with a different binary; without the wrapper, plain ssh.
        let bridgedItem = SessionItem(
            session: cloudflareItem.session, hostURL: cloudflareItem.hostURL, hostId: "pro",
            hostLabel: "Pro", hostIsLocal: false, hostSSHTarget: "pro", hostRemoteTransport: .moshBridged)
        try expect(Opener.transportPath(for: bridgedItem, availableMoshPath: "/opt/homebrew/bin/mosh",
                                        availableMoshBridgedPath: "/Users/me/.local/bin/mosh-bridged")
                    == "/Users/me/.local/bin/mosh-bridged",
                   "bridged rows run mosh-bridged, not raw mosh")
        try expect(Opener.transportPath(for: bridgedItem, availableMoshPath: "/opt/homebrew/bin/mosh",
                                        availableMoshBridgedPath: nil) == nil,
                   "bridged rows fall back to ssh when the wrapper is missing — never raw mosh UDP")
        try expect(Opener.remoteTransportLabel(for: bridgedItem, availableMoshPath: nil,
                                               availableMoshBridgedPath: "/Users/me/.local/bin/mosh-bridged") == "mosh",
                   "bridged rows badge as mosh")
        try expect(Opener.remoteTransportLabel(for: bridgedItem, availableMoshPath: "/opt/homebrew/bin/mosh",
                                               availableMoshBridgedPath: nil) == "ssh",
                   "bridged rows badge as ssh when the wrapper is missing")
        let bridgedAttach = Opener.remoteAttachCommand(
            sshTarget: "pro", tmuxName: "lfg-abc123", moshPath: "/Users/me/.local/bin/mosh-bridged")
        try expect(bridgedAttach.hasPrefix("'/Users/me/.local/bin/mosh-bridged' '--server=PATH=/opt/homebrew/bin:/usr/local/bin:$PATH exec mosh-server' '--ssh=ssh -o ConnectTimeout=5' 'pro' -- /bin/sh -c "),
                   "bridged attach is the mosh attach with the wrapper as the binary")
        try expect(bridgedAttach.contains("attach-session -t '\\''lfg-abc123'\\''"), "bridged attach targets the tmux session")
        try expect(HostsSettingsView.transportDetail(.moshBridged) == "mosh (bridged over ssh)"
                    && HostsSettingsView.transportDetail(.ssh) == "ssh only"
                    && HostsSettingsView.transportDetail(.automatic) == "mosh/ssh",
                   "host settings describe all three transports")

        // Every attach hands the window size back to the client first. The pump's
        // `resize-window` latches `window-size manual` on the far side, and a
        // manual window ignores the attaching terminal forever — that is the
        // "text doesn't wrap in the mosh window" bug. See `attachCommand`.
        let localAttach = Opener.attachCommand(tmuxCommand: "'/opt/homebrew/bin/tmux'", tmuxName: "lfg-abc123")
        try expect(localAttach.contains("set-option -w -t 'lfg-abc123' window-size latest"),
                   "attach releases the window back to the client's size")
        try expect(localAttach.hasSuffix("';' attach-session -t 'lfg-abc123'"),
                   "the tmux command separator is a single-quoted argument, so sh hands tmux a literal `;`")
        try expect(localAttach.range(of: "window-size latest")!.upperBound
                    < localAttach.range(of: "attach-session")!.lowerBound,
                   "the option flip precedes the attach, so the attach is what resizes the window")
        for remote in [moshAttach, sshAttach] {
            try expect(remote.contains("set-option -w -t '\\''lfg-abc123'\\'' window-size latest"),
                       "remote attach releases the window too — this is where the bug shows up")
        }

        // A command that dies instantly used to take the window — and the
        // reason — with it: iTerm closes the session on exit, `create window`
        // returns missing value, and the only thing the user saw was "Can't get
        // bounds of missing value" (2026-09-16, an unreachable Air). Every
        // window command is wrapped so a failure holds the window open.
        let held = Opener.holdOnFailure(localAttach)
        try expect(held.contains("\n\(localAttach)\ns=$?\n"),
                   "the original command runs unchanged and its exit status is captured")
        try expect(held.contains("if [ $s -ne 0 ]") && held.contains("read _ </dev/tty"),
                   "a non-zero exit prints the status and waits for Return; a clean detach still closes")
        try expect(held.range(of: "stty sane </dev/tty")!.upperBound < held.range(of: "read _")!.lowerBound,
                   "the tty is reset before the wait — a crashed mosh-client leaves it raw with VMIN=0, where read returns EOF")

        // Executed, not string-matched: the window script is run by a real sh
        // with a fake mosh-bridged / ssh that record their argv, and the remote
        // command is replayed against a fake tmux. The string-level version of
        // this test passed for 11 days while iTerm cut every remote attach down
        // to `sh -c 'PATH=…'` (2026-09-27).
        let rig = FileManager.default.temporaryDirectory.appendingPathComponent("lfg-attach-rig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rig, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rig) }
        let argvFile = rig.appendingPathComponent("argv").path
        let recorder = "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\0' \"$a\"; done > '\(argvFile)'\n"
        for name in ["fake-mosh", "ssh", "tmux"] {
            let path = rig.appendingPathComponent(name).path
            try recorder.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
        func run(_ args: [String], path: String) throws -> [String] {
            try? FileManager.default.removeItem(atPath: argvFile)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = args
            p.environment = ["PATH": path, "HOME": NSHomeDirectory()]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            let data = FileManager.default.contents(atPath: argvFile) ?? Data()
            return String(decoding: data, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false)
                .dropLast().map(String.init)
        }
        let remoteAttach = "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH exec tmux set-option -w -t 'lfg-abc123' "
            + "window-size latest ';' attach-session -t 'lfg-abc123'"
        let rigMosh = Opener.remoteAttachCommand(sshTarget: "air", tmuxName: "lfg-abc123",
                                                 moshPath: rig.appendingPathComponent("fake-mosh").path)
        let launch = try Opener.windowLaunch(rigMosh, directory: rig)
        let scriptPath = String(launch.dropFirst("/bin/sh '".count).dropLast())
        let moshArgv = try run([scriptPath], path: "/usr/bin:/bin")
        try expect(moshArgv.last == remoteAttach,
                   "mosh-bridged receives the remote command whole, with $PATH left for the far side (got \(moshArgv.last ?? "nothing"))")
        try expect(moshArgv.suffix(4).elementsEqual(["--", "/bin/sh", "-c", remoteAttach]),
                   "the remote command rides after `-- /bin/sh -c`")
        try expect(!FileManager.default.fileExists(atPath: scriptPath), "the window script deletes itself")
        let childPATH = try run(["-c", Opener.holdOnFailure("\(rig.path)/fake-mosh \"$PATH\"")], path: "/usr/bin:/bin")
        try expect(childPATH.first == Opener.agentPATH,
                   "whatever iTerm's PATH, the window's command (and the tmux session it creates) gets the agent PATH")
        // Bare, not through the window script: its `export PATH` would find the
        // real ssh ahead of the fake. The script itself is covered above.
        let sshArgv = try run(["-c", Opener.remoteAttachCommand(
            sshTarget: "air", tmuxName: "lfg-abc123", moshPath: nil)], path: "\(rig.path):/usr/bin:/bin")
        try expect(sshArgv == ["-t", "-o", "ConnectTimeout=5", "air", remoteAttach],
                   "ssh receives the remote command as one argument")
        let tmuxArgv = try run(["-c", remoteAttach.replacingOccurrences(
            of: "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH exec tmux", with: "exec tmux")], path: rig.path)
        try expect(tmuxArgv == ["set-option", "-w", "-t", "lfg-abc123", "window-size", "latest", ";",
                                "attach-session", "-t", "lfg-abc123"],
                   "the far side's tmux gets both commands, split by a literal `;`")

        // Resume is a lifecycle state, not a fallback for a missing tmux name.
        // A live non-tmux Codex process cannot be attached, but starting a
        // second `codex resume` would duplicate a session the server says is
        // already running.
        let liveCodexWithoutTmux = SessionItem(
            session: APISession(
                agent: "codex", pid: 73, cwd: "/tmp/project", project: "project",
                title: "Live Codex", sessionId: "codex-live", busy: true,
                lastActivityAt: 1, tmuxName: nil, model: "gpt-5.6",
                status: nil, lastUserText: nil),
            hostURL: "http://localhost:8766", hostId: "host", hostLabel: "This Mac",
            hostIsLocal: true, hostSSHTarget: nil)
        try expect(!liveCodexWithoutTmux.opensByResume,
                   "a live session without tmux is not mislabeled resume")
        try expect(!liveCodexWithoutTmux.canOpen,
                   "a live session without an attach target cannot double-spawn via open")
        try expect(Opener.open(liveCodexWithoutTmux)?.contains("already running outside tmux") == true,
                   "open routing rejects a live non-tmux session before any resume command")

        let codexRowData = Data(#"{"sessionId":"codex-closed","cwd":"/tmp/project","project":"project","title":"Closed Codex","lastActivityAt":1,"lastUserText":null,"agent":"codex"}"#.utf8)
        let codexResumable = try JSONDecoder().decode(ResumableAPISession.self, from: codexRowData)
        let closedCodexSession = SessionStore.closedSession(from: codexResumable)
        let closedCodex = SessionItem(
            session: closedCodexSession,
            hostURL: "http://localhost:8766", hostId: "host", hostLabel: "This Mac",
            hostIsLocal: true, hostSSHTarget: nil)
        try expect(closedCodexSession.agent == "codex",
                   "a resumable Codex row keeps its agent identity")
        try expect(closedCodex.opensByResume && closedCodex.canOpen,
                   "a closed Codex session is openable by resume")

        let taskRowData = Data(#"{"sessionId":"task-run","title":"Task run","task":{"id":"task-1","name":"Daily check"}}"#.utf8)
        let taskResumable = try JSONDecoder().decode(ResumableAPISession.self, from: taskRowData)
        let taskSession = SessionStore.closedSession(from: taskResumable)
        try expect(taskSession.task?.hostedTaskID(hostID: "http://air.test") == "http://air.test:task-1",
                   "a closed or search row retains the task destination on its owning host")
        try expect(closedCodexSession.task?.hostedTaskID(hostID: "http://air.test") == nil,
                   "ordinary session rows have no task destination")

        let legacyRowData = Data(#"{"sessionId":"legacy-claude","cwd":"/tmp/project","project":"project","title":"Legacy Claude","lastActivityAt":1,"lastUserText":null}"#.utf8)
        let legacyResumable = try JSONDecoder().decode(ResumableAPISession.self, from: legacyRowData)
        try expect(legacyResumable.agent == "claude",
                   "an older resumable response without agent remains Claude-compatible")

        let codexResume = Opener.resumeAgentCommand(agent: "codex", sessionId: "codex-closed")
        try expect(codexResume?.contains("codex") == true &&
                   codexResume?.contains("--sandbox danger-full-access") == true &&
                   codexResume?.contains("--ask-for-approval never") == true &&
                   codexResume?.contains("--dangerously-bypass-hook-trust") == true &&
                   codexResume?.hasSuffix(" resume 'codex-closed'") == true,
                   "Codex resume uses the native subcommand with bypass permissions")
        let claudeResume = Opener.resumeAgentCommand(agent: "claude", sessionId: "claude-closed")
        try expect(claudeResume?.contains("claude") == true &&
                   claudeResume?.contains("--dangerously-skip-permissions") == true &&
                   claudeResume?.hasSuffix(" --resume 'claude-closed'") == true,
                   "Claude resume keeps the native flag with bypass permissions")

        // Binary resolution. The Finder-launched app's login shell finds none
        // of the tools, so the known install dirs are what actually answer.
        let installed: Set<String> = ["/Users/me/.bun/bin/codex", "/opt/homebrew/bin/claude", "/opt/homebrew/bin/codex"]
        let known = ["/opt/homebrew/bin", "/usr/local/bin", "/Users/me/.local/bin", "/Users/me/.bun/bin"]
        try expect(Opener.pickExecutable("codex", preferredDirs: [], shellAnswer: nil, knownDirs: known,
                                         isExecutable: { $0 == "/Users/me/.bun/bin/codex" })
                    == "/Users/me/.bun/bin/codex",
                   "a codex only in ~/.bun/bin is found when the login shell can't see it (the 2026-09-27 resume failure)")
        try expect(Opener.pickExecutable("codex", preferredDirs: ["/Users/me/.bun/bin"],
                                         shellAnswer: "/opt/homebrew/bin/codex", knownDirs: known,
                                         isExecutable: installed.contains)
                    == "/Users/me/.bun/bin/codex",
                   "the preferred bun codex beats a stray Homebrew copy the shell finds — no version skew")
        try expect(Opener.pickExecutable("claude", preferredDirs: [], shellAnswer: nil, knownDirs: known,
                                         isExecutable: installed.contains) == "/opt/homebrew/bin/claude",
                   "claude resolves from Homebrew without the login shell")
        try expect(Opener.pickExecutable("claude", preferredDirs: [], shellAnswer: "claude: aliased to foo",
                                         knownDirs: [], isExecutable: { _ in true }) == nil,
                   "a non-path shell answer (alias/function) is never used as the binary")
        try expect(Opener.pickExecutable("mosh", preferredDirs: [], shellAnswer: nil, knownDirs: known,
                                         isExecutable: installed.contains) == nil,
                   "a tool installed nowhere resolves to nil, not a path that doesn't exist")

        // A "closed" row may be live elsewhere: the Pro lists an Air session as
        // closed whenever the synced lease is late (2026-09-27, 01a0e2ae).
        let proEntry = Config.HostEntry(url: "http://localhost:8766", displayName: "Pro")
        let airEntry = Config.HostEntry(url: "https://lfg-air.example", ssh: "air", displayName: "Air", transport: .ssh)
        let proInfo = HostInfoResponse(hostId: "pro-id", hostName: "not-this-mac")
        // Not a real hostname: the suite also runs ON the Air, where that name is local.
        let airInfo = HostInfoResponse(hostId: "air-id", hostName: "test-remote-host")
        func liveRow(_ id: String, tmux: String?) -> APISession {
            APISession(agent: "codex", pid: 1, cwd: "/tmp", project: "p", title: "t", sessionId: id, busy: false,
                       lastActivityAt: 1, tmuxName: tmux, model: nil, status: nil, lastUserText: nil)
        }
        let now = Date(timeIntervalSince1970: 2_000_000)
        let freshAirLease = Opener.SyncedLease(hostId: "air-id", heartbeatAt: now.addingTimeInterval(-120), ended: false)
        let airDown = [Opener.HostSnapshot(entry: proEntry, info: proInfo, sessions: []),
                       Opener.HostSnapshot(entry: airEntry, info: nil, sessions: nil)]

        let liveOnAir = Opener.resumeCheck(
            sessionId: "s1",
            snapshots: [Opener.HostSnapshot(entry: proEntry, info: proInfo, sessions: []),
                        Opener.HostSnapshot(entry: airEntry, info: airInfo, sessions: [liveRow("s1", tmux: "lfg-b35207")])],
            lease: freshAirLease, now: now)
        guard case .attach(let target) = liveOnAir else { throw TestFailure("a session live on the Air must attach there, not resume") }
        try expect(target.session.tmuxName == "lfg-b35207" && !target.hostIsLocal && target.hostSSHTarget == "air"
                    && target.hostRemoteTransport == .ssh,
                   "the redirect attaches over the Air's own ssh target and transport")
        guard case .runningOutsideTmux("Air") = Opener.resumeCheck(
            sessionId: "s1",
            snapshots: [Opener.HostSnapshot(entry: airEntry, info: airInfo, sessions: [liveRow("s1", tmux: nil)])],
            lease: nil, now: now) else { throw TestFailure("a live session with no pane must refuse, naming its host") }
        guard case .heldByUnreachableHost(2) = Opener.resumeCheck(sessionId: "s1", snapshots: airDown,
                                                                  lease: freshAirLease, now: now) else {
            throw TestFailure("a fresh lease from a host that didn't answer must block the resume")
        }
        guard case .resume = Opener.resumeCheck(
            sessionId: "s1",
            snapshots: [Opener.HostSnapshot(entry: proEntry, info: proInfo, sessions: []),
                        Opener.HostSnapshot(entry: airEntry, info: airInfo, sessions: [])],
            lease: freshAirLease, now: now) else { throw TestFailure("a host that answered 'not live' outranks its lease") }
        guard case .resume = Opener.resumeCheck(
            sessionId: "s1", snapshots: airDown,
            lease: Opener.SyncedLease(hostId: "air-id", heartbeatAt: now.addingTimeInterval(-3600), ended: false),
            now: now) else { throw TestFailure("an hour-old lease doesn't block resuming an offline host's session") }
        guard case .resume = Opener.resumeCheck(
            sessionId: "s1", snapshots: airDown,
            lease: Opener.SyncedLease(hostId: "air-id", heartbeatAt: now.addingTimeInterval(-60), ended: true),
            now: now) else { throw TestFailure("an ended lease doesn't block") }

        // "Resume locally" on a session live elsewhere: idle → take over, busy → refuse;
        // a click always attaches. (2026-09-28: an idle Air codex was refused outright.)
        func airLive(busy: Bool) -> Opener.ResumeCheck {
            let row = APISession(agent: "codex", pid: 1, cwd: "/tmp", project: "p", title: "t", sessionId: "s1",
                                 busy: busy, lastActivityAt: 1, tmuxName: "lfg-b35207", model: nil, status: nil,
                                 lastUserText: nil)
            return .attach(SessionItem(session: row, hostURL: "https://lfg-air.example", hostId: "air-id",
                                       hostLabel: "Air", hostIsLocal: false, hostSSHTarget: "air"))
        }
        guard case .takeOver(let idleTarget) = Opener.localResumePlan(airLive(busy: false), attachIfLive: false),
              idleTarget.hostLabel == "Air" else {
            throw TestFailure("Resume locally on an idle session live on the Air takes it over")
        }
        guard case .refuse(let busyReason) = Opener.localResumePlan(airLive(busy: true), attachIfLive: false),
              busyReason.contains("working on Air") else {
            throw TestFailure("Resume locally never stops a session mid-turn")
        }
        guard case .attach = Opener.localResumePlan(airLive(busy: false), attachIfLive: true) else {
            throw TestFailure("a row click attaches where the session runs, idle or not")
        }
        guard case .resume = Opener.localResumePlan(.resume, attachIfLive: false) else {
            throw TestFailure("nothing live anywhere → resume")
        }
        guard case .refuse = Opener.localResumePlan(.heldByUnreachableHost(minutesAgo: 2), attachIfLive: false) else {
            throw TestFailure("an unverifiable owner is still refused, never taken over")
        }

        // The local copy lags the owner by Syncthing's delay; resuming it forks.
        let airActivityMs = 1_790_521_268_206.0 // 23:01:08, the Air's last turn
        try expect(Opener.transcriptLag(localModified: Date(timeIntervalSince1970: 1_790_519_600),
                                        remoteLastActivityMs: airActivityMs).map { Int($0 / 60) } == 27,
                   "a copy last written at 22:33 is 27 min behind a 23:01 turn")
        try expect(Opener.transcriptLag(localModified: Date(timeIntervalSince1970: 1_790_521_300),
                                        remoteLastActivityMs: airActivityMs) == nil,
                   "a copy written after the last turn is current")
        try expect(Opener.transcriptLag(localModified: Date(timeIntervalSince1970: 1_790_521_230),
                                        remoteLastActivityMs: airActivityMs) == nil,
                   "under a minute behind is clock skew, not lag")
        try expect(Opener.transcriptLag(localModified: nil, remoteLastActivityMs: airActivityMs) == .infinity,
                   "no local copy at all can't be resumed")
        try expect(Opener.transcriptLag(localModified: nil, remoteLastActivityMs: nil) == nil,
                   "nothing to compare against doesn't block")
        let panePATH = Opener.agentPATH.split(separator: ":").map(String.init)
        try expect(panePATH.first == NSHomeDirectory() + "/.bun/bin" && panePATH.contains("/opt/homebrew/bin")
                    && panePATH.contains("/usr/bin"),
                   "a resumed pane can find the bun codex AND the node it runs on, whatever the tmux server's PATH")

        // MARK: Hidden directories
        //
        // The matching rules themselves are tested with the primitive in
        // LFGCore (`cd ios/LFGCore && swift test` — HiddenDirsTests), which this
        // build compiles the very same file from. What is desktop-specific, and
        // therefore tested here, is the persistence format and the fact that the
        // filter is applied at the one point every surface derives from.
        let hiddenRoundTrip = Config.decodeHiddenDirs(
            try Config.encodeHiddenDirs(HiddenDirs(["/Users/me/.gbrain", "*/gbrain-claude-cli-cwd-*"])))
        try expect(hiddenRoundTrip.paths == ["/Users/me/.gbrain", "*/gbrain-claude-cli-cwd-*"],
                   "hidden directories round-trip, patterns included")
        try expect(Config.decodeHiddenDirs(Data(#"["/Users/me/.gbrain"]"#.utf8)).paths
                       == ["/Users/me/.gbrain"],
                   "a hand-edited bare array is accepted as well as the object form")
        try expect(Config.decodeHiddenDirs(Data("not json".utf8)).isEmpty,
                   "a corrupt mute list hides nothing rather than crashing the app")
        try expect(Config.loadHiddenDirs(from: URL(fileURLWithPath: "/tmp/lfg-desktop-no-such-dir")).isEmpty,
                   "a missing file means nothing is hidden")

        // Persistence through the real file, in an isolated config dir.
        let hiddenTmp = URL(fileURLWithPath: "/tmp/lfg-desktop-hidden-dirs-test", isDirectory: true)
        try? FileManager.default.removeItem(at: hiddenTmp)
        try Config.saveHiddenDirs(HiddenDirs(["/Users/me/.gbrain"]), to: hiddenTmp)
        try expect(Config.loadHiddenDirs(from: hiddenTmp).hides(cwd: "/Users/me/.gbrain/vault"),
                   "a saved mute list survives a reload and covers subdirectories")
        try? FileManager.default.removeItem(at: hiddenTmp)

        let mixed = [
            menuTestItem(id: "real-work", lastActivity: 300, cwd: "/Users/me/dev/lfg"),
            menuTestItem(id: "gbrain-stable", lastActivity: 200, cwd: "/Users/me/.gbrain"),
            menuTestItem(id: "gbrain-autopilot", lastActivity: 100,
                         cwd: "/private/var/folders/cd/xyz/T/gbrain-claude-cli-cwd-24267"),
            menuTestItem(id: "sibling", lastActivity: 50, cwd: "/Users/me/.gbrainstorm")
        ]
        try expect(SessionStore.visible(mixed, hiddenDirs: HiddenDirs()).count == 4,
                   "an empty mute list is inert")
        let muted = HiddenDirs(["/Users/me/.gbrain", "*/gbrain-claude-cli-cwd-*"])
        let survivors = SessionStore.visible(mixed, hiddenDirs: muted).map(\.session.id)
        try expect(survivors == ["real-work", "sibling"],
                   "both gbrain populations are hidden and nothing else is")
        try expect(survivors.contains("sibling"),
                   ".gbrainstorm shares a prefix with .gbrain and must survive")

        // The menu bar reads the same filtered list as the window, so a muted
        // session cannot linger in the menu-bar projection.
        let mutedProjection = MenuBarSessionProjection(items: SessionStore.visible(mixed, hiddenDirs: muted))
        let mutedMenuIds = (mutedProjection.needsInput + mutedProjection.running + mutedProjection.recent)
            .map { $0.session.id }
        try expect(!mutedMenuIds.contains("gbrain-stable") && !mutedMenuIds.contains("gbrain-autopilot"),
                   "the menu bar cannot show a session the window hides")
        try expect(mutedMenuIds.contains("real-work"), "real work still reaches the menu bar")

        // A task's edit chat opens from the task's Change with chat button, not from Sessions.
        let editChat = menuTestItem(id: "task-edit-chat", lastActivity: 400)
        let tagged = SessionItem(session: APISession(agent: "claude", pid: 7, cwd: "/tmp/project", project: "project",
                                                     title: "Edit task", sessionId: "task-edit-chat", busy: false, lastActivityAt: 400,
                                                     tmuxName: "lfg-edit", model: nil, status: nil, lastUserText: nil, purpose: "task-edit"),
                                 hostURL: editChat.hostURL, hostId: editChat.hostId, hostLabel: editChat.hostLabel,
                                 hostIsLocal: editChat.hostIsLocal, hostSSHTarget: nil, hostRemoteTransport: editChat.hostRemoteTransport)
        try expect(SessionStore.visible(mixed + [tagged], hiddenDirs: HiddenDirs()).map(\.session.id) == mixed.map(\.session.id),
                   "task edit chats stay out of Sessions and the menu bar")
        let durable = try JSONDecoder().decode(APISession.self, from: Data(
            #"{"agent":"claude","pid":0,"project":"Chats","kind":"chat","sessionId":"chat-owned","title":"Durable chat","busy":true}"#.utf8))
        let durableItem = SessionItem(session: durable, hostURL: editChat.hostURL,
            hostId: editChat.hostId, hostLabel: editChat.hostLabel, hostIsLocal: editChat.hostIsLocal,
            hostSSHTarget: nil, hostRemoteTransport: editChat.hostRemoteTransport)
        try expect(SessionStore.visible(mixed + [durableItem], hiddenDirs: HiddenDirs()).map(\.session.id) == mixed.map(\.session.id),
                   "durable chats stay out of Sessions and menu bar while ordinary work remains")
        let closedChat = try JSONDecoder().decode(ResumableAPISession.self, from: Data(
            #"{"sessionId":"closed-chat","title":"Change task","agent":"claude","purpose":"task-edit"}"#.utf8))
        try expect(SessionStore.closedSession(from: closedChat).purpose == "task-edit",
                   "a closed edit chat keeps its tag from the resumable listing")

        let blankName = Config.HostEntry(url: "http://studio:8766", displayName: "  ")
        try expect(blankName.displayLabel(reportedHostName: "Mac-Studio.local") == "Mac-Studio",
                   "blank display name falls back to short hostname")
        try expect(blankName.displayLabel(reportedHostName: nil) == "studio:8766",
                   "missing hostname falls back to compact URL")
        let namedState = HostState(
            url: "http://studio:8766",
            sshTarget: nil,
            displayName: "Creative Studio",
            info: HostInfoResponse(hostId: "studio-id", hostName: "Mac-Studio.local")
        )
        try expect(namedState.label == "Creative Studio", "live host state uses configured display name")
        let fallbackState = HostState(
            url: "http://studio:8766",
            sshTarget: nil,
            displayName: nil,
            info: HostInfoResponse(hostId: "studio-id", hostName: "Mac-Studio.local")
        )
        try expect(fallbackState.label == "Mac-Studio", "live host state falls back to reported hostname")

        let persistenceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfg-desktop-feature-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: persistenceDirectory) }
        try Config.saveHosts([named], to: persistenceDirectory)
        let persistedNamed = try require(
            Config.loadHosts(from: persistenceDirectory)?.first,
            "saved custom display name reloads from disk"
        )
        try expect(persistedNamed.displayName == "Creative Studio",
                   "custom display name persists on disk")
        try expect(persistedNamed.displayLabel(reportedHostName: "Mac-Studio.local") == "Creative Studio",
                   "reloaded custom display name remains authoritative")
        try Config.saveHosts([blankName], to: persistenceDirectory)
        let persistedBlank = try require(
            Config.loadHosts(from: persistenceDirectory)?.first,
            "saved blank display name reloads from disk"
        )
        try expect(persistedBlank.displayName == nil, "blank display name persists as nil/omitted")
        try expect(persistedBlank.displayLabel(reportedHostName: "Mac-Studio.local") == "Mac-Studio",
                   "reloaded blank display name restores hostname fallback")

        let sourceSession = APISession(
            agent: "claude",
            pid: 42,
            cwd: "/tmp/project",
            project: "project",
            title: "Session",
            sessionId: "session-1",
            busy: true,
            lastActivityAt: 1,
            tmuxName: "lfg-session",
            model: "opus",
            status: nil,
            lastUserText: "Ship it"
        )
        let store = SessionStore()
        store.hosts = [
            HostState(
                url: "http://source:8766",
                sshTarget: nil,
                displayName: nil,
                info: HostInfoResponse(hostId: "source-id", hostName: "Alpha.local"),
                sessions: [sourceSession]
            ),
            HostState(
                url: "http://target:8766",
                sshTarget: nil,
                displayName: nil,
                info: HostInfoResponse(hostId: "target-id", hostName: "Beta.local")
            )
        ]
        let renamedConfiguration = [
            Config.HostEntry(url: "http://source:8766", displayName: "Creative Studio"),
            Config.HostEntry(url: "http://target:8766", displayName: "Render Farm")
        ]
        try Config.saveHosts(renamedConfiguration, to: persistenceDirectory)
        let reloadedRenamedConfiguration = try require(
            Config.loadHosts(from: persistenceDirectory),
            "renamed store configuration reloads from disk"
        )
        store.applyConfiguration(reloadedRenamedConfiguration)
        let renamedItem = try require(store.items.first, "renamed session item exists")
        try expect(renamedItem.hostLabel == "Creative Studio",
                   "items immediately use saved display name before refresh")
        try expect(SessionSearch.matches(renamedItem, query: "creative studio"),
                   "session search matches saved display name")
        try expect(store.moveTargets(for: renamedItem).first?.label == "Render Farm",
                   "move target immediately uses saved display name")
        store.hosts[1].error = "unreachable"
        try expect(store.unreachableHosts == ["Render Farm"],
                   "unreachable-host copy uses saved display name")
        let blankStoreConfiguration = [
            Config.HostEntry(url: "http://source:8766", displayName: "  "),
            renamedConfiguration[1]
        ]
        try Config.saveHosts(blankStoreConfiguration, to: persistenceDirectory)
        let reloadedBlankStoreConfiguration = try require(
            Config.loadHosts(from: persistenceDirectory),
            "blank store configuration reloads from disk"
        )
        store.applyConfiguration(reloadedBlankStoreConfiguration)
        try expect(store.hosts[0].label == "Alpha",
                   "blank saved name immediately restores live hostname fallback")

        try expect(ConnectionPresentation.aggregate(configured: 1, resolved: 0, reachable: 0) == .connecting,
                   "unresolved host is connecting")
        try expect(ConnectionPresentation.aggregate(configured: 1, resolved: 1, reachable: 1) == .connected,
                   "reachable host is connected")
        try expect(ConnectionPresentation.aggregate(configured: 1, resolved: 1, reachable: 0) == .offline,
                   "resolved unreachable host is offline")
        try expect(ConnectionPresentation.status(resolved: false, reachable: false) == .connecting,
                   "unresolved per-host chip is connecting")
        try expect(MenuBarArtwork.resourceURL != nil && MenuBarArtwork.templateImage.isTemplate,
                   "menu-bar artwork loads explicitly from the app bundle as a template image")

        _ = NSApplication.shared
        let shortStatusWidth = statusBarWidth(displayNames: ["Studio", "Travel Mac"])
        let longStatusWidth = statusBarWidth(displayNames: [
            "Extremely Long Creative Production Mac Studio Host",
            "Travel Mac"
        ])
        try expect(longStatusWidth - shortStatusWidth > 180,
                   "long status display names retain their intrinsic width")

        // A narrow window must not pay for host names: the compact cluster is
        // dots only, so its width is the same no matter how long the names are.
        let compactShort = statusBarWidth(displayNames: ["Studio", "Travel Mac"], compact: true)
        let compactLong = statusBarWidth(displayNames: [
            "Extremely Long Creative Production Mac Studio Host",
            "Travel Mac"
        ], compact: true)
        try expect(abs(compactLong - compactShort) < 1,
                   "compact status chips drop the labels, so host names cost no width")
        try expect(compactShort < 40,
                   "compact two-host status cluster stays dot-sized")

        // Labels are dropped because they don't fit beside all five compact
        // actions, not merely because the window crossed the compact threshold.
        try expect(ContentView.hostLabelsFit(clusterWidth: 67, windowWidth: 650),
                   "short host names keep their labels when all compact actions fit")
        try expect(!ContentView.hostLabelsFit(clusterWidth: 67, windowWidth: 568),
                   "short labels give way before they can push Create into overflow")
        try expect(!ContentView.hostLabelsFit(clusterWidth: 67, windowWidth: 440),
                   "at the 440pt minimum short labels remain collapsed to dots")
        try expect(!ContentView.hostLabelsFit(clusterWidth: 300, windowWidth: 700),
                   "long host names drop to dots rather than push an item into the overflow")
        try expect(ContentView.hostLabelsFit(clusterWidth: 300, windowWidth: 900),
                   "medium windows retain labels when the compact actions fit")

        let needsInput = menuTestItem(
            id: "needs-input",
            lastActivity: 100,
            busy: true,
            status: "blocked",
            needsInput: true
        )
        try expect(needsInput.status == .needsInput,
                   "needs input outranks paused and working")
        let paused = menuTestItem(
            id: "paused",
            lastActivity: 150,
            busy: true,
            status: "blocked"
        )
        try expect(paused.status == .paused,
                   "upstream failure remains paused when no prompt is present")

        let projected = MenuBarSessionProjection(items: [
            menuTestItem(id: "needs-newer", lastActivity: 200, needsInput: true),
            needsInput,
            menuTestItem(id: "working-old", lastActivity: 250, busy: true),
            menuTestItem(id: "working-new", lastActivity: 300, busy: true),
            menuTestItem(id: "recent-old", lastActivity: 10),
            paused,
            menuTestItem(id: "recent-new", lastActivity: 20),
        ])
        try expect(projected.needsInput.map(\.session.id) == ["needs-input", "needs-newer"],
                   "needs-input rows are oldest-waiting first")
        try expect(projected.running.map(\.session.id) == ["working-new", "working-old"],
                   "running rows are newest-active first")
        try expect(projected.recent.map(\.session.id) == ["paused", "recent-new", "recent-old"],
                   "recent rows exclude actionable/running duplicates and sort by recency")
        try expect(projected.needsInputCount == 2 && projected.runningCount == 2 && projected.recentCount == 3,
                   "section totals describe the uncapped projection")

        let capped = MenuBarSessionProjection(items:
            (0..<7).map {
                menuTestItem(id: "needs-\($0)", lastActivity: Double($0), needsInput: true)
            } +
            (0..<7).map {
                menuTestItem(id: "recent-\($0)", lastActivity: Double($0))
            }
        )
        try expect(capped.needsInput.count == MenuBarSessionProjection.activeLimit && capped.needsInputCount == 7,
                   "needs-input rows are capped while retaining the full count")
        try expect(capped.recent.count == MenuBarSessionProjection.recentLimit && capped.recentCount == 7,
                   "recent rows are capped while retaining the full count")

        let searchableItems = [
            menuTestItem(id: "needle-input", lastActivity: 100, needsInput: true),
            menuTestItem(id: "needle-running", lastActivity: 300, busy: true),
            menuTestItem(id: "needle-recent", lastActivity: 200),
            menuTestItem(id: "other-recent", lastActivity: 400),
        ]
        let filtered = MenuBarSessionProjection(items: searchableItems, query: "  NEEDLE \n")
        try expect(filtered.needsInput.map(\.session.id) == ["needle-input"] &&
                   filtered.running.map(\.session.id) == ["needle-running"] &&
                   filtered.recent.map(\.session.id) == ["needle-recent"],
                   "menu search filters all sections case-insensitively after trimming")
        try expect(filtered.needsInputCount == 1 && filtered.runningCount == 1 && filtered.recentCount == 1,
                   "filtered section counts describe only matching sessions")
        let restored = MenuBarSessionProjection(items: searchableItems, query: " \n")
        try expect(restored.needsInputCount + restored.runningCount + restored.recentCount == searchableItems.count,
                   "clearing menu search restores every session")

        try runSearchTests()
        try runNewSessionPlannerTests()
    }

    /// Creation starts from search context, so pin the directory/model decision
    /// independently of networking and iTerm automation.
    @MainActor
    private static func runNewSessionPlannerTests() throws {
        let fallback = DesktopNewSessionPlanner.plan(
            query: "   ",
            items: [],
            defaultHostURL: "http://default:8766",
            inbox: "/Users/me/repos/_inbox"
        )
        try expect(fallback == DesktopNewSessionPlan(
            hostURL: "http://default:8766",
            cwd: "/Users/me/repos/_inbox",
            agent: "claude",
            model: ""
        ), "empty search uses the default host Inbox and the CLI default")

        let exactDirectory = newSessionTestItem(
            id: "exact-directory", title: "older work", project: "lfg",
            cwd: "/Users/me/dev/lfg", lastActivity: 100,
            agent: "claude", model: "sonnet", hostURL: "http://pro:8766")
        let incidentalMention = newSessionTestItem(
            id: "incidental", title: "fix the lfg integration", project: "website",
            cwd: "/Users/me/dev/website", lastActivity: 500,
            agent: "claude", model: "opus", hostURL: "http://air:8766")
        let latestInExactDirectory = newSessionTestItem(
            id: "latest-model", title: "unrelated title", project: "workspace",
            cwd: "/Users/me/dev/lfg/", lastActivity: 300,
            agent: "codex", model: "gpt-5.6-sol", hostURL: "http://pro:8766")
        let inferred = try require(DesktopNewSessionPlanner.plan(
            query: "lfg",
            items: [incidentalMention, exactDirectory, latestInExactDirectory],
            defaultHostURL: "http://default:8766",
            inbox: "/Users/me/repos/_inbox"
        ), "search resolves a directory-bearing plan")
        try expect(inferred == DesktopNewSessionPlan(
            hostURL: "http://pro:8766",
            cwd: "/Users/me/dev/lfg",
            agent: "codex",
            model: "gpt-5.6-sol"
        ), "exact directory relevance wins and its newest session supplies agent/model")

        let hostScopedDirectory = newSessionTestItem(
            id: "host-scoped-directory", title: "selected project", project: "unique-project",
            cwd: "/Users/me/dev/shared", lastActivity: 100,
            agent: "codex", model: "gpt-5.6-sol", hostURL: "http://pro:8766")
        let samePathOtherHost = newSessionTestItem(
            id: "same-path-other-host", title: "unrelated title", project: "workspace",
            cwd: "/Users/me/dev/shared", lastActivity: 900,
            agent: "claude", model: "haiku", hostURL: "http://air:8766")
        try expect(DesktopNewSessionPlanner.plan(
            query: "unique-project",
            items: [hostScopedDirectory, samePathOtherHost],
            defaultHostURL: "http://default:8766",
            inbox: "/Users/me/repos/_inbox"
        )?.model == "gpt-5.6-sol",
                   "model history stays on the selected host when another host has the same path")

        let noModel = newSessionTestItem(
            id: "codex-no-model", title: "render pipeline", project: "render",
            cwd: "/Users/me/dev/render", lastActivity: 10,
            agent: "codex", model: nil, hostURL: "http://studio:8766")
        try expect(DesktopNewSessionPlanner.plan(
            query: "render", items: [noModel],
            defaultHostURL: "http://default:8766", inbox: "/inbox"
        )?.model == "", "known agent without model uses that agent's iOS default")

        let readableOlderModel = newSessionTestItem(
            id: "render-known-model", title: "older render", project: "render",
            cwd: "/Users/me/dev/render", lastActivity: 5,
            agent: "codex", model: "gpt-5.6-terra", hostURL: "http://studio:8766")
        try expect(DesktopNewSessionPlanner.plan(
            query: "render", items: [noModel, readableOlderModel],
            defaultHostURL: "http://default:8766", inbox: "/inbox"
        )?.model == "gpt-5.6-terra",
                   "newest readable directory model wins over newer metadata without a model")

        let newerThanBundle = newSessionTestItem(
            id: "sleeping-beauty", title: "room game", project: "SleepingBeauty",
            cwd: "/Users/me/dev/SleepingBeauty", lastActivity: 50,
            agent: "codex", model: "gpt-6.1-sol", hostURL: "http://pro:8766")
        try expect(DesktopNewSessionPlanner.plan(
            query: "SleepingBeauty", items: [newerThanBundle],
            defaultHostURL: "http://default:8766", inbox: "/inbox"
        )?.model == "gpt-6.1-sol",
                   "a model newer than the bundled list is kept, not swapped for the default")

        let unsafeModel = newSessionTestItem(
            id: "unsafe-model", title: "unsafe", project: "unsafe",
            cwd: "/Users/me/dev/unsafe", lastActivity: 50,
            agent: "codex", model: "gpt; rm -rf /", hostURL: "http://pro:8766")
        try expect(DesktopNewSessionPlanner.plan(
            query: "unsafe", items: [unsafeModel],
            defaultHostURL: "http://default:8766", inbox: "/inbox"
        )?.model == "", "an unsafe model id falls back to the agent default")

        try expect(DesktopNewSessionPlanner.plan(
            query: "missing", items: [exactDirectory],
            defaultHostURL: "http://default:8766", inbox: "/inbox"
        ) == nil, "non-empty search with no directory-bearing match does not fall back to Inbox")

        let request = try DesktopSessionCreator.newSessionRequest(plan: inferred)
        let body = try require(request.httpBody, "create request has a JSON body")
        let payload = try require(
            try JSONSerialization.jsonObject(with: body) as? [String: String],
            "create request JSON has string fields")
        try expect(request.httpMethod == "POST" && request.url?.path == "/api/sessions/new",
                   "create request targets POST /api/sessions/new")
        try expect(payload == [
            "cwd": "/Users/me/dev/lfg",
            "prompt": "",
            "agent": "codex",
            "model": "gpt-5.6-sol",
        ], "create request sends the inferred directory, agent, and model with an empty prompt")

        let createdHost = HostState(
            url: "http://pro:8766", sshTarget: "pro", remoteTransport: .moshBridged,
            displayName: "Pro", info: HostInfoResponse(hostId: "pro-id", hostName: "Pro.local"),
            isLocal: false)
        let created = try DesktopSessionCreator.createdItem(
            response: DesktopNewSessionResponse(
                ok: true, sessionId: "new-id", tmuxName: "lfg-new123",
                cwd: "/Users/me/dev/lfg", agent: "codex"),
            plan: inferred,
            host: createdHost)
        try expect(created.session.tmuxName == "lfg-new123" && created.session.sessionId == "new-id",
                   "create response retains the returned tmux and session identifiers")
        try expect(created.hostSSHTarget == "pro" && created.hostRemoteTransport == .moshBridged,
                   "created row retains host transport metadata for the existing iTerm opener")
        let handoff = try DesktopSessionCreator.handoffRequest(hostURL: "https://source.test", sessionId: "claude-source", agent: "codex")
        try expect(handoff.httpMethod == "POST" && handoff.url?.absoluteString == "https://source.test/api/sessions/handoff",
                   "handoff uses the explicit endpoint on the source host")
        let handoffBody = try require(handoff.httpBody, "handoff has a request body")
        let handoffPayload = try JSONSerialization.jsonObject(with: handoffBody) as? [String: String]
        try expect(handoffPayload == ["sessionId": "claude-source", "agent": "codex"], "handoff sends source identity without overriding its directory")
        try expect(handoff.timeoutInterval == 90, "handoff allows transcript export and Codex binding time")

        let source = newSessionTestItem(
            id: "codex-source", title: "Source", project: "lfg",
            cwd: "/Users/me/dev/lfg", lastActivity: 1, agent: "codex",
            model: "gpt-5.6-sol", hostURL: "https://source.test")
        try expect(source.canFork && !newSessionTestItem(
            id: "other", title: "Other", project: "lfg", cwd: "/tmp",
            lastActivity: 1, agent: "other", model: nil,
            hostURL: "https://source.test").canFork,
                   "only Claude and Codex conversations with IDs offer branching")
        let forkStore = SessionStore()
        try expect(forkStore.canStartFork(source), "an eligible source can start a fork")
        forkStore.forkingIds.insert("codex-source")
        try expect(!forkStore.canStartFork(source), "an in-flight fork blocks a second request")
        let fork = try DesktopSessionCreator.forkRequest(item: source)
        let forkBody = try require(fork.httpBody, "fork has a request body")
        let forkPayload = try JSONSerialization.jsonObject(with: forkBody) as? [String: String]
        try expect(fork.httpMethod == "POST" && fork.url?.absoluteString == "https://source.test/api/sessions/fork",
                   "fork targets the source host")
        try expect(forkPayload == ["sessionId": "codex-source"] && fork.timeoutInterval == 90,
                   "fork carries only source identity and waits for Codex bootstrap")
        let branch = try DesktopSessionCreator.createdItem(
            response: DesktopNewSessionResponse(
                ok: true, sessionId: "codex-branch", tmuxName: "lfg-branch",
                cwd: "/Users/me/dev/lfg", agent: "codex"),
            plan: DesktopNewSessionPlan(hostURL: source.hostURL, cwd: "/Users/me/dev/lfg",
                                        agent: "codex", model: "gpt-5.6-sol"),
            host: createdHost)
        try expect(branch.session.sessionId == "codex-branch" && branch.session.tmuxName == "lfg-branch",
                   "the returned branch keeps its new identity and tmux target for iTerm")
        let unboundClaudeBranch = try DesktopSessionCreator.createdItem(
            response: DesktopNewSessionResponse(
                ok: true, sessionId: nil, tmuxName: "lfg-claude-branch",
                cwd: "/Users/me/dev/lfg", agent: "claude"),
            plan: DesktopNewSessionPlan(hostURL: source.hostURL, cwd: "/Users/me/dev/lfg",
                                        agent: "claude", model: "opus"),
            host: createdHost)
        try expect(unboundClaudeBranch.session.sessionId == nil
                   && unboundClaudeBranch.session.tmuxName == "lfg-claude-branch",
                   "a Claude fork can attach while its new transcript ID is still binding")

        let shown = ForkModal(sessionId: "codex-source", title: "source")
        try expect(ForkModal.outcome(of: "codex-source", error: nil, showing: shown) == .dismiss,
                   "a successful fork closes its sheet")
        try expect(ForkModal.outcome(of: "codex-source", error: "Fork failed: 502", showing: shown)
                   == .fail("Fork failed: 502"), "a failed fork reports inside its sheet")
        try expect(ForkModal.outcome(of: "codex-source", error: "Fork failed: 502", showing: nil)
                   == .alert("Fork failed: 502"), "a fork that fails after Hide falls back to the alert")
        try expect(ForkModal.outcome(of: "codex-source", error: nil, showing: nil) == .none,
                   "a fork that succeeds after Hide shows nothing")
        try expect(ForkModal.outcome(
            of: "codex-source", error: "Fork failed: 502",
            showing: ForkModal(sessionId: "other", title: "other")) == .alert("Fork failed: 502"),
                   "a hidden fork's failure never overwrites another fork's sheet")

        // Every host lists every closed transcript; the row (and so a fork from
        // it) belongs to the host that last ran the session.
        let owners = ClosedRowOwner.assign(hosts: [
            (url: "pro", rows: [(id: "air-only-ran", ranHereAt: nil), (id: "pro-only-ran", ranHereAt: 50),
                                (id: "both-air-later", ranHereAt: 10), (id: "no-lease", ranHereAt: nil),
                                (id: "pro-listed", ranHereAt: nil)]),
            (url: "air", rows: [(id: "air-only-ran", ranHereAt: 40), (id: "pro-only-ran", ranHereAt: nil),
                                (id: "both-air-later", ranHereAt: 90), (id: "no-lease", ranHereAt: nil),
                                (id: "air-listed", ranHereAt: nil)]),
        ])
        try expect(owners["air-only-ran"] == "air", "a closed session last run on the Air is an Air row")
        try expect(owners["pro-only-ran"] == "pro", "a closed session last run on the Pro stays a Pro row")
        try expect(owners["both-air-later"] == "air", "when both ran it, the later run wins")
        try expect(owners["no-lease"] == "pro", "with no run on record the first host in config order keeps it")
        try expect(owners["pro-listed"] == "pro" && owners["air-listed"] == "air",
                   "a row only one host listed stays with that host")
        // The Air's own hosts.json lists itself first: order must not decide.
        let fromAir = ClosedRowOwner.assign(hosts: [
            (url: "air", rows: [(id: "pro-ran", ranHereAt: nil), (id: "air-ran", ranHereAt: 70)]),
            (url: "pro", rows: [(id: "pro-ran", ranHereAt: 60), (id: "air-ran", ranHereAt: nil)]),
        ])
        try expect(fromAir["pro-ran"] == "pro" && fromAir["air-ran"] == "air",
                   "with the Air listed first, a session the Pro ran is still a Pro row")
        let ownerOffline = ClosedRowOwner.assign(hosts: [(url: "pro", rows: [(id: "air-only-ran", ranHereAt: nil)])])
        try expect(ownerOffline["air-only-ran"] == "pro",
                   "a session whose owner is offline still shows, on the host that listed it")
        let withRun = try JSONDecoder().decode(ResumableAPISession.self, from: Data(
            #"{"sessionId":"s","title":"t","lastRunHereAt":1791622476730}"#.utf8))
        try expect(withRun.lastRunHereAt == 1791622476730 && SessionStore.ranHereAt(of: [withRun]) == ["s": 1791622476730],
                   "resumable rows carry when the answering host last ran them")
    }

    /// Search spans every session on every host, so the rules that keep that
    /// honest are worth pinning down.
    @MainActor
    private static func runSearchTests() throws {
        let item = menuTestItem(id: "fix the pump", lastActivity: 1)

        try expect(SessionSearch.matches(item, query: "PUMP"),
                   "search is case-insensitive")
        try expect(SessionSearch.matches(item, query: "  fix   pump  "),
                   "terms AND together and extra whitespace is ignored")
        try expect(!SessionSearch.matches(item, query: "fix marmalade"),
                   "every term must match, not just one")
        try expect(SessionSearch.matches(item, query: "   "),
                   "an empty query matches everything")

        // The host is asked to filter, but `?q=` is a REQUEST, not a guarantee:
        // a host on a build predating the parameter answers with its ordinary
        // newest-first page. Those rows never matched and must not be shown as
        // though they had.
        let terms = SessionSearch.terms("preamble")
        let genuine = resumableRow(id: "match", title: "the preamble investigation")
        let unrelated = resumableRow(id: "stale", title: "something else entirely")
        try expect(SessionSearch.matches(genuine, terms: terms),
                   "a genuine match from any host is kept")
        try expect(!SessionSearch.matches(unrelated, terms: terms),
                   "an unfiltered row from a host that ignored the query is rejected")

        // Matching reaches the fields a user actually remembers a session by.
        try expect(SessionSearch.matches(
            resumableRow(id: "x", title: "untitled", cwd: "/Users/eugene/dev/lfg"),
            terms: SessionSearch.terms("dev/lfg")),
                   "a path fragment matches")
        try expect(SessionSearch.matches(
            resumableRow(id: "x", title: "untitled", lastUserText: "restart the pump"),
            terms: SessionSearch.terms("restart")),
                   "the last user message matches")
        let rankedBody = Data("""
        {"sessions":[{"sessionId":"assistant-hit","title":"Untitled",
        "agent":"claude","lastUserText":"Assistant: matching excerpt",
        "searchMatched":true,"rank":92.5}],"nextCursor":"snapshot:1"}
        """.utf8)
        let rankedPage = try JSONDecoder().decode(RankedSearchResponse.self, from: rankedBody)
        try expect(rankedPage.nextCursor == "snapshot:1" && rankedPage.sessions[0].rank == 92.5,
                   "ranked search cursor and score decode")
        try expect(SessionSearch.matches(rankedPage.sessions[0], terms: ["spread", "across", "messages"]),
                   "verified prose matches survive local metadata filtering")

        let searchRows = [
            menuTestItem(id: "amber-directory-old", lastActivity: 100, cwd: "/work/amber"),
            menuTestItem(id: "amber-title-old", lastActivity: 100),
            menuTestItem(id: "directory-new", lastActivity: 1000, cwd: "/work/amber"),
            menuTestItem(id: "amber-title-new", lastActivity: 2000),
        ]
        let expected = ["directory-new", "amber-directory-old", "amber-title-new", "amber-title-old"]
        try expect(SessionSearch.ordered(searchRows, terms: ["amber"]).compactMap(\.session.sessionId) == expected,
                   "desktop ranks directories before titles and sorts each group newest first")
        try expect(MenuBarSessionProjection(items: searchRows, query: "AMBER").recent.compactMap(\.session.sessionId) == expected,
                   "menu-bar search uses the same directory-first recency order")
        let questions = [
            menuTestItem(id: "amber-old-question", lastActivity: 100, needsInput: true),
            menuTestItem(id: "amber-new-question", lastActivity: 1000, needsInput: true),
        ]
        try expect(MenuBarSessionProjection(items: questions, query: "amber").needsInput.first?.session.sessionId == "amber-new-question",
                   "search shows newest questions first")
        try expect(MenuBarSessionProjection(items: questions).needsInput.first?.session.sessionId == "amber-old-question",
                   "clearing search restores the ordinary question order")

        let mixedHost = HostState(url: "http://fixture", sshTarget: nil, remoteTransport: .ssh,
            displayName: "Fixture",
            sessions: [searchRows[0].session, SessionStore.closedSession(from: genuine)], isLocal: false)
        try expect(SessionStore.liveSessionIDs(in: [mixedHost]) == ["amber-directory-old"],
                   "loaded closed history never suppresses matching search results")
    }

    private static func resumableRow(
        id: String,
        title: String,
        cwd: String? = "/tmp/project",
        lastUserText: String? = nil
    ) -> ResumableAPISession {
        ResumableAPISession(
            sessionId: id,
            cwd: cwd,
            project: "project",
            title: title,
            lastActivityAt: 1,
            lastUserText: lastUserText
        )
    }

    @MainActor
    private static func statusBarWidth(displayNames: [String], compact: Bool = false) -> CGFloat {
        let store = SessionStore()
        store.configuredHosts = displayNames.enumerated().map { index, name in
            Config.HostEntry(url: "http://host-\(index):8766", displayName: name)
        }
        let content = DesktopConnectionStatusBar(compact: compact)
            .environmentObject(store)
            .fixedSize(horizontal: true, vertical: false)
        return ImageRenderer(content: content).nsImage?.size.width ?? 0
    }

    private static func menuTestItem(
        id: String,
        lastActivity: Double,
        busy: Bool = false,
        status: String? = nil,
        needsInput: Bool = false,
        cwd: String = "/tmp/project"
    ) -> SessionItem {
        SessionItem(
            session: APISession(
                agent: "claude",
                pid: id.hashValue,
                cwd: cwd,
                project: "project",
                title: id,
                sessionId: id,
                busy: busy,
                lastActivityAt: lastActivity,
                tmuxName: "lfg-\(id)",
                model: "opus",
                status: status,
                lastUserText: nil
            ),
            hostURL: "http://localhost:8766",
            hostId: "host",
            hostLabel: "This Mac",
            hostIsLocal: true,
            hostSSHTarget: nil,
            needsInput: needsInput
        )
    }

    private static func newSessionTestItem(
        id: String,
        title: String,
        project: String,
        cwd: String,
        lastActivity: Double,
        agent: String,
        model: String?,
        hostURL: String
    ) -> SessionItem {
        SessionItem(
            session: APISession(
                agent: agent,
                pid: id.hashValue,
                cwd: cwd,
                project: project,
                title: title,
                sessionId: id,
                busy: false,
                lastActivityAt: lastActivity,
                tmuxName: nil,
                model: model,
                status: nil,
                lastUserText: nil,
                closed: true
            ),
            hostURL: hostURL,
            hostId: hostURL,
            hostLabel: URL(string: hostURL)?.host ?? hostURL,
            hostIsLocal: false,
            hostSSHTarget: nil
        )
    }

    /// Counted at runtime — a hand-maintained literal silently under-reports
    /// the moment someone adds or drops an assertion.
    private nonisolated(unsafe) static var assertionCount = 0

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        assertionCount += 1
        guard condition() else { throw TestFailure(message) }
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw TestFailure(message) }
        return value
    }

    private struct TestFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

/// Off-screen status-bar fixtures for visual auditing when a macOS login
/// session is locked and ScreenCaptureKit cannot inspect live windows.
enum DesktopStatusSnapshotCLI {
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--status-snapshots" else { return }
        guard args.count == 3 else {
            print("{\"ok\":false,\"error\":\"usage: lfg --status-snapshots <output-directory>\"}")
            Darwin.exit(1)
        }
        do {
            let directory = URL(fileURLWithPath: args[2], isDirectory: true)
            try renderFixtures(to: directory)
            print("{\"ok\":true,\"snapshots\":4,\"directory\":\"\(directory.path)\"}")
            fflush(stdout)
            Darwin.exit(0)
        } catch {
            print("{\"ok\":false,\"error\":\"\(error.localizedDescription)\"}")
            fflush(stdout)
            Darwin.exit(1)
        }
    }

    @MainActor
    private static func renderFixtures(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared

        let oneHost = Config.HostEntry(url: "http://studio:8766", displayName: "Creative Studio")
        let working = APISession(
            agent: "claude",
            pid: 1,
            cwd: "/tmp/project",
            project: "project",
            title: "Working",
            sessionId: "working-1",
            busy: true,
            lastActivityAt: 1,
            tmuxName: "lfg-working",
            model: "opus",
            status: nil,
            lastUserText: nil
        )
        try render(
            store: makeStore(
                configured: [oneHost],
                states: [HostState(
                    url: oneHost.url,
                    sshTarget: nil,
                    displayName: oneHost.displayName,
                    info: HostInfoResponse(hostId: "studio-id", hostName: "Studio.local"),
                    sessions: [working]
                )]
            ),
            width: 320,
            to: directory.appendingPathComponent("single-connected-running.png")
        )
        try render(
            store: makeStore(configured: [oneHost], states: []),
            width: 240,
            to: directory.appendingPathComponent("single-connecting.png")
        )
        var offline = HostState(
            url: oneHost.url,
            sshTarget: nil,
            displayName: oneHost.displayName,
            info: HostInfoResponse(hostId: "studio-id", hostName: "Studio.local")
        )
        offline.error = "unreachable"
        try render(
            store: makeStore(configured: [oneHost], states: [offline]),
            width: 240,
            to: directory.appendingPathComponent("single-offline.png")
        )

        let connected = Config.HostEntry(url: "http://connected:8766", displayName: "Studio")
        let unreachable = Config.HostEntry(url: "http://offline:8766", displayName: "Travel Mac")
        let longName = Config.HostEntry(
            url: "http://long:8766",
            displayName: "Extremely Long Creative Production Mac Studio Host"
        )
        var unreachableState = HostState(
            url: unreachable.url,
            sshTarget: nil,
            displayName: unreachable.displayName,
            info: HostInfoResponse(hostId: "offline-id", hostName: "Offline.local")
        )
        unreachableState.error = "unreachable"
        try render(
            store: makeStore(
                configured: [connected, unreachable, longName],
                states: [
                    HostState(
                        url: connected.url,
                        sshTarget: nil,
                        displayName: connected.displayName,
                        info: HostInfoResponse(hostId: "connected-id", hostName: "Connected.local")
                    ),
                    unreachableState,
                    HostState(
                        url: longName.url,
                        sshTarget: nil,
                        displayName: longName.displayName,
                        info: HostInfoResponse(hostId: "long-id", hostName: "Long.local")
                    )
                ]
            ),
            width: 720,
            to: directory.appendingPathComponent("multi-connected-offline-full-name.png")
        )
    }

    @MainActor
    private static func makeStore(
        configured: [Config.HostEntry],
        states: [HostState]
    ) -> SessionStore {
        let store = SessionStore()
        store.configuredHosts = configured
        store.hosts = states
        return store
    }

    @MainActor
    private static func render(store: SessionStore, width: CGFloat, to url: URL) throws {
        let content = DesktopConnectionStatusBar()
            .environmentObject(store)
            .padding(.horizontal, 16)
            .frame(width: width, height: 52, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor))
            .preferredColorScheme(.dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotFailure("Could not render \(url.lastPathComponent)")
        }
        try png.write(to: url, options: .atomic)
    }

    private struct SnapshotFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

// MARK: - Creating sessions

enum DesktopSessionCreator {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Codex creation may need several bind polls before its rollout id is
        // available, so this must exceed the ordinary list request timeout.
        configuration.timeoutIntervalForRequest = 60
        return URLSession(configuration: configuration)
    }()

    static func fetchInbox(hostURL: String) async throws -> String {
        guard let url = endpoint(hostURL, path: "/api/dirs") else {
            throw CreationError.message("bad host URL")
        }
        let (data, response) = try await session.data(for: DesktopAPI.request(url))
        try validate(response, data: data)
        let inbox = try JSONDecoder().decode(DesktopDirsResponse.self, from: data).inbox
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inbox.isEmpty else { throw CreationError.message("host returned an empty Inbox") }
        return inbox
    }

    static func handoffRequest(hostURL: String, sessionId: String, agent: String) throws -> URLRequest {
        guard let url = endpoint(hostURL, path: "/api/sessions/handoff") else { throw CreationError.message("bad host URL") }
        var request = DesktopAPI.request(url, method: "POST")
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Deliberately omit model: desktop follows the target CLI's own default.
        request.httpBody = try JSONSerialization.data(withJSONObject: ["sessionId": sessionId, "agent": agent])
        return request
    }

    static func switchTool(item: SessionItem, host: HostState, agent: String) async throws -> SessionItem {
        guard let sourceId = item.session.sessionId else { throw CreationError.message("source session has no id") }
        let request = try handoffRequest(hostURL: item.hostURL, sessionId: sourceId, agent: agent)
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data)
        let created = try JSONDecoder().decode(DesktopNewSessionResponse.self, from: data)
        guard created.ok != false, created.agent == agent,
              let id = created.sessionId, !id.isEmpty, id != sourceId else {
            throw CreationError.message("host did not return the selected tool's session")
        }
        return try createdItem(response: created, plan: DesktopNewSessionPlan(
            hostURL: item.hostURL, cwd: item.session.cwd ?? "", agent: agent, model: ""
        ), host: host)
    }

    static func forkRequest(item: SessionItem) throws -> URLRequest {
        guard item.canFork, let sourceId = item.session.sessionId else {
            throw CreationError.message("source session cannot be forked")
        }
        guard let url = endpoint(item.hostURL, path: "/api/sessions/fork") else {
            throw CreationError.message("bad host URL")
        }
        var request = DesktopAPI.request(url, method: "POST")
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["sessionId": sourceId])
        return request
    }

    static func fork(item: SessionItem, host: HostState) async throws -> SessionItem {
        let request = try forkRequest(item: item)
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data)
        let created = try JSONDecoder().decode(DesktopNewSessionResponse.self, from: data)
        guard created.ok != false, created.agent == item.session.agent,
              created.sessionId != item.session.sessionId else {
            throw CreationError.message("host did not return a separate branch")
        }
        return try createdItem(response: created, plan: DesktopNewSessionPlan(
            hostURL: item.hostURL, cwd: item.session.cwd ?? "",
            agent: item.session.agent, model: item.session.model ?? ""
        ), host: host)
    }

    static func create(plan: DesktopNewSessionPlan, host: HostState) async throws -> SessionItem {
        let request = try newSessionRequest(plan: plan)
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data)
        let created = try JSONDecoder().decode(DesktopNewSessionResponse.self, from: data)
        if created.ok == false { throw CreationError.message("host returned ok=false") }
        return try createdItem(response: created, plan: plan, host: host)
    }

    /// Internal request seam used by the headless feature suite.
    static func newSessionRequest(plan: DesktopNewSessionPlan) throws -> URLRequest {
        guard let url = endpoint(plan.hostURL, path: "/api/sessions/new") else {
            throw CreationError.message("bad host URL")
        }
        var request = DesktopAPI.request(url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "cwd": plan.cwd,
            "prompt": "",
            "agent": plan.agent,
            "model": plan.model,
        ])
        return request
    }

    /// Convert the API response into the existing opener's input rather than
    /// growing a second local/remote iTerm attachment implementation.
    static func createdItem(
        response: DesktopNewSessionResponse,
        plan: DesktopNewSessionPlan,
        host: HostState
    ) throws -> SessionItem {
        guard let tmuxName = response.tmuxName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tmuxName.isEmpty else {
            throw CreationError.message("host created no tmux session")
        }
        let cwd = response.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCwd = (cwd?.isEmpty == false ? cwd : nil) ?? plan.cwd
        let project = (resolvedCwd as NSString).lastPathComponent
        return SessionItem(
            session: APISession(
                agent: response.agent ?? plan.agent,
                pid: -1,
                cwd: resolvedCwd,
                project: project.isEmpty ? resolvedCwd : project,
                title: "New session",
                sessionId: response.sessionId,
                busy: false,
                lastActivityAt: Date().timeIntervalSince1970 * 1000,
                tmuxName: tmuxName,
                model: plan.model,
                status: nil,
                lastUserText: nil
            ),
            hostURL: host.url,
            hostId: host.info?.hostId ?? host.url,
            hostLabel: host.label,
            hostIsLocal: host.isLocal,
            hostSSHTarget: host.sshTarget,
            hostRemoteTransport: host.remoteTransport
        )
    }

    private static func endpoint(_ baseURL: String, path: String) -> URL? {
        URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path)
    }

    private static func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = decoded?["error"] as? String
            throw CreationError.message(message ?? "HTTP \(http.statusCode)")
        }
    }

    private enum CreationError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let message): return message }
        }
    }
}

// MARK: - Opening sessions in iTerm2

enum Opener {
    // Absolute paths so the command survives tmux's non-login `sh -c` env.
    // The last-resort literals only keep the command's shape when nothing is
    // installed; `resumeLocally` refuses a missing agent binary up front.
    static let tmux = resolve("tmux") ?? "/opt/homebrew/bin/tmux"
    static let claude = resolve("claude") ?? "/opt/homebrew/bin/claude"
    /// `~/.bun/bin` first: one codex per Mac, and it is the bun copy codex's
    /// own updater writes (the Homebrew copy was uninstalled 2026-09-06). It is
    /// also first on the interactive PATH, so this matches what `cx` runs.
    static let codex = resolve("codex", preferring: [home + "/.bun/bin"]) ?? "/opt/homebrew/bin/codex"

    /// Local mosh, when installed — nil means remote attach falls back to ssh.
    /// mosh is preferred because it survives IP changes, sleep, and packet
    /// loss, so an attached window outlives roaming between networks the way
    /// ssh's single long-lived TCP stream can't. Same transport as the
    /// `air`/`pro` aliases in ~/.zshrc.
    static let mosh: String? = resolve("mosh")

    /// `scripts/mosh-bridged`, when on the login PATH (~/.local/bin symlink) —
    /// mosh whose datagrams ride inside `ssh <alias>`, for hosts that are only
    /// reachable over a TCP path (Cloudflare Access). Same CLI shape as mosh, so
    /// `remoteAttachCommand` does not care which of the two it got.
    static let moshBridged: String? = resolve("mosh-bridged")

    /// Badge text for a remote row: which transport its window will use.
    static func remoteTransportLabel(for item: SessionItem) -> String {
        remoteTransportLabel(for: item, availableMoshPath: mosh, availableMoshBridgedPath: moshBridged)
    }

    static func remoteTransportLabel(
        for item: SessionItem, availableMoshPath: String?, availableMoshBridgedPath: String?
    ) -> String {
        transportPath(for: item, availableMoshPath: availableMoshPath,
                      availableMoshBridgedPath: availableMoshBridgedPath) == nil ? "ssh" : "mosh"
    }

    /// The mosh-flavoured binary to run for this row, or nil for plain ssh.
    static func transportPath(
        for item: SessionItem, availableMoshPath: String?, availableMoshBridgedPath: String?
    ) -> String? {
        switch item.hostRemoteTransport {
        case .ssh: return nil
        case .moshBridged: return availableMoshBridgedPath
        case .automatic: return availableMoshPath
        }
    }

    /// Resolving the transports spawns a login zsh each, so warm the lazy
    /// statics off the main thread — otherwise the first list render blocks.
    static func warmTransportProbe() {
        Task.detached(priority: .utility) { _ = mosh; _ = moshBridged }
    }

    /// PATH prefix for anything we run on the far side. Both transports land
    /// the remote command in sshd's non-interactive env, whose PATH is
    /// /usr/bin:/bin:/usr/sbin:/sbin with no Homebrew — so a bare `tmux` or
    /// `mosh-server` is simply not found.
    private static let remotePATH = "/opt/homebrew/bin:/usr/local/bin:$PATH"

    /// `--server` value for mosh. mosh hands this to the remote *login shell*,
    /// so a PATH prefix works and is strictly better than the hardcoded
    /// /opt/homebrew/bin/mosh-server the shell aliases use: it also resolves
    /// on Intel Homebrew hosts, where it lives in /usr/local/bin.
    private static let remoteMoshServer = "PATH=\(remotePATH) exec mosh-server"

    private static let home = NSHomeDirectory()

    /// Where tools live when the login shell can't see them. The login shell
    /// alone is not enough: a Finder-launched app starts with
    /// PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin, and `zsh -l` adds
    /// neither Homebrew nor ~/.bun/bin — both come from ~/.zshrc, which a
    /// non-interactive shell never reads. Measured 2026-09-27 in the app's own
    /// env: `command -v` found none of tmux/claude/codex/mosh, so each came
    /// from a hardcoded /opt/homebrew/bin fallback — and resuming a Codex
    /// session died instantly once codex no longer lived there.
    static let knownToolDirs = [
        "/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.bun/bin",
    ]

    /// Absolute path to `tool`, or nil when it is installed nowhere we look.
    private static func resolve(_ tool: String, preferring preferredDirs: [String] = []) -> String? {
        pickExecutable(tool, preferredDirs: preferredDirs, shellAnswer: loginShellLookup(tool),
                       knownDirs: knownToolDirs, isExecutable: FileManager.default.isExecutableFile(atPath:))
    }

    /// Pure resolution order, shared with the headless tests: an install in
    /// `preferredDirs`, then the login shell's answer, then `knownDirs`. The
    /// shell's answer must be an absolute, executable path — `command -v`
    /// prints an alias or function by name.
    static func pickExecutable(
        _ tool: String, preferredDirs: [String], shellAnswer: String?, knownDirs: [String],
        isExecutable: (String) -> Bool
    ) -> String? {
        let preferred = preferredDirs.map { "\($0)/\(tool)" }
        let shell = shellAnswer.map { [$0] } ?? []
        let known = knownDirs.map { "\($0)/\(tool)" }
        return (preferred + shell + known).first { $0.hasPrefix("/") && isExecutable($0) }
    }

    private static func loginShellLookup(_ tool: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v \(tool)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return out.isEmpty ? nil : out
    }

    /// Open the session: attach when it's a local tmux session, ssh-attach
    /// when it's a remote tmux session, otherwise resume locally.
    /// Returns an error message, or nil on success.
    static func open(_ item: SessionItem) -> String? {
        let s = item.session
        if let name = s.tmuxName, !name.isEmpty {
            switch DesktopITerm.focus(item) {
            case .focused: return nil
            case .failed(let message): return message
            case .notFound: break
            }
        }
        if item.hostIsLocal, let name = s.tmuxName {
            return runInNewITermWindow(attachCommand(tmuxCommand: shq(tmux), tmuxName: name))
        }
        if !item.hostIsLocal, let name = s.tmuxName {
            guard let target = item.hostSSHTarget else {
                return "This host has no SSH target configured and no URL host to derive one from."
            }
            return runInNewITermWindow(
                remoteAttachCommand(
                    sshTarget: target,
                    tmuxName: name,
                    moshPath: transportPath(for: item, availableMoshPath: mosh,
                                            availableMoshBridgedPath: moshBridged),
                    trackTerminal: true
                )
            )
        }
        guard item.opensByResume else {
            return "This session is already running outside tmux, so lfg cannot attach to it."
        }
        return resumeLocally(item, attachIfLive: true)
    }

    enum LocalResumePlan {
        case resume
        case attach(SessionItem)
        case takeOver(SessionItem)
        case refuse(String)
    }

    /// What a local resume does with the live check's answer. A click attaches
    /// to a session live anywhere. "Resume locally" means THIS Mac: an idle
    /// session live on another host is taken over (stopped there, resumed
    /// here) — "live" there is often just codex parked at an empty prompt in
    /// its pane (2026-09-28, "Sidewalk approach video", idle since 00:09).
    /// A busy one is refused: stopping it would cut its turn off mid-flight.
    static func localResumePlan(_ check: ResumeCheck, attachIfLive: Bool) -> LocalResumePlan {
        switch check {
        case .resume:
            return .resume
        case .attach(let live) where attachIfLive || live.hostIsLocal:
            return .attach(live)
        case .attach(let live) where live.session.busy:
            return .refuse("This session is working on \(live.hostLabel) right now. Let the turn finish (or stop it "
                + "there), then resume it here. Click the row to watch it where it runs.")
        case .attach(let live):
            return .takeOver(live)
        case .runningOutsideTmux(let hostLabel):
            return .refuse("This session is still running on \(hostLabel), outside tmux, so lfg can't stop or attach "
                + "to it. Continue it there.")
        case .heldByUnreachableHost(let minutesAgo):
            return .refuse("Another machine was running this session \(minutesAgo) min ago and isn't answering, "
                + "so lfg can't tell whether it still is. Resuming here would give the session two writers. "
                + "Open it from that machine, or try again once it's reachable.")
        }
    }

    /// `POST /api/sessions/<id>/close` on the owning host — the same call
    /// "End session" makes. nil on success, otherwise the host's reason.
    private static func closeRemotely(hostURL: String, sessionId: String) -> String? {
        guard let url = URL(string: hostURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                            + "/api/sessions/\(sessionId)/close") else { return "bad host URL" }
        let session = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 20
            return c
        }())
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var failure: String? = "no response"
        session.dataTask(with: DesktopAPI.request(url, method: "POST")) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) {
                failure = nil
            } else {
                let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                failure = (body?["error"] as? String) ?? error?.localizedDescription ?? "HTTP \(status)"
            }
            done.signal()
        }.resume()
        done.wait()
        return failure
    }

    // MARK: Is a "closed" row really closed?
    //
    // `closed` only ever means "closed on the host that listed it". A host's
    // server hides a synced transcript while its lease is fresh (90s), but the
    // lease reaches the other Mac by Syncthing, minutes late — so the Pro lists
    // an Air session that is running right now as closed. The list drops that
    // phantom only while the owning host answers the same refresh, and the Air's
    // tunnel regularly doesn't (2026-09-27: /api/sessions 0.5–5.7s through
    // Cloudflare, so ~1 refresh in 4 lost the Air). Clicking the phantom then
    // resumed on the Pro: a second writer on a live thread. So the resume path
    // asks every host itself, at click time, before starting anything.

    struct HostSnapshot {
        let entry: Config.HostEntry
        let info: HostInfoResponse?
        /// nil when the host didn't answer.
        let sessions: [APISession]?
    }

    struct SyncedLease: Equatable {
        let hostId: String
        let heartbeatAt: Date
        let ended: Bool
    }

    enum ResumeCheck {
        case resume
        case attach(SessionItem)
        case runningOutsideTmux(String)
        case heldByUnreachableHost(minutesAgo: Int)
    }

    /// How long a foreign lease still counts when its host can't be asked.
    /// Generous on purpose: it has to outlast Syncthing's delivery lag, and the
    /// cost of a false positive is a sentence, not a forked session.
    static let unreachableLeaseWindow: TimeInterval = 15 * 60

    /// Pure decision, shared with the headless tests. A host that answered is
    /// believed over the lease; the lease only speaks for a host that didn't.
    static func resumeCheck(
        sessionId: String, snapshots: [HostSnapshot], lease: SyncedLease?, now: Date = Date()
    ) -> ResumeCheck {
        for snap in snapshots {
            guard let live = snap.sessions?.first(where: { $0.sessionId == sessionId && !$0.closed }) else { continue }
            let label = Config.normalizedDisplayName(snap.entry.displayName) ?? snap.info?.hostName ?? snap.entry.url
            guard live.tmuxName != nil else { return .runningOutsideTmux(label) }
            return .attach(SessionItem(
                session: live,
                hostURL: snap.entry.url,
                hostId: snap.info?.hostId ?? snap.entry.url,
                hostLabel: label,
                hostIsLocal: SessionStore.isLocal(url: snap.entry.url, reportedHostName: snap.info?.hostName),
                hostSSHTarget: Config.sshTarget(for: snap.entry),
                hostRemoteTransport: snap.entry.transport))
        }
        guard let lease, !lease.ended else { return .resume }
        let answered = Set(snapshots.filter { $0.sessions != nil }.compactMap { $0.info?.hostId })
        guard !answered.contains(lease.hostId) else { return .resume }
        let age = now.timeIntervalSince(lease.heartbeatAt)
        guard age < unreachableLeaseWindow else { return .resume }
        return .heldByUnreachableHost(minutesAgo: max(0, Int(age / 60)))
    }

    /// The live decision: every host asked now, plus the synced lease.
    static func resumeCheck(sessionId: String) -> ResumeCheck {
        resumeCheck(sessionId: sessionId, snapshots: liveSnapshots(), lease: syncedLease(for: sessionId))
    }

    /// Every configured host's live list, fetched now and in parallel. Blocking
    /// by design — callers are already off the main thread for AppleScript.
    private static func liveSnapshots() -> [HostSnapshot] {
        let entries = Config.loadHosts()
        let session = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 10
            return c
        }())
        func get<T: Decodable>(_ base: String, _ path: String, as: T.Type) -> T? {
            guard let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else {
                return nil
            }
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var out: T?
            session.dataTask(with: DesktopAPI.request(url)) { data, response, _ in
                if let data, (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true {
                    out = try? JSONDecoder().decode(T.self, from: data)
                }
                done.signal()
            }.resume()
            done.wait()
            return out
        }
        let lock = NSLock()
        nonisolated(unsafe) var snapshots = [HostSnapshot?](repeating: nil, count: entries.count)
        DispatchQueue.concurrentPerform(iterations: entries.count) { i in
            let entry = entries[i]
            let info = get(entry.url, "/api/info", as: HostInfoResponse.self)
            let sessions = info == nil ? nil : get(entry.url, "/api/sessions", as: SessionsResponse.self)?.sessions
            lock.lock(); snapshots[i] = HostSnapshot(entry: entry, info: info, sessions: sessions); lock.unlock()
        }
        return snapshots.compactMap { $0 }
    }

    /// The session's shared lease, which lives beside its transcript in the
    /// synced tree: `~/.claude/projects/<slug>/<id>.lease.json` or
    /// `~/.codex/sessions/<y>/<m>/<d>/<id>.lease.json` (src/leases.ts).
    private static func syncedLease(for sessionId: String) -> SyncedLease? {
        let fm = FileManager.default
        let name = "\(sessionId).lease.json"
        for dir in transcriptDirs() {
            guard let data = fm.contents(atPath: "\(dir)/\(name)"),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let hostId = json["hostId"] as? String,
                  let heartbeat = json["heartbeatAt"] as? Double else { continue }
            return SyncedLease(hostId: hostId, heartbeatAt: Date(timeIntervalSince1970: heartbeat / 1000),
                               ended: json["state"] as? String == "ended")
        }
        return nil
    }

    static func canResume(agent: String) -> Bool {
        agent == "claude" || agent == "codex"
    }

    /// Pure command selection shared by the opener and headless regression
    /// tests. Claude-family transcripts use Claude Code's flag; Codex rollouts
    /// use Codex's native id-stable resume subcommand.
    static func resumeAgentCommand(agent: String, sessionId: String) -> String? {
        switch agent {
        case "claude":
            return "\(shq(claude)) --dangerously-skip-permissions --resume \(shq(sessionId))"
        case "codex":
            return "\(shq(codex)) --sandbox danger-full-access --ask-for-approval never "
                + "--dangerously-bypass-hook-trust resume \(shq(sessionId))"
        default:
            return nil
        }
    }

    /// Every local resume goes through here — a row click (`attachIfLive`:
    /// a session live in tmux somewhere is attached instead) and the
    /// "Resume locally" menu item (an idle session live elsewhere is taken
    /// over: stopped there, then resumed here — see `localResumePlan`).
    static func resumeLocally(_ item: SessionItem, attachIfLive: Bool = false) -> String? {
        let s = item.session
        guard let id = s.sessionId else {
            return "This session has no session id yet — nothing to resume."
        }
        guard let inner = resumeAgentCommand(agent: s.agent, sessionId: id) else {
            return "Only Claude and Codex sessions can be resumed across machines (this is \(s.agent))."
        }
        var remoteActivityMs = item.hostIsLocal ? nil : s.lastActivityAt
        var stoppedOn: String?
        switch localResumePlan(resumeCheck(sessionId: id), attachIfLive: attachIfLive) {
        case .resume:
            break
        case .attach(let live):
            return open(live) // has a tmuxName, so this attaches — never resumes again
        case .refuse(let reason):
            return reason
        case .takeOver(let live):
            if let error = closeRemotely(hostURL: live.hostURL, sessionId: id) {
                return "Couldn't stop this session on \(live.hostLabel) to move it here: \(error)"
            }
            stoppedOn = live.hostLabel
            remoteActivityMs = live.session.lastActivityAt
            // Usually already current (the idle session wrote its last turn
            // long ago); otherwise give Syncthing a moment before refusing.
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline,
                  transcriptLag(localModified: localTranscript(for: id).flatMap(modificationDate),
                                remoteLastActivityMs: remoteActivityMs) != nil {
                Thread.sleep(forTimeInterval: 1)
            }
        }
        // The other Mac's last turns reach this one by Syncthing, which lags
        // tens of minutes on a hot 70 MB rollout (2026-09-27: 22:33 here vs
        // 23:01 on the Air). Resuming the old copy continues from an old point,
        // and Syncthing then files the two histories as a conflict.
        let local = localTranscript(for: id)
        if let lag = transcriptLag(localModified: local.flatMap(modificationDate),
                                   remoteLastActivityMs: remoteActivityMs) {
            let stopped = stoppedOn.map { "Stopped it on \($0) so it can move here, but " } ?? ""
            return lag.isInfinite
                ? stopped + "this session's transcript hasn't reached this Mac yet. Try again once Syncthing catches up."
                : stopped + "this Mac's copy of the transcript is \(max(1, Int(lag / 60))) min behind \(stoppedOn ?? item.hostLabel)'s — "
                    + "Syncthing hasn't delivered the latest turns yet. Resuming now would continue from an older "
                    + "point and fork the thread. Try again once it catches up."
        }
        // A missing binary kills the pane at once, tmux exits 0, and the
        // window vanishes with nothing to read — so say it here instead.
        let binary = s.agent == "codex" ? codex : claude
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            return "\(s.agent) isn't installed on this Mac — looked in "
                + (knownToolDirs + ["the login shell's PATH"]).joined(separator: ", ") + "."
        }
        var cwd = s.cwd ?? NSHomeDirectory()
        if !FileManager.default.fileExists(atPath: cwd) {
            return "The session's directory doesn't exist on this machine:\n\(cwd)"
        }
        cwd = (cwd as NSString).standardizingPath
        let tmuxName = "lfgd-\(id.prefix(8))"
        // -A: if we already opened this one, attach instead of erroring.
        let cmd = "\(shq(tmux)) new-session -A -s \(shq(tmuxName)) -c \(shq(cwd)) \(shq(inner))"
        return runInNewITermWindow(cmd)
    }

    /// PATH for everything a window runs (exported by `holdOnFailure`). iTerm
    /// starts window commands with the Finder PATH (/usr/bin:/bin:/usr/sbin:
    /// /sbin:/usr/local/bin), and tmux gives a new session its creating
    /// client's PATH — it even overrides `new-session -e PATH=…`. So a resumed
    /// `~/.bun/bin/codex`, a `#!/usr/bin/env node` script, couldn't find node
    /// and died before printing anything (2026-09-27: `env: node: No such file
    /// or directory`, exit 127). An agent that did start would be missing git,
    /// rg, bun and gh as well.
    static let agentPATH = ([home + "/.bun/bin", home + "/.local/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin"]
        + ["/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")

    /// Seconds this Mac's transcript trails the owning host's last activity,
    /// `.infinity` when there is no local copy at all, nil when it's current
    /// (or there's nothing to compare against). A minute of slack covers clock
    /// skew and the write that lands just after the activity stamp.
    static func transcriptLag(localModified: Date?, remoteLastActivityMs: Double?) -> TimeInterval? {
        guard let remoteLastActivityMs else { return nil }
        guard let localModified else { return .infinity }
        let lag = remoteLastActivityMs / 1000 - localModified.timeIntervalSince1970
        return lag > 60 ? lag : nil
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// The session's transcript on this Mac: `~/.claude/projects/<slug>/<id>.jsonl`
    /// or `~/.codex/sessions/<y>/<m>/<d>/rollout-<ts>-<id>.jsonl`.
    private static func localTranscript(for sessionId: String) -> URL? {
        let fm = FileManager.default
        for dir in transcriptDirs() {
            let claude = URL(fileURLWithPath: "\(dir)/\(sessionId).jsonl")
            if fm.fileExists(atPath: claude.path) { return claude }
            let names = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            if let rollout = names.first(where: { $0.hasPrefix("rollout-") && $0.hasSuffix("-\(sessionId).jsonl") }) {
                return URL(fileURLWithPath: "\(dir)/\(rollout)")
            }
        }
        return nil
    }

    /// Every directory a transcript (and its lease) can live in.
    private static func transcriptDirs() -> [String] {
        let fm = FileManager.default
        func subdirs(_ path: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: path)) ?? []).map { "\(path)/\($0)" }
        }
        return subdirs(home + "/.claude/projects")
            + subdirs(home + "/.codex/sessions").flatMap(subdirs).flatMap(subdirs)
    }

    /// tmux invocation that attaches to `tmuxName` after handing the window's
    /// size back to the attaching client.
    ///
    /// The `set-option` is load-bearing, not hygiene. The server's journal pump
    /// holds detached panes at 120x200 (`ensurePaneRows` in src/tmux.ts) so a
    /// question's preamble is still on screen when it scrapes, and it does that
    /// with `resize-window` — which, per tmux(1), "will automatically set
    /// window-size to manual in the window options". Nothing ever sets it back,
    /// so the window stops following clients *permanently*: attaching shows a
    /// fixed 120-col window inside your terminal, and long lines run off the
    /// right edge instead of wrapping at your width. Measured on tmux 3.6b —
    /// a 90x30 client attaching to such a session left the window at 120x200;
    /// with the flip it became 90x29.
    ///
    /// Self-healing in both directions, so pane capture is not sacrificed: on
    /// detach the window keeps this client's (short) size, so the pump's next
    /// tick sees rows < 200, restores 120x200 and re-stamps `manual`. Manual
    /// while detached, latest while a human is looking.
    ///
    /// `tmuxCommand` is the already-quoted invocation prefix — a local absolute
    /// path, or a PATH-prefixed `exec tmux` for the far side. The `;` separating
    /// the two tmux commands is passed as its own SINGLE-QUOTED argument: iTerm
    /// tokenizes the command line itself with no shell in the loop, so a
    /// shell-style `\;` would reach tmux as a literal backslash.
    static func attachCommand(tmuxCommand: String, tmuxName: String) -> String {
        let target = shq(tmuxName)
        return "\(tmuxCommand) set-option -w -t \(target) window-size latest "
            + "\(shq(";")) attach-session -t \(target)"
    }

    /// Attach to a tmux session on another host, over mosh (or `mosh-bridged`,
    /// which takes the same flags) when `moshPath` is set and plain ssh otherwise.
    ///
    /// The two transports need the remote command shaped differently: ssh runs
    /// it through the remote login shell, but mosh `exec`s its `--` argv
    /// directly with NO shell in the loop — so `mosh host -- tmux attach`
    /// (what the `airt`/`prot` aliases do) dies instantly with tmux unfound.
    /// Hence the explicit `/bin/sh -c`.
    static func remoteAttachCommand(sshTarget: String, tmuxName: String, moshPath: String?, trackTerminal: Bool = false) -> String {
        let marker = trackTerminal ? " LFG_ITERM_SESSION_ID=LFG_TERMINAL_ID_PLACEHOLDER" : ""
        let attach = attachCommand(tmuxCommand: "PATH=\(remotePATH)\(marker) exec tmux", tmuxName: tmuxName)
        // This expansion is local, before ssh/mosh carries the command across.
        // iTerm's ID is constrained to its documented GUID/termid character set.
        let quotedAttach = shq(attach).replacingOccurrences(of: "LFG_TERMINAL_ID_PLACEHOLDER",
            with: "'\"${lfg_terminal_id:-}\"'")
        guard let moshPath else {
            return "ssh -t -o ConnectTimeout=5 \(shq(sshTarget)) \(quotedAttach)"
        }
        // ConnectTimeout rides along via --ssh so a dead host fails fast the
        // same way the ssh path does.
        return [
            shq(moshPath),
            shq("--server=\(remoteMoshServer)"),
            shq("--ssh=ssh -o ConnectTimeout=5"),
            shq(sshTarget),
            "--",
            "/bin/sh",
            "-c",
            quotedAttach,
        ].joined(separator: " ")
    }

    /// The script a window runs: the command, then a hold on failure.
    ///
    /// iTerm's default profile closes the session the moment its command
    /// exits, and `create window … command` then hands AppleScript
    /// `missing value` — so a command that died instantly (stale tmux session,
    /// unreachable host, a Cloudflare tunnel refusing the ssh handshake) took
    /// its own error message with it, and all anyone ever saw was
    /// "Can't get bounds of missing value". On a non-zero exit this prints the
    /// status and waits for Return, leaving the real reason readable.
    ///
    /// The `stty sane` / `tput rmcup` before the prompt are load-bearing: a
    /// mosh-client that dies abnormally (carrier never came up) leaves the tty
    /// raw with VMIN=0 and on the alternate screen, so a plain `read` returns
    /// EOF at once and the window closes anyway — measured 2026-09-16 with a
    /// simulated `stty raw min 0 time 0`: the plain hold vanished, this held.
    ///
    /// `rm -f "$0"` first: sh already holds the file open, so the script cleans
    /// up after itself without racing its own execution. Then a real PATH —
    /// see `agentPATH`.
    static func holdOnFailure(_ command: String) -> String {
        """
        rm -f "$0"
        export PATH=\(shq(agentPATH))
        lfg_terminal_id=${ITERM_SESSION_ID:-}
        case "$lfg_terminal_id" in *[!a-zA-Z0-9:.-]*) lfg_terminal_id= ;; esac
        \(command)
        s=$?
        if [ $s -ne 0 ]; then
          stty sane </dev/tty 2>/dev/null; tput rmcup 2>/dev/null
          printf '\\n[lfg] command exited with status %s. Press Return to close this window.\\n' $s
          read _ </dev/tty
        fi

        """
    }

    /// Single-quote a string for zsh.
    static func shq(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Escape for embedding inside an AppleScript double-quoted string.
    static func asq(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Run an AppleScript via `osascript` (thread-safe, unlike NSAppleScript).
    /// Returns (stdout, errorMessage).
    static func runAppleScript(_ script: String) -> (out: String, err: String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do { try p.run() } catch {
            return ("", "couldn't launch osascript: \(error.localizedDescription)")
        }
        p.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (out, p.terminationStatus == 0 ? nil : (err.isEmpty ? "osascript failed" : err))
    }

    /// What the open script returns when iTerm hands back no window at all.
    private static let vanishedMarker = "lfg:window-vanished"

    /// Write `shellCommand` (wrapped in `holdOnFailure`) to a throwaway script
    /// and return the one-word-plus-path line iTerm is handed.
    ///
    /// Why a file: iTerm's `command` parameter is split by iTerm's own
    /// tokenizer, not a shell, and it does not honour a backslash-escaped quote
    /// inside a double-quoted word. The old one-liner nested the remote
    /// command's quotes a level deeper (`/bin/sh -c "… -c \"PATH=… exec tmux …\""`)
    /// and iTerm cut it at the first space: the far side ran `sh -c 'PATH=…'`,
    /// exited 0, and the window closed with nothing to read — every remote
    /// attach from 2026-09-16 on (argv dumped through a real iTerm 3.7.0 on
    /// 2026-09-27). A path is the only thing iTerm has to tokenize now; the
    /// command itself is parsed by sh, like any shell command.
    static func windowLaunch(_ shellCommand: String, directory: URL = FileManager.default.temporaryDirectory) throws -> String {
        let script = directory.appendingPathComponent("lfg-window-\(UUID().uuidString).sh")
        try holdOnFailure(shellCommand).write(to: script, atomically: true, encoding: .utf8)
        return "/bin/sh \(shq(script.path))"
    }

    static func runInNewITermWindow(_ shellCommand: String) -> String? {
        // Launch via the profile `command` parameter, NOT create-then-`write text`:
        // written text races the shell's startup and zsh's line-editor init can
        // swallow it (the window opens to a bare prompt and nothing runs).
        //
        // `holdOnFailure` keeps a failing command's window (and its error text)
        // on screen; the `missing value` check below is the backstop for the
        // cases it can't cover (iTerm still launching, a profile that closes
        // windows regardless), so the user gets a sentence instead of
        // "Can't get bounds of missing value".
        let launch: String
        do { launch = try windowLaunch(shellCommand) } catch {
            return "Couldn't write the window's launch script: \(error.localizedDescription)"
        }
        let script = """
        tell application "iTerm"
            activate
            set w to (create window with default profile command "\(asq(launch))")
            if w is missing value then return "\(vanishedMarker)"
            set b to bounds of w
            return (id of w as string) & "," & (item 1 of b) & "," & (item 2 of b) & "," & (item 3 of b) & "," & (item 4 of b)
        end tell
        """
        let (out, err) = runAppleScript(script)
        if let err { return "iTerm2 scripting failed: \(err)" }
        if out == vanishedMarker {
            return "iTerm2 closed the new window as soon as it opened — the command exited immediately.\n"
                + "Run it by hand to see why:\n\(shellCommand)"
        }
        stretchToFullDesktopHeight(out)
        // Creating/resizing a window via AppleScript does not guarantee it
        // remains frontmost when the action began in LFG's context menu.
        // Activate after all window work, so the returned tmux is ready for
        // input without the user selecting the new session again.
        let (_, focusError) = runAppleScript("tell application \"iTerm\" to activate")
        if let focusError {
            return "iTerm2 opened the session but couldn't bring its window forward: \(focusError)"
        }
        return nil
    }

    /// Resize the just-created iTerm2 window so it spans the full visible
    /// height of the desktop (screen) it opened on. `result` is
    /// "windowId,x1,y1,x2,y2" (top-left-origin coords).
    private static func stretchToFullDesktopHeight(_ result: String) {
        let parts = result.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 5 else { return }
        let windowId = parts[0]
        let x1 = CGFloat(parts[1])
        let y1 = CGFloat(parts[2])
        let x2 = CGFloat(parts[3])
        let y2 = CGFloat(parts[4])

        // AppleScript bounds use a top-left origin on the main screen with y
        // increasing downward; NSScreen frames use a bottom-left origin with y
        // increasing upward. Convert via the main screen's height.
        guard let mainScreen = NSScreen.screens.first else { return }
        let mainH = mainScreen.frame.height
        let midX = (x1 + x2) / 2
        let midY = (y1 + y2) / 2

        let screen = NSScreen.screens.first { s in
            let f = s.frame
            let top = mainH - (f.origin.y + f.height)
            let bottom = mainH - f.origin.y
            return midX >= f.origin.x && midX < f.origin.x + f.width
                && midY >= top && midY < bottom
        } ?? mainScreen

        // Full visible height (menu bar / Dock excluded) of that screen.
        let vf = screen.visibleFrame
        let top = Int(mainH - (vf.origin.y + vf.height))
        let bottom = Int(mainH - vf.origin.y)
        let script = """
        tell application "iTerm"
            set bounds of window id \(windowId) to {\(Int(x1)), \(top), \(Int(x2)), \(bottom)}
        end tell
        """
        _ = runAppleScript(script)
    }
}

// MARK: - UI

enum GroupMode: String, CaseIterable, Identifiable {
    case status, directory
    var id: String { rawValue }
    var title: String {
        switch self {
        case .status: return "Status"
        case .directory: return "Directory"
        }
    }
    /// Stands in for the segmented control when the window is too narrow to
    /// spell both modes out.
    var symbol: String {
        switch self {
        case .status: return "circle.grid.2x2"
        case .directory: return "folder"
        }
    }
}

struct SessionRow: View {
    let item: SessionItem
    let showHost: Bool
    let isMoving: Bool
    var compact = false

    private var session: APISession { item.session }

    private var dotColor: Color {
        switch item.status {
        case .needsInput: return .orange
        case .working: return .green
        case .paused: return .red
        case .idle, .closed: return Color.secondary.opacity(0.35)
        }
    }

    var body: some View {
        HStack(spacing: compact ? 6 : 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(compact ? 2 : 1)
                HStack(spacing: 6) {
                    Text(session.project)
                    if let model = session.model { Text("· \(model)") }
                    Text("· \(session.agent)")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            if !compact, showHost || !item.hostIsLocal {
                badge(item.hostLabel, color: item.hostIsLocal ? .secondary : .purple)
            }
            if !compact, item.hostIsLocal, session.tmuxName != nil {
                badge("tmux", color: .blue)
            } else if !compact, !item.hostIsLocal, session.tmuxName != nil {
                badge(Opener.remoteTransportLabel(for: item), color: .green)
            } else if !compact, item.opensByResume {
                badge("resume", color: .orange)
            }
            if isMoving {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("moving…")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            }
            if !compact {
                Image(systemName: "arrow.up.forward.square")
                    .foregroundStyle(item.canOpen && !isMoving ? Color.accentColor : Color.secondary.opacity(0.3))
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .opacity(item.canOpen && !isMoving ? 1 : 0.5)
        .help(compact ? "\(session.title)\n\(item.hostLabel) · \(session.model ?? session.agent)" : "")
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

struct MenuBarSessionRow: View {
    let item: SessionItem
    let showHost: Bool
    let action: () -> Void

    private var statusColor: Color {
        switch item.status {
        case .needsInput: return .orange
        case .paused: return .red
        case .working: return .green
        case .idle, .closed: return Color.secondary.opacity(0.35)
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.session.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(item.session.project)
                        if let model = item.session.model {
                            Text("·")
                            Text(model)
                        }
                        if showHost || !item.hostIsLocal {
                            Text("·")
                            Text(item.hostLabel)
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(item.canOpen ? Color.accentColor : Color.secondary.opacity(0.35))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!item.canOpen)
        .opacity(item.canOpen ? 1 : 0.55)
        .accessibilityIdentifier("menu_bar_session_\(item.id)")
        .id("\(item.id):\(item.status.rawValue):\(item.hostOffline)")
    }
}

struct MenuBarQuickAccessView: View {
    @EnvironmentObject private var store: SessionStore
    @Environment(\.openWindow) private var openWindow
    @State private var alertMessage: String?
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    private let snapshotMode: Bool

    init(snapshotMode: Bool = false) {
        self.snapshotMode = snapshotMode
    }

    private var projection: MenuBarSessionProjection {
        MenuBarSessionProjection(items: store.items, query: searchText)
    }

    private var hasSearchQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var connectionColor: Color {
        switch store.connectionStatus {
        case .connected: return .green
        case .connecting: return .orange
        case .offline: return .red
        }
    }

    private var connectionSummary: String {
        let status = store.connectionStatus.label
        let actionable = projection.needsInputCount
        if actionable > 0 {
            return "\(status) · \(actionable) need\(actionable == 1 ? "s" : "") input"
        }
        if projection.runningCount > 0 {
            return "\(status) · \(projection.runningCount) running"
        }
        return status
    }

    private var sessionContentHeight: CGFloat {
        guard !store.items.isEmpty else { return 104 }
        let visibleRows = projection.needsInput.count + projection.running.count + projection.recent.count
        let visibleSections = [
            projection.needsInputCount,
            projection.runningCount,
            projection.recentCount,
        ].filter { $0 > 0 }.count
        let overflowLines = [
            projection.needsInputCount > projection.needsInput.count,
            projection.runningCount > projection.running.count,
            projection.recentCount > projection.recent.count,
        ].filter { $0 }.count
        let ideal = CGFloat(visibleRows * 49 + visibleSections * 23 + overflowLines * 18 + 20)
        return min(380, max(104, ideal))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("lfg")
                        .font(.system(size: 15, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(connectionColor)
                            .frame(width: 6, height: 6)
                        Text(connectionSummary)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if snapshotMode {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                } else {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        if store.refreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.refreshing)
                    .help("Refresh sessions")
                    .accessibilityIdentifier("menu_bar_refresh_button")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)

                if snapshotMode {
                    Text("Search sessions")
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Search sessions", text: $searchText)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .accessibilityIdentifier("menu_bar_search_field")
                }

                if hasSearchQuery {
                    Button {
                        searchText = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                    .accessibilityIdentifier("menu_bar_search_clear_button")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Divider()

            Group {
                if snapshotMode {
                    sessionListContent
                } else {
                    ScrollView {
                        sessionListContent
                    }
                }
            }
            .frame(height: sessionContentHeight)

            Divider()

            Button {
                store.showingScheduledTasks = false
                openWindow(id: "sessions")
                NSApplication.shared.activate(ignoringOtherApps: true)
            } label: {
                HStack {
                    Image(systemName: "macwindow")
                    Text("Open All Sessions")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("menu_bar_open_all_button")
            Button {
                store.showingScheduledTasks = true
                openWindow(id: "sessions")
                NSApplication.shared.activate(ignoringOtherApps: true)
            } label: {
                Label("Scheduled Tasks", systemImage: "calendar.badge.clock")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 10)
            }.buttonStyle(.plain).accessibilityIdentifier("menu_bar_scheduled_tasks")
        }
        .frame(width: 380)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            if !snapshotMode { await store.refresh() }
        }
        .alert("Can't open session", isPresented: .init(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var sessionListContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if store.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: store.refreshing ? "arrow.clockwise" : "rectangle.stack")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text(store.refreshing ? "Loading sessions…" : "No sessions")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
                .accessibilityIdentifier("menu_bar_empty_state")
            } else if projection.needsInputCount + projection.runningCount + projection.recentCount == 0 {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text("No matching sessions")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
                .accessibilityIdentifier("menu_bar_search_empty_state")
            } else {
                sessionSection(
                    title: "Needs Input",
                    symbol: "exclamationmark.bubble.fill",
                    color: .orange,
                    items: projection.needsInput,
                    total: projection.needsInputCount
                )
                sessionSection(
                    title: "Running",
                    symbol: "bolt.fill",
                    color: .green,
                    items: projection.running,
                    total: projection.runningCount
                )
                sessionSection(
                    title: "Recent",
                    symbol: "clock",
                    color: .secondary,
                    items: projection.recent,
                    total: projection.recentCount
                )
            }
        }
        .padding(10)
    }

    @ViewBuilder
    private func sessionSection(
        title: String,
        symbol: String,
        color: Color,
        items: [SessionItem],
        total: Int
    ) -> some View {
        if total > 0 {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(color)
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(total)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8)

                ForEach(items) { item in
                    MenuBarSessionRow(item: item, showHost: store.multipleHosts) {
                        open(item)
                    }
                }

                if total > items.count {
                    Text("\(total - items.count) more in All Sessions")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 8)
                        .padding(.top, 1)
                }
            }
        }
    }

    private func open(_ item: SessionItem) {
        Task.detached {
            let error = Opener.open(item)
            if let error {
                await MainActor.run { alertMessage = error }
            }
        }
    }
}

/// The directory filter panel: what is hidden, the directories available to
/// hide, and a field for a path or pattern no session has surfaced yet.
///
/// Presented from the toolbar's filter button, NOT from Settings — which
/// directories you want to look at is a display choice that changes with the
/// task, like the grouping control beside it, not configuration you set once.
struct HiddenDirectoriesSettingsView: View {
    @EnvironmentObject private var store: SessionStore
    @State private var draft = ""

    private var addable: [String] {
        store.knownDirectories.filter { !store.hiddenDirs.hides(cwd: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Filter directories")
                .font(.system(size: 13, weight: .semibold))
            Text("Sessions in a hidden directory (and its subdirectories) are kept out of the list, the counts, the menu bar and search — on this Mac only. They keep running, and other clients still show them.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("Hidden").font(.system(size: 12, weight: .semibold))
            if store.hiddenDirs.isEmpty {
                Text("Nothing hidden — every session shows.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(store.hiddenDirs.paths, id: \.self) { dir in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(HiddenDirs.displayName(for: dir))
                                    .font(.system(size: 12, weight: .medium))
                                Text(dir)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.head)
                            }
                            Spacer()
                            Button {
                                store.unhideDirectory(dir)
                            } label: { Image(systemName: "eye") }
                                .buttonStyle(.borderless)
                                .help("Show this directory again")
                                .accessibilityIdentifier("unhide_dir_button_\(dir)")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
                .frame(minHeight: 90)
            }

            if !addable.isEmpty {
                Text("Directories in use").font(.system(size: 12, weight: .semibold))
                List {
                    ForEach(addable, id: \.self) { dir in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(HiddenDirs.displayName(for: dir))
                                    .font(.system(size: 12, weight: .medium))
                                Text(dir)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.head)
                            }
                            Spacer()
                            if let pattern = HiddenDirs.suggestedPattern(for: dir) {
                                Button("Hide all like this") {
                                    store.hideDirectory(pattern)
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 11))
                                .help("Hides \(pattern) — every run of this scratch directory")
                            }
                            Button {
                                store.hideDirectory(dir)
                            } label: { Image(systemName: "eye.slash") }
                                .buttonStyle(.borderless)
                                .help("Hide this directory")
                                .accessibilityIdentifier("hide_dir_button_\(dir)")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
                .frame(minHeight: 110)
            }

            HStack(spacing: 8) {
                TextField("/Users/you/some/dir  or  */scratch-*", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .accessibilityIdentifier("hidden_dir_field")
                    .onSubmit(add)
                Button("Hide") { add() }
                    .disabled(HiddenDirs.normalize(draft) == nil)
                    .accessibilityIdentifier("add_hidden_dir_button")
            }
            Text("An absolute path, or a pattern where * matches anything and ? one character. Use a pattern for directories that change every run, e.g. */gbrain-claude-cli-cwd-* for gbrain autopilot's temp folders.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("Backed by \(Config.hiddenDirsFile.path)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.head)
        }
        // Popover-sized, not settings-window-sized: this is a panel hanging off a
        // toolbar button, so it has no title bar of its own — hence the heading
        // row at the top of `body`.
        .padding(16)
        .frame(width: 420)
    }

    private func add() {
        store.hideDirectory(draft)
        draft = ""
    }
}

struct HostsSettingsView: View {
    @EnvironmentObject private var store: SessionStore
    @State private var configuredHosts: [Config.HostEntry] = Config.loadHosts()
    @State private var newHost = Config.preferredHost.url
    @State private var newSSH = Config.preferredHost.ssh ?? ""
    @State private var validationMessage: String?
    @State private var saveError: String?

    private struct HostRow: Identifiable {
        let index: Int
        let entry: Config.HostEntry
        var id: Int { index }
    }

    private var rows: [HostRow] {
        configuredHosts.enumerated().map { HostRow(index: $0.offset, entry: $0.element) }
    }

    private var trimmedNewHost: String {
        newHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedNewSSH: String {
        newSSH.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var configPath: String {
        Config.hostsFile.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DesktopNotificationSettingsView()
            List {
                ForEach(rows) { row in
                    settingsRow(for: row)
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 220)

            HStack(spacing: 8) {
                TextField("http://host:8766", text: $newHost)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("host_url_field")
                    .onSubmit(addHost)
                TextField("user@host (optional)", text: $newSSH)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("host_ssh_field")
                    .onSubmit(addHost)
                Button("Add") { addHost() }
                    .disabled(trimmedNewHost.isEmpty)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("add_host_button")
            }

            if let message = validationMessage ?? saveError {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }

            Text("Backed by \(configPath)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 560)
        .frame(minHeight: 360)
        .navigationTitle("Hosts")
        .task {
            configuredHosts = Config.loadHosts()
            await store.refresh()
        }
    }

    @ViewBuilder
    private func settingsRow(for row: HostRow) -> some View {
        let state = store.hosts.first { $0.url == row.entry.url }
        let duplicate = store.duplicateHostsByURL[row.entry.url]
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor(state: state, duplicate: duplicate))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.entry.url)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if state?.isLocal == true || duplicate?.isLocal == true {
                        badge("this Mac", color: .blue)
                    }
                }
                TextField(
                    displayNamePlaceholder(state: state, duplicate: duplicate),
                    text: displayNameBinding(for: row.index)
                )
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Display name for \(row.entry.url)")
                    .accessibilityIdentifier("host_display_name_field_\(row.index)")
                    .onSubmit { persist(configuredHosts) }
                Text(detailText(entry: row.entry, state: state, duplicate: duplicate))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(sshDetailText(for: row.entry))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                persist(configuredHosts)
            } label: {
                Image(systemName: "checkmark.circle")
            }
            .buttonStyle(.borderless)
            .help("Save display name")
            .accessibilityLabel("Save display name for \(row.entry.url)")
            .accessibilityIdentifier("save_host_display_name_button_\(row.index)")
            Button {
                removeHost(at: row.index)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Remove host")
            .accessibilityIdentifier("remove_host_button_\(row.index)")
        }
        .padding(.vertical, 3)
    }

    private func statusColor(state: HostState?, duplicate: HostState?) -> Color {
        if state?.error == nil && (state != nil || duplicate != nil) { return .green }
        return .red
    }

    private func detailText(entry: Config.HostEntry, state: HostState?, duplicate: HostState?) -> String {
        if let state {
            if state.error != nil { return "Unreachable" }
            return "\(entry.displayLabel(reportedHostName: state.info?.hostName)) · \(sessionCountText(state.sessions.count))"
        }
        if let duplicate {
            let label = entry.displayLabel(reportedHostName: duplicate.info?.hostName)
            return "Reachable duplicate of \(label) · \(sessionCountText(duplicate.sessions.count))"
        }
        return "Unreachable"
    }

    private func displayNamePlaceholder(state: HostState?, duplicate: HostState?) -> String {
        let hostName = state?.info?.hostName ?? duplicate?.info?.hostName
        if let hostName, !hostName.isEmpty {
            return String(hostName.split(separator: ".").first ?? Substring(hostName))
        }
        return "Display name (optional)"
    }

    private func displayNameBinding(for index: Int) -> Binding<String> {
        Binding(
            get: {
                guard configuredHosts.indices.contains(index) else { return "" }
                return configuredHosts[index].displayName ?? ""
            },
            set: { value in
                guard configuredHosts.indices.contains(index) else { return }
                configuredHosts[index].displayName = value
                saveError = nil
            }
        )
    }

    private func sessionCountText(_ count: Int) -> String {
        "\(count) \(count == 1 ? "session" : "sessions")"
    }

    static func transportDetail(_ transport: RemoteTransport) -> String {
        switch transport {
        case .ssh: return "ssh only"
        case .moshBridged: return "mosh (bridged over ssh)"
        case .automatic: return "mosh/ssh"
        }
    }

    private func sshDetailText(for entry: Config.HostEntry) -> String {
        if let target = Config.sshTarget(for: entry) {
            return "SSH: \(target) · \(Self.transportDetail(entry.transport))"
        }
        return "SSH: unavailable"
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private func addHost() {
        saveError = nil
        let url = trimmedNewHost
        guard validate(url) else { return }
        let ssh = trimmedNewSSH.isEmpty ? nil : trimmedNewSSH
        persist(configuredHosts + [Config.entryForNewHost(url: url, ssh: ssh)])
        newHost = ""
        newSSH = ""
    }

    private func removeHost(at index: Int) {
        guard configuredHosts.indices.contains(index) else { return }
        saveError = nil
        validationMessage = nil
        var next = configuredHosts
        next.remove(at: index)
        persist(next)
    }

    private func validate(_ url: String) -> Bool {
        if url.isEmpty {
            validationMessage = "Enter a host URL."
            return false
        }
        if configuredHosts.contains(where: { $0.url == url }) {
            validationMessage = "That host is already configured."
            return false
        }
        guard let parsed = URL(string: url),
              parsed.scheme?.isEmpty == false,
              parsed.host?.isEmpty == false else {
            validationMessage = "Enter a URL with a scheme and host."
            return false
        }
        validationMessage = nil
        return true
    }

    private func persist(_ hosts: [Config.HostEntry]) {
        do {
            try Config.saveHosts(hosts)
            configuredHosts = Config.loadHosts()
            store.reloadConfiguration()
            Task { await store.refresh() }
        } catch {
            saveError = "Couldn't save hosts: \(error.localizedDescription)"
        }
    }
}

/// Reused by Sessions and Tasks so a host outage has one presentation.
struct DesktopConnectionWarning: View {
    @EnvironmentObject private var store: SessionStore

    var body: some View {
        if !store.unreachableHosts.isEmpty {
            Text("Unreachable: \(store.unreachableHosts.joined(separator: ", "))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("host_connection_warning")
        }
    }
}

/// iOS-parity connection status in the leading title-bar slot. One host gets
/// the aggregate Connected/Connecting/Offline label and running count; a fleet
/// gets one compact named chip per configured host.
struct DesktopConnectionStatusBar: View {
    @EnvironmentObject private var store: SessionStore
    /// Narrow windows keep the dots and drop the labels — the status colour
    /// is the part that must survive, the host name is recoverable on hover.
    var compact: Bool = false

    /// One rendered dot-and-label unit. Modelled separately from the store so
    /// the same view can be measured off-screen to decide whether the labels
    /// fit — see `labelledWidth(of:)`.
    struct Chip: Identifiable {
        let id: Int
        let label: String
        let trailing: String?
        let compactTrailing: String?
        let status: HostConnectionStatus
        let help: String
    }

    var chips: [Chip] { Self.chips(store: store) }

    static func chips(store: SessionStore) -> [Chip] {
        if store.configuredHosts.count > 1 {
            return store.configuredHosts.enumerated().map { index, host in
                let status = store.connectionStatus(for: host)
                let name = store.displayLabel(for: host)
                return Chip(
                    id: index,
                    label: name,
                    trailing: nil,
                    compactTrailing: nil,
                    status: status,
                    help: "\(name) \(status.label.lowercased())"
                )
            }
        }
        let status = store.connectionStatus
        let running = store.runningCount
        return [Chip(
            id: 0,
            label: status.label,
            trailing: running > 0 ? "· \(running) running" : nil,
            compactTrailing: running > 0 ? "\(running)" : nil,
            status: status,
            help: running > 0 ? "\(status.label), \(running) running" : status.label
        )]
    }

    var body: some View {
        Self.cluster(chips: chips, compact: compact)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("host_connection_status")
    }

    @ViewBuilder
    static func cluster(chips: [Chip], compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 12) {
            ForEach(chips) { chip in
                chipView(chip, compact: compact, tight: chips.count > 1)
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private static func chipView(_ chip: Chip, compact: Bool, tight: Bool) -> some View {
        HStack(spacing: tight ? 5 : 6) {
            statusDot(chip.status)
            if !compact {
                Text(chip.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(statusTextColor(chip.status))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let trailing = compact ? chip.compactTrailing : chip.trailing {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        // Dots alone can't say which host is which; hover restores the name.
        .help(compact ? chip.help : "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chip.help)
    }

    /// Intrinsic width of the labelled cluster, measured off-screen from the
    /// very view that will be drawn (so it can't drift from the real layout).
    /// Cached: the toolbar asks on every layout pass, host names change rarely.
    @MainActor
    static func labelledWidth(of chips: [Chip]) -> CGFloat {
        let key = chips.map { "\($0.label)\u{1}\($0.trailing ?? "")" }.joined(separator: "\u{2}")
        if let cached = widthCache[key] { return cached }
        let measured = ImageRenderer(
            content: cluster(chips: chips, compact: false)
                .fixedSize(horizontal: true, vertical: false)
        ).nsImage?.size.width ?? .greatestFiniteMagnitude
        widthCache[key] = measured
        return measured
    }

    @MainActor private static var widthCache: [String: CGFloat] = [:]

    private static func statusDot(_ status: HostConnectionStatus) -> some View {
        Circle()
            .fill(statusColor(status))
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }

    private static func statusColor(_ status: HostConnectionStatus) -> Color {
        switch status {
        case .connected: return .green
        case .connecting: return .secondary
        case .offline: return .orange
        }
    }

    private static func statusTextColor(_ status: HostConnectionStatus) -> Color {
        switch status {
        case .connected: return .primary
        case .connecting: return .secondary
        case .offline: return .orange
        }
    }
}

/// What the "Forking session" sheet shows. The fork itself runs in
/// SessionStore (`forkingIds`); this only decides where its result goes.
struct ForkModal: Equatable {
    let sessionId: String
    let title: String
    var failure: String?

    enum Outcome: Equatable {
        case dismiss          // success while the sheet still shows this fork
        case fail(String)     // failure while it shows this fork: say so in the sheet
        case alert(String)    // failure after Hide: the window's alert reports it
        case none             // success after Hide
    }

    static func outcome(of sessionId: String, error: String?, showing: ForkModal?) -> Outcome {
        let ownsSheet = showing?.sessionId == sessionId && showing?.failure == nil
        switch (error, ownsSheet) {
        case (nil, true): return .dismiss
        case (nil, false): return .none
        case (let error?, true): return .fail(error)
        case (let error?, false): return .alert(error)
        }
    }
}

struct ForkProgressSheet: View {
    let modal: ForkModal
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if modal.failure == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text(modal.failure == nil ? "Forking session" : "Couldn't fork session")
                    .font(.headline)
            }
            Text(modal.title)
                .lineLimit(2)
            Text(modal.failure ?? "A new terminal window opens when the branch is ready.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                // Hide leaves the fork running; its menu item keeps reading "Forking…".
                Button(modal.failure == nil ? "Hide" : "OK", action: close)
                    .keyboardShortcut(modal.failure == nil ? .cancelAction : .defaultAction)
                    .accessibilityIdentifier("fork_progress_close")
            }
        }
        .padding(20)
        .frame(width: 360, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fork_progress_sheet")
    }
}

/// ⌘K reaches the window through the focused scene: `SearchSessionsCommands`
/// reads the action `ContentView` publishes, so the shortcut works wherever
/// focus sits in the window and the menu item greys out when no lfg window
/// is in front (or a sheet covers the list).
private struct SearchSessionsActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var searchSessions: (() -> Void)? {
        get { self[SearchSessionsActionKey.self] }
        set { self[SearchSessionsActionKey.self] = newValue }
    }
}

struct SearchSessionsCommands: Commands {
    @FocusedValue(\.searchSessions) private var searchSessions

    var body: some Commands {
        // The Edit menu, beside Find, is where Mac apps keep search.
        CommandGroup(after: .textEditing) {
            Button("Search Sessions") { searchSessions?() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(searchSessions == nil)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var store: SessionStore
    @State private var alertMessage: String?
    /// The "Forking session" sheet; nil when it is not shown. See ForkModal.
    @State private var forkModal: ForkModal?
    @State private var searchText = ""
    @State private var groupMode: GroupMode = .status
    /// Collapsible UI state is in-memory per the current run.
    @State private var expandedDirs: Set<String> = []
    @State private var expandedAgentSections: Set<String> = []
    @State private var expandedAgentParents: Set<String> = []
    /// S2 status groups the user folded (board dA2-sessions); in-memory like the others.
    @State private var collapsedGroups: Set<String> = []
    @State private var pendingMove: PendingMove?
    @State private var pendingClose: SessionItem?
    @State private var pendingRename: SessionItem?
    @State private var renameText = ""
    /// Tracks the window width so the toolbar can shed labels when the window
    /// is narrow (e.g. parked in a third of a 13" Air's screen).
    @State private var windowWidth: CGFloat = 0
    /// The Tasks pane's pushed pages. A pushed task page swaps the switcher for Back (dA2 boards).
    @State private var taskPath: [ScheduledTaskRoute] = ScheduledTasksPane.launchPath
    /// Tasks waiting for an answer, for the switcher's Tasks badge. Last known while Sessions shows.
    @State private var taskNeedsInput = 0
    @State private var compactSearchShown: Bool
    @State private var showDirectoryFilter = false
    @State private var showingCreation = false
    @State private var creationIsTask = false
    @FocusState private var searchFieldFocused: Bool

    /// `compactSearchShown` is seedable only so the off-screen `--window-shot`
    /// harness can photograph the revealed search row.
    init(compactSearchShown: Bool = false, taskNeedsInput: Int = 0, collapsedGroups: Set<String> = []) {
        _compactSearchShown = State(initialValue: compactSearchShown)
        _taskNeedsInput = State(initialValue: taskNeedsInput)
        _collapsedGroups = State(initialValue: collapsedGroups)
    }
    private struct ListSection: Identifiable {
        let id: String
        let title: String
        let items: [SessionItem]
        var isAgents = false
        var childrenByParentId: [String: [SessionItem]] = [:]
        var running = 0
        var idle = 0
    }

    private struct RenderedSessionRow: Identifiable {
        let id: String
        let item: SessionItem
        let children: [SessionItem]
        let indent: CGFloat
    }

    private struct PendingMove: Identifiable {
        let item: SessionItem
        let target: SessionStore.MoveTarget

        var id: String { "\(item.id)-\(target.id)" }
    }

    /// Sessions passing the search query.
    ///
    /// While searching this is a UNION of two sources, because the loaded list
    /// is not the whole population: the live sessions matched here (the app
    /// holds all of them) plus `store.searchClosed`, which the hosts matched
    /// across every transcript they have rather than across the newest 100 this
    /// app happened to fetch.
    private var matchingItems: [SessionItem] {
        let terms = SessionSearch.terms(searchText)
        guard !terms.isEmpty else { return store.items }
        let local = store.items.filter {
            !$0.session.closed && SessionSearch.matches($0, terms: terms)
        }
        // Dedupe by id: a match a host returned may already be on screen as a
        // loaded closed row.
        var seen = Set(local.map(\.id))
        return local + store.searchClosed.filter { seen.insert($0.id).inserted }
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func searchOrdered(_ items: [SessionItem]) -> [SessionItem] {
        SessionSearch.ordered(items, terms: SessionSearch.terms(searchText))
    }

    private var sections: [ListSection] {
        let base = matchingItems
        switch groupMode {
        case .status:
            let grouped = statusAgentGrouping(for: base)
            var sections = statusSections(for: grouped.regular, childrenByParentId: grouped.childrenByParentId)
            if !grouped.orphanAgents.isEmpty {
                sections.append(ListSection(
                    id: "status-agents",
                    title: "Agents",
                    items: grouped.orphanAgents,
                    isAgents: true
                ))
            }
            return sections
        case .directory:
            let byDir = Dictionary(grouping: base) { $0.session.cwd ?? $0.session.project }
            // When two different cwds share a leaf name (e.g. dev/…/lfg and an
            // iCloud copy of lfg), label them parent/leaf to tell them apart.
            let leafFor: (String) -> String = { key in
                key.split(separator: "/").last.map(String.init) ?? (key.isEmpty ? "No directory" : key)
            }
            var leafCounts: [String: Int] = [:]
            for key in byDir.keys { leafCounts[leafFor(key), default: 0] += 1 }
            return byDir.map { key, items in
                let sorted = isSearching ? searchOrdered(items)
                    : items.sorted { ($0.session.lastActivityAt ?? 0) > ($1.session.lastActivityAt ?? 0) }
                let leaf = leafFor(key)
                let comps = key.split(separator: "/").map(String.init)
                let title = (leafCounts[leaf] ?? 0) > 1 && comps.count >= 2
                    ? comps.suffix(2).joined(separator: "/") : leaf
                return ListSection(
                    id: "dir-\(key)",
                    title: title,
                    items: sorted,
                    running: sorted.filter { $0.status == .working }.count,
                    idle: sorted.filter { $0.status == .idle || $0.status == .closed }.count
                )
            }
            // Most-recently-active directory first, like the iOS client.
            .sorted {
                if isSearching, let lhs = $0.items.first, let rhs = $1.items.first {
                    return SessionSearch.precedes(lhs, rhs, terms: SessionSearch.terms(searchText))
                }
                return ($0.items.first?.session.lastActivityAt ?? 0)
                    > ($1.items.first?.session.lastActivityAt ?? 0)
            }
        }
    }

    /// One S2 status group (board dA2-sessions) and the count its header shows.
    private struct S2Group: Identifiable {
        let group: DesktopListGroup
        let items: [SessionItem]
        let count: Int
        var id: String { group.rawValue }
    }

    /// Needs input (paused folds in), Working, and Recent (idle and closed, plus
    /// an offline host's last rows), each newest first. Child agents leave the list: they live in their session,
    /// as on the phone. Recent counts the hosts' closed total when they send it.
    private var s2Groups: [S2Group] {
        let base = matchingItems.filter { normalizedId($0.session.parentSessionId) == nil }
        return DesktopListGroup.allCases.compactMap { group in
            let members = base.filter { $0.s2Group == group }
            let anchor: (SessionItem) -> Double = { $0.s2AgeAnchorMs ?? 0 }
            // Board: every group shows the newest first (2m above 6m).
            let ordered = isSearching ? searchOrdered(members)
                : members.sorted {
                    let l = anchor($0), r = anchor($1)
                    return l == r ? $0.id < $1.id : l > r
                }
            guard !ordered.isEmpty else { return nil }
            var count = ordered.count
            if group == .recent, !isSearching, let closedTotal = store.closedTotal {
                count = ordered.filter { !$0.session.closed }.count + closedTotal
            }
            return S2Group(group: group, items: ordered, count: count)
        }
    }

    private func toggleGroup(_ id: String) {
        if collapsedGroups.contains(id) { collapsedGroups.remove(id) } else { collapsedGroups.insert(id) }
    }

    private func statusSections(
        for items: [SessionItem],
        childrenByParentId: [String: [SessionItem]] = [:]
    ) -> [ListSection] {
        SessionItem.Status.allCases.compactMap { g in
            let groupItems = searchOrdered(items.filter { $0.status == g })
            return groupItems.isEmpty ? nil
                : ListSection(
                    id: "status-\(g.rawValue)",
                    title: g.title,
                    items: groupItems,
                    childrenByParentId: childrenByParentId
                )
        }
    }

    private func statusAgentGrouping(
        for items: [SessionItem]
    ) -> (regular: [SessionItem], childrenByParentId: [String: [SessionItem]], orphanAgents: [SessionItem]) {
        let visibleParentIds = Set(items
            .filter { $0.status != .closed }
            .compactMap { normalizedId($0.session.sessionId) })
        let agentCandidates = items.filter { statusAgentParentId(for: $0) != nil }
        let candidateIds = Set(agentCandidates.map(\.id))
        let childAgents = agentCandidates.filter { item in
            guard let parentId = statusAgentParentId(for: item) else { return false }
            return visibleParentIds.contains(parentId)
        }
        let orphanAgents = agentCandidates.filter { item in
            guard let parentId = statusAgentParentId(for: item) else { return false }
            return !visibleParentIds.contains(parentId)
        }
        let childrenByParentId = Dictionary(grouping: childAgents) { item in
            statusAgentParentId(for: item) ?? ""
        }
        .mapValues { childItems in
            childItems.sorted { ($0.session.lastActivityAt ?? 0) > ($1.session.lastActivityAt ?? 0) }
        }
        let regular = items.filter { !candidateIds.contains($0.id) }
        return (
            regular,
            childrenByParentId,
            orphanAgents.sorted { ($0.session.lastActivityAt ?? 0) > ($1.session.lastActivityAt ?? 0) }
        )
    }

    private func statusAgentParentId(for item: SessionItem) -> String? {
        guard item.status != .needsInput, item.status != .paused, item.status != .closed else { return nil }
        return normalizedId(item.session.parentSessionId)
    }

    private func normalizedId(_ value: String?) -> String? {
        guard let id = value?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }
        return id
    }

    private func isCollapsed(_ section: ListSection) -> Bool {
        if groupMode == .status, section.isAgents {
            return !expandedAgentSections.contains(section.id)
        }
        return groupMode == .directory && !expandedDirs.contains(section.id) && searchText.isEmpty
    }

    private func renderedRows(for section: ListSection) -> [RenderedSessionRow] {
        guard groupMode == .status,
              !section.isAgents,
              !section.childrenByParentId.isEmpty else {
            return section.items.map {
                RenderedSessionRow(id: $0.id, item: $0, children: [], indent: 0)
            }
        }

        var rows: [RenderedSessionRow] = []
        var path: Set<String> = []
        for item in section.items {
            appendRenderedRows(for: item, depth: 0, section: section, path: &path, rows: &rows)
        }
        return rows
    }

    private func appendRenderedRows(
        for item: SessionItem,
        depth: Int,
        section: ListSection,
        path: inout Set<String>,
        rows: inout [RenderedSessionRow]
    ) {
        let parentId = normalizedId(item.session.sessionId)
        let children: [SessionItem]
        if let parentId, !path.contains(parentId) {
            children = section.childrenByParentId[parentId] ?? []
        } else {
            children = []
        }

        rows.append(RenderedSessionRow(
            id: "\(depth)-\(item.id)",
            item: item,
            children: children,
            indent: CGFloat(depth) * 24
        ))

        guard let parentId,
              expandedAgentParents.contains(parentId),
              !children.isEmpty,
              !path.contains(parentId) else { return }
        path.insert(parentId)
        for child in children {
            appendRenderedRows(for: child, depth: depth + 1, section: section, path: &path, rows: &rows)
        }
        path.remove(parentId)
    }

    @ViewBuilder
    private func sessionRow(_ row: RenderedSessionRow) -> some View {
        indented(row.indent) {
            if row.children.isEmpty {
                openButton(for: row.item)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    openButton(for: row.item)
                    if let parentId = normalizedId(row.item.session.sessionId) {
                        agentDisclosure(parentId: parentId, children: row.children)
                    }
                }
            }
        }
    }

    private func openButton(for item: SessionItem) -> some View {
        let isMoving = item.session.sessionId.map {
            store.movingIds.contains($0) || store.closingIds.contains($0)
        } ?? false
        return HStack(spacing: 0) {
            Button {
                guard !isMoving else { return }
                // Off the main thread: the AppleScript round-trip can
                // block for a minute on the first-run automation
                // consent prompt, and must not freeze the UI.
                Task.detached {
                    let err = Opener.open(item)
                    if let err {
                        await MainActor.run { alertMessage = err }
                    }
                }
            } label: {
                S2DeskRow(title: item.session.title, meta: item.s2Meta,
                          line: DesktopSessionList.line(item.s2Facts(moving: isMoving)),
                          age: DesktopSessionList.age(fromMs: item.s2AgeAnchorMs,
                                                      nowMs: Date().timeIntervalSince1970 * 1000),
                          group: item.s2Group,
                          dimmed: item.hostOffline || !item.canOpen)
            }
            .buttonStyle(.plain)
            // A live session outside tmux cannot be attached, but its row
            // still needs an active context menu so it can be forked. Clicking
            // it now surfaces Opener's explanation instead of doing nothing.
            .disabled(isMoving)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu {
            if let taskID = item.session.task?.hostedTaskID(hostID: item.hostURL) {
                Button("Go to task view") {
                    taskPath = [.task(taskID)]
                    store.showingScheduledTasks = true
                }
                .accessibilityIdentifier("go_to_task_view")
                Divider()
            }
            if !isMoving {
                if item.session.sessionId != nil {
                    Button("Rename…") {
                        renameText = item.session.title
                        pendingRename = item
                    }
                }
                if ["claude", "codex"].contains(item.session.agent), let id = item.session.sessionId {
                    let target = item.session.agent == "claude" ? "codex" : "claude"
                    Button(store.handingOffIds.contains(id) ? "Switching tool…" : "Switch to \(target == "claude" ? "Claude Code" : "Codex")") {
                        Task {
                            if let error = await store.switchTool(item, agent: target) { alertMessage = error }
                        }
                    }
                    .disabled(store.handingOffIds.contains(id))
                    .accessibilityIdentifier("switch_tool_\(target)")
                }
                if item.canFork, let id = item.session.sessionId {
                    Button(store.forkingIds.contains(id) ? "Forking…" : "Fork session") {
                        startFork(item)
                    }
                    .disabled(!store.canStartFork(item))
                    .accessibilityIdentifier("fork_session")
                }
                if !item.hostIsLocal, item.session.sessionId != nil {
                    Button("Resume locally") {
                        resumeLocally(item)
                    }
                }
                ForEach(store.moveTargets(for: item)) { target in
                    Button("Move to \(target.label)") {
                        requestMove(item, to: target)
                    }
                }
                // Build the mute list from the row that's bothering you. A
                // per-run scratch directory ($TMPDIR/gbrain-claude-cli-cwd-<pid>
                // and friends) gets a second, explicit option that mutes the
                // whole family — hiding one literal temp path would go stale on
                // the next run.
                if let dir = item.session.cwd.flatMap(HiddenDirs.normalize) {
                    Divider()
                    Button("Hide \(HiddenDirs.displayName(for: dir))") {
                        store.hideDirectory(dir)
                    }
                    if let pattern = HiddenDirs.suggestedPattern(for: dir) {
                        Button("Hide all like this (\(pattern))") {
                            store.hideDirectory(pattern)
                        }
                    }
                }
                // The phone's session sheet lets you tap the tmux name or the id
                // to copy it; this is the desktop's equivalent for debugging.
                if item.session.sessionId != nil || item.session.tmuxName != nil {
                    Divider()
                    if let id = item.session.sessionId {
                        Button("Copy session ID") { copyToPasteboard(id) }
                            .accessibilityIdentifier("copy_session_id")
                    }
                    if let tmux = item.session.tmuxName {
                        Button("Copy tmux name") { copyToPasteboard(tmux) }
                            .accessibilityIdentifier("copy_tmux_name")
                    }
                }
                if item.session.sessionId != nil {
                    Divider()
                    Button("Close session", role: .destructive) {
                        requestClose(item)
                    }
                }
            }
        }
        // Native Button labels can retain their previous content when a row
        // moves between nested status groups. Rebuild that subtree on an edge.
        .id("\(item.id):\(item.status.rawValue):\(item.hostOffline)")
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private func requestClose(_ item: SessionItem) {
        guard let sessionId = item.session.sessionId,
              !store.closingIds.contains(sessionId) else { return }
        // Closing an idle session is cheap and reversible (resume brings it
        // back), so only interrupt for one that's mid-turn.
        if item.status == .working {
            pendingClose = item
        } else {
            startClose(item)
        }
    }

    private func startClose(_ item: SessionItem) {
        Task {
            let err = await store.close(item: item)
            if let err {
                alertMessage = err
            }
        }
    }

    private func startRename(_ item: SessionItem, to title: String) {
        Task {
            let err = await store.rename(item: item, to: title)
            if let err {
                alertMessage = err
            }
        }
    }

    private func resumeLocally(_ item: SessionItem) {
        Task.detached {
            let err = Opener.resumeLocally(item)
            if let err {
                await MainActor.run { alertMessage = err }
            }
        }
    }

    private func requestMove(_ item: SessionItem, to target: SessionStore.MoveTarget) {
        guard let sessionId = item.session.sessionId, !store.movingIds.contains(sessionId) else { return }
        let pending = PendingMove(item: item, target: target)
        if item.status == .working {
            pendingMove = pending
        } else {
            startMove(pending)
        }
    }

    private func startMove(_ pending: PendingMove) {
        Task {
            let err = await store.move(item: pending.item, to: pending.target)
            if let err {
                alertMessage = err
            }
        }
    }

    @ViewBuilder
    private func indented<Content: View>(
        _ indent: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if indent > 0 {
            content().padding(.leading, indent)
        } else {
            content()
        }
    }

    private func agentDisclosure(parentId: String, children: [SessionItem]) -> some View {
        let isExpanded = expandedAgentParents.contains(parentId)
        let running = children.filter { $0.status == .working }.count
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                if expandedAgentParents.contains(parentId) { expandedAgentParents.remove(parentId) }
                else { expandedAgentParents.insert(parentId) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
                Text(agentCountText(children.count))
                if running > 0 {
                    Text("· \(running) running")
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func agentCountText(_ count: Int) -> String {
        "\(count) \(count == 1 ? "agent" : "agents")"
    }

    /// Keep search compact until the centered destination picker, host labels,
    /// and a permanent search field have enough room.
    static let compactToolbarWidth: CGFloat = 1200

    /// Reserve the center picker and trailing actions before showing host labels.
    static let compactStatusReserve: CGFloat = 582

    private var isCompactToolbar: Bool { windowWidth < Self.compactToolbarWidth }

    /// Keep short host names when the controls fit; otherwise use bare dots.
    static func hostLabelsFit(clusterWidth: CGFloat, windowWidth: CGFloat) -> Bool {
        guard windowWidth < compactToolbarWidth else { return true }
        return clusterWidth <= windowWidth - compactStatusReserve
    }

    private var showsHostLabels: Bool {
        guard isCompactToolbar else { return true }
        return Self.hostLabelsFit(
            clusterWidth: DesktopConnectionStatusBar.labelledWidth(
                of: DesktopConnectionStatusBar.chips(store: store)
            ),
            windowWidth: windowWidth
        )
    }

    private var usesCompactHostStatus: Bool { windowWidth < 700 || !showsHostLabels }

    /// Names the filter control, and says what it's currently doing — the count
    /// is the disclosure when the compact toolbar has no room for a badge.
    private var directoryFilterLabel: String {
        let dirs = store.hiddenDirs.paths.count
        guard dirs > 0 else { return "Filter directories…" }
        let live = store.hiddenLiveCount
        return live > 0
            ? "Filter directories… (\(live) hidden)"
            : "Filter directories… (\(dirs) filtered)"
    }

    @ViewBuilder
    private var groupPicker: some View {
        let picker = Picker("Group by", selection: $groupMode) {
            ForEach(GroupMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
            Menu {
                if windowWidth < 500 {
                    Button("Create session", systemImage: "plus") {
                        creationIsTask = false
                        showingCreation = true
                    }
                    .disabled(store.creatingSession)
                    Button("Search sessions", systemImage: "magnifyingglass") {
                        compactSearchShown.toggle()
                        searchFieldFocused = compactSearchShown
                        if !compactSearchShown { searchText = "" }
                    }
                    Divider()
                }
                picker.pickerStyle(.inline).labelsHidden()
                Divider()
                Button(directoryFilterLabel) { showDirectoryFilter = true }
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refresh() } }
                    .disabled(store.refreshing)
                    .accessibilityIdentifier("refresh_button")
            } label: {
                Image(systemName: groupMode.symbol)
            }
            .menuIndicator(.hidden)
            .menuStyle(.button)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .fixedSize()
            .help("Grouped by \(groupMode.title)")
            .accessibilityIdentifier("group_mode_menu")
    }

    private var createSessionButton: some View {
        Button {
            creationIsTask = false
            showingCreation = true
        } label: {
            if store.creatingSession {
                ProgressView().controlSize(.small)
            } else {
                Label("Create session", systemImage: "plus").labelStyle(.iconOnly)
            }
        }
        .disabled(store.creatingSession)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .help("New session or task")
        .accessibilityLabel("Create session")
        .accessibilityIdentifier("create_session_button")
    }

    private var refreshButton: some View {
        Button {
            Task { await store.refresh() }
        } label: {
            if store.refreshing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .disabled(store.refreshing)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .help("Refresh (auto-refreshes every 10s)")
        .accessibilityIdentifier("refresh_button")
    }

    /// Board dA2-sessions: search is always the round button at the right of
    /// the title bar; it reveals the search row under the host strip.
    private var compactSearchButton: some View {
        S2DeskSearchButton(active: compactSearchShown || !searchText.isEmpty) {
            compactSearchShown.toggle()
            searchFieldFocused = compactSearchShown
            if !compactSearchShown { searchText = "" }
        }
    }

    /// ⌘K: show Sessions with the search row open and its field focused, so
    /// typing searches at once. It only opens — unlike the button, a second
    /// press refocuses the field instead of hiding it. From Tasks it switches
    /// to Sessions and leaves the Tasks page stack as it was.
    private func focusSearch() {
        store.showingScheduledTasks = false
        compactSearchShown = true
        searchFieldFocused = true
    }

    /// Escape: leave search — hide the row and clear the query, as the
    /// search button does when it closes the row.
    private func closeSearch() {
        compactSearchShown = false
        searchFieldFocused = false
        searchText = ""
    }

    /// Board dA2-sessions: a dot per host (an offline one a hollow amber ring),
    /// how many work, and the grouping menu.
    private var hostStrip: some View {
        S2DeskHostStrip(
            hosts: store.configuredHosts.map { entry in
                S2DeskHostStrip.HostDot(id: entry.url, label: store.displayLabel(for: entry),
                                        online: store.connectionStatus(for: entry) != .offline)
            },
            workingCount: store.runningCount,
            groupMode: $groupMode,
            onHiddenDirectories: { showDirectoryFilter = true },
            usageStore: store.accountUsage,
            refreshUsage: { await store.refreshAccountUsage() }
        )
    }

    /// Compact windows can't afford a permanent search field in the toolbar,
    /// so search becomes a toggle that reveals a row under it.
    private var compactSearchRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search sessions", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFieldFocused)
                .onSubmit { searchFieldFocused = false }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    searchFieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
        .accessibilityIdentifier("compact_search_row")
        // Escape leaves search wherever focus is. A modifier on the field
        // alone would miss the common case: Return in the field drops focus.
        .background {
            Button("Close search", action: closeSearch)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.plain)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var messageNeedsInputCount: Int {
        store.hosts.reduce(0) { count, host in
            count + host.sessions.filter { session in
                session.kind == "chat" && !session.closed &&
                    (session.status == "blocked" || session.sessionId.map { host.needsInputSessionIds.contains($0) } == true)
            }.count
        }
    }

    @ViewBuilder
    private var destinationPicker: some View {
        if windowWidth >= 400 {
            DesktopDestinationSwitcher(showingTasks: $store.showingScheduledTasks, messages: $store.showingMessages,
                                       sessionsBadge: MenuBarSessionProjection(items: store.items).needsInputCount,
                                       tasksBadge: taskNeedsInput,
                                       messagesBadge: messageNeedsInputCount,
                                       compact: store.showingMessages && windowWidth < 500)
                // Board dA2-sessions: centred between the window controls (ending at
                // 74pt) and the search button (from 50pt off the right edge), so
                // 12pt right of the window's centre.
                .padding(.leading, store.showingScheduledTasks || (store.showingMessages && windowWidth < 500) ? 0 : 24)
        } else {
            iconDestinationPicker
        }
    }

    /// Below 280pt the destinations are icons in a native segmented control.
    private var iconDestinationPicker: some View {
        Picker("View", selection: Binding(get: { store.showingMessages ? 2 : store.showingScheduledTasks ? 1 : 0 }, set: { value in
            store.showingMessages = value == 2; store.showingScheduledTasks = value == 1
        })) {
            Image(systemName: "text.bubble").accessibilityLabel("Sessions").tag(0)
            Image(systemName: "calendar").accessibilityLabel("Tasks").tag(1)
            Image(systemName: "text.bubble").accessibilityLabel("Message").tag(2)
        }
        .pickerStyle(.segmented).controlSize(.small).labelsHidden().fixedSize()
        .accessibilityIdentifier("list_destination_picker")
    }

    var body: some View {
        Group {
            if store.showingMessages {
                ChatSessionsView(hosts: store.hosts.compactMap { host in
                    guard let url = URL(string: host.url) else { return nil }
                    return ScheduledTaskHost(id: host.id, name: host.label, baseURL: url,
                        headers: DesktopAPI.request(url).allHTTPHeaderFields ?? [:])
                })
            } else if store.showingScheduledTasks {
                ScheduledTasksPane(path: $taskPath, taskNeedsInput: $taskNeedsInput, onCreate: {
                    creationIsTask = true
                    showingCreation = true
                })
            } else {
                sessionsBody
            }
        }
        .focusedSceneValue(\.searchSessions, showingCreation || forkModal != nil ? nil : focusSearch)
        .sheet(isPresented: $showingCreation) {
            DesktopCreationSheet(isTask: creationIsTask, searchQuery: creationIsTask ? "" : searchText) { hostID, sessionID in
                showingCreation = false
                Task {
                    await store.refresh()
                    if let item = store.liveItem(sessionId: sessionID) {
                        alertMessage = await Task.detached { Opener.open(item) }.value
                    } else {
                        alertMessage = "The session started but is not available yet. Refresh Sessions before trying again."
                    }
                }
            }
        }
        .alert("Can't open session", isPresented: .init(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        // Let the system overflow toolbar controls when the user wants a slim list.
        .frame(minWidth: 180, minHeight: 420)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width != windowWidth { windowWidth = width }
        }
        .toolbar(removing: .title)
        .background(CompactWindowControls(compact: windowWidth < 350))
        // Board dA2-sessions: one dark surface from the title bar down.
        .containerBackground(S2Desk.background, for: .window)
        .toolbarBackground(S2Desk.background, for: .windowToolbar)
        .toolbar {
            if store.showingMessages || !(store.showingScheduledTasks && !taskPath.isEmpty) {
                ToolbarItem(placement: .principal) {
                    destinationPicker
                }
                // The badged switcher draws its own track (dA2 board); the icon picker keeps the glass.
                .sharedBackgroundVisibility(windowWidth >= 280 ? .hidden : .automatic)
            }
        }
    }

    /// Board dA2-sessions: the list's top border, then the groups.
    private var sessionsList: some View {
        VStack(spacing: 0) {
            Rectangle().fill(S2Desk.separator).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if groupMode == .status {
                        statusGroups
                    } else {
                        directoryGroups
                    }
                    listFooter
                }
                .padding(.bottom, 12)
            }
        }
        .background(S2Desk.background)
    }

    @ViewBuilder
    private var statusGroups: some View {
        ForEach(s2Groups) { g in
            let open = !collapsedGroups.contains(g.id) || isSearching
            S2DeskGroupHeader(
                title: g.group.title, count: g.count,
                tint: g.group == .needsInput ? S2Desk.attention : S2Desk.secondary,
                // Board: the ordering hint shows only while the group is open.
                trailing: g.group == .working && open ? "by last activity" : nil,
                expanded: open
            ) { toggleGroup(g.id) }
            if open {
                // Identity carries the group: a row that moves between groups is a
                // new view. With the item id alone, the lazy stack kept the old
                // row under the new header, so a session that had gone idle still
                // read "Working" in Recent and one that started work read "Ready
                // for your next message" in Working (2026-10-16, `--board --flip`).
                ForEach(g.items) { item in
                    openButton(for: item).id("\(g.id):\(item.id)")
                }
            }
        }
    }

    @ViewBuilder
    private var directoryGroups: some View {
        ForEach(sections) { section in
            let open = !isCollapsed(section)
            S2DeskGroupHeader(title: section.title, count: section.items.count, tint: S2Desk.secondary,
                              expanded: open) { toggleDirectory(section.id) }
            if open {
                ForEach(section.items) { openButton(for: $0) }
            }
        }
    }

    private func toggleDirectory(_ id: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if expandedDirs.contains(id) { expandedDirs.remove(id) } else { expandedDirs.insert(id) }
        }
    }

    private var sessionsBody: some View {
        sessionsList
        .frame(minWidth: 180, minHeight: 420)
        // Hand every keystroke to the store, which debounces and asks the hosts.
        // Filtering `store.items` alone can't answer "search all my sessions" —
        // it only ever sees each host's newest 100 closed rows.
        .onChange(of: searchText) { _, q in store.setSearchQuery(q) }
        .navigationTitle("")
        // The plus button opens the shared session/task composer.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                createSessionButton
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .primaryAction) {
                compactSearchButton
            }
            .sharedBackgroundVisibility(.hidden)
        }
        // One presentation site for both routes into the panel — the toolbar
        // button when there's room, the grouping menu when there isn't. Anchored
        // on the content rather than on either control, so the two paths can't
        // fight over who owns the popover.
        .popover(isPresented: $showDirectoryFilter, arrowEdge: .top) {
            HiddenDirectoriesSettingsView()
                .environmentObject(store)
        }
        // The compact search row lives under the toolbar because a permanent
        // field there would push the other items into the » overflow.
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                hostStrip
                if compactSearchShown {
                    compactSearchRow
                }
            }
            .background(S2Desk.background)
        }
        .task { await store.refresh() }
        .alert("Session is working — move anyway?", isPresented: .init(
            get: { pendingMove != nil },
            set: { if !$0 { pendingMove = nil } }
        )) {
            Button("Move", role: .destructive) {
                if let pendingMove {
                    startMove(pendingMove)
                }
                pendingMove = nil
            }
            Button("Cancel", role: .cancel) {
                pendingMove = nil
            }
        } message: {
            Text("The source session will be closed before lfg waits for transcript sync and resumes it on the target host.")
        }
        .alert("Session is working — close anyway?", isPresented: .init(
            get: { pendingClose != nil },
            set: { if !$0 { pendingClose = nil } }
        )) {
            Button("Close", role: .destructive) {
                if let pendingClose {
                    startClose(pendingClose)
                }
                pendingClose = nil
            }
            Button("Cancel", role: .cancel) {
                pendingClose = nil
            }
        } message: {
            Text("The session is mid-turn. Closing ends its process now — the transcript is kept, so you can resume it later.")
        }
        .alert("Rename session", isPresented: .init(
            get: { pendingRename != nil },
            set: { if !$0 { pendingRename = nil } }
        )) {
            TextField("Title", text: $renameText)
            Button("Save") {
                if let pendingRename {
                    startRename(pendingRename, to: renameText)
                }
                pendingRename = nil
            }
            Button("Cancel", role: .cancel) {
                pendingRename = nil
            }
        } message: {
            Text("An empty title clears the override and restores the session's first prompt as its name.")
        }
        .sheet(isPresented: .init(
            get: { forkModal != nil },
            set: { if !$0 { forkModal = nil } }
        )) {
            if let forkModal {
                ForkProgressSheet(modal: forkModal) { self.forkModal = nil }
            }
        }
    }

    /// Empty, searching and paging states under the groups.
    @ViewBuilder
    private var listFooter: some View {
        let empty = groupMode == .status ? s2Groups.isEmpty : sections.isEmpty
        VStack(alignment: .leading, spacing: 8) {
            if empty, isSearching, store.searchLoading {
                // The hosts are still walking their transcripts. "No sessions
                // match" here would be a lie — the answer hasn't landed.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Searching every session…")
                        .font(.system(size: 12))
                        .foregroundStyle(S2Desk.secondary)
                }
                .accessibilityIdentifier("search_in_flight")
            } else if empty {
                Text(searchText.isEmpty
                     ? "No sessions."
                     : "No sessions match “\(searchText)” on any host.")
                    .font(.system(size: 12))
                    .foregroundStyle(S2Desk.secondary)
            }
            // Closed-list infinite scroll: the sentinel sits at the very
            // bottom, so it being created means the user reached the end of
            // what's loaded. Scrolling away and back recreates it, which
            // re-fires onAppear for the following page.
            if !isSearching, store.canLoadMoreClosed {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading older sessions…")
                        .font(.system(size: 12))
                        .foregroundStyle(S2Desk.secondary)
                }
                .accessibilityIdentifier("load_more_closed")
                .onAppear { Task { await store.loadMoreClosed() } }
            }
            // Search pages independently of the list, so this pulls the next
            // page of MATCHES — never the next page of the closed list.
            if isSearching, store.canLoadMoreSearch {
                Button {
                    Task { await store.loadMoreSearch() }
                } label: {
                    HStack(spacing: 6) {
                        if store.searchLoadingMore {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.down.circle")
                        }
                        Text(store.searchLoadingMore ? "Loading more" : "Load more results")
                            .font(.system(size: 12))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .disabled(store.searchLoadingMore)
                .accessibilityIdentifier("load_more_search")
                .onAppear { Task { await store.loadMoreSearch() } }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    /// Fork with a modal up for the whole request: the server waits for the
    /// branch's session id (up to ~14s for codex) and iTerm opens after that,
    /// so without it the click looks like it did nothing.
    private func startFork(_ item: SessionItem) {
        guard store.canStartFork(item), let id = item.session.sessionId else { return }
        forkModal = ForkModal(sessionId: id, title: item.session.title)
        Task {
            let error = await store.fork(item)
            switch ForkModal.outcome(of: id, error: error, showing: forkModal) {
            case .dismiss: forkModal = nil
            case .fail(let message): forkModal?.failure = message
            case .alert(let message): alertMessage = message
            case .none: break
            }
        }
    }

    @ViewBuilder
    private func sectionHeader(_ section: ListSection) -> some View {
        if groupMode == .directory || section.isAgents {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if section.isAgents {
                        if expandedAgentSections.contains(section.id) { expandedAgentSections.remove(section.id) }
                        else { expandedAgentSections.insert(section.id) }
                    } else if expandedDirs.contains(section.id) {
                        expandedDirs.remove(section.id)
                    } else {
                        expandedDirs.insert(section.id)
                    }
                }
            } label: {
                let isExpanded = section.isAgents
                    ? expandedAgentSections.contains(section.id)
                    : !isCollapsed(section)
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(section.title)
                    Spacer()
                    if section.isAgents {
                        Text("\(section.items.count)")
                            .foregroundStyle(.secondary)
                    } else {
                        if section.running > 0 { tally(section.running, color: .green) }
                        if section.idle > 0 { tally(section.idle, color: .secondary) }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            HStack {
                Text(section.title)
                Spacer()
                Text("\(section.items.count)")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func tally(_ count: Int, color: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color == .secondary ? Color.secondary.opacity(0.4) : color)
                .frame(width: 6, height: 6)
            Text("\(count)")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

/// Prints the exact command a remote row's window runs, so the transport can
/// be exercised for real without driving the GUI. It is a POSIX sh command —
/// the window runs it from a script via `/bin/sh` (see `windowLaunch`) — so
/// `sh -c "$(lfg --attach-command …)"` is a faithful replay.
enum AttachCommandCLI {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--attach-command" else { return }
        var rest = Array(args.dropFirst(2))
        // `held`: print the whole script the window runs — the attach wrapped
        // in `holdOnFailure`. `open`: hand it to iTerm through the production
        // launcher, exactly as clicking the row does.
        let held = rest.last == "held"
        if held { rest.removeLast() }
        let openWindow = rest.last == "open"
        if openWindow { rest.removeLast() }
        guard rest.count == 2 || rest.count == 3 else {
            print("usage: lfg --attach-command <ssh-target> <tmux-session> [automatic|ssh|mosh-bridged] [held|open]")
            Darwin.exit(1)
        }
        let transport = rest.count == 3 ? RemoteTransport(rawValue: rest[2]) : .automatic
        guard let transport else {
            print("unknown transport \(rest[2]); expected automatic, ssh, or mosh-bridged")
            Darwin.exit(1)
        }
        let moshPath: String?
        switch transport {
        case .automatic: moshPath = Opener.mosh
        case .ssh: moshPath = nil
        case .moshBridged: moshPath = Opener.moshBridged
        }
        let attach = Opener.remoteAttachCommand(sshTarget: rest[0], tmuxName: rest[1], moshPath: moshPath)
        if openWindow {
            print(Opener.runInNewITermWindow(attach) ?? "opened")
            fflush(stdout)
            Darwin.exit(0)
        }
        print(held ? Opener.holdOnFailure(attach) : attach)
        fflush(stdout)
        Darwin.exit(0)
    }
}

/// `lfg --open-session <sessionId> [resume-locally]`: refresh against every
/// host, take the row the list would show for this session, and do exactly
/// what clicking it does (`Opener.open`) — or, with `resume-locally`, what its
/// "Resume locally" menu item does (`Opener.resumeLocally`). The only thing
/// not exercised is the SwiftUI button calling one of those two lines, which
/// is what makes it usable while the screen is locked.
enum OpenSessionCLI {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--open-session", args.count >= 3 else { return }
        let id = args[2]
        let resumeHere = args.dropFirst(3).first == "resume-locally"
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var line = "{\"ok\":false,\"error\":\"no row for \(id)\"}"
        Task { @MainActor in
            let store = SessionStore()
            await store.refresh()
            guard let item = store.items.first(where: { $0.session.sessionId == id }) else {
                done.signal(); return
            }
            let row = "\"host\":\"\(item.hostLabel)\",\"closed\":\(item.session.closed),"
                + "\"tmux\":\"\(item.session.tmuxName ?? "")\",\"canOpen\":\(item.canOpen)"
            let result = await Task.detached {
                resumeHere ? Opener.resumeLocally(item) : Opener.open(item)
            }.value
            let quoted = (result ?? "opened").replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: " ")
            line = "{\"ok\":\(result == nil),\(row),\"result\":\"\(quoted)\"}"
            done.signal()
        }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print(line)
        fflush(stdout)
        Darwin.exit(0)
    }
}

/// `lfg --fork-session <sessionId> [plan]`: refresh against every host, take
/// the row the list would show for this session, and do exactly what its "Fork
/// session" item does (`SessionStore.fork`: fork on the row's host, then open
/// the branch's window). `plan` stops before the fork and prints the host the
/// row belongs to and the URL the fork would go to — ownership with no side
/// effects, so it can run on a Mac someone is using.
enum ForkSessionCLI {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--fork-session", args.count >= 3 else { return }
        let id = args[2]
        let planOnly = args.dropFirst(3).first == "plan"
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var line = "{\"ok\":false,\"error\":\"no row for \(id)\"}"
        Task { @MainActor in
            let store = SessionStore()
            await store.refresh()
            guard let item = store.items.first(where: { $0.session.sessionId == id }) else {
                done.signal(); return
            }
            let forkURL = (try? DesktopSessionCreator.forkRequest(item: item))?.url?.absoluteString ?? ""
            let row = "\"host\":\"\(item.hostLabel)\",\"closed\":\(item.session.closed),\"forkURL\":\"\(forkURL)\""
            guard !planOnly else {
                line = "{\"ok\":true,\(row)}"
                done.signal(); return
            }
            let error = await store.fork(item)
            let quoted = (error ?? "forked").replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: " ")
            line = "{\"ok\":\(error == nil),\(row),\"result\":\"\(quoted)\"}"
            done.signal()
        }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print(line)
        fflush(stdout)
        Darwin.exit(0)
    }
}

/// `lfg --resume-check <sessionId>`: what clicking a closed row would do, from
/// the real hosts and the real synced lease, without opening a window. Also
/// prints the agent binaries as THIS process resolved them — run the installed
/// app's executable to see what a Finder launch sees.
enum ResumeCheckCLI {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--resume-check", args.count == 3 else { return }
        let decision: String
        switch Opener.resumeCheck(sessionId: args[2]) {
        case .resume: decision = "\"resume\""
        case .attach(let item):
            decision = "{\"attach\":{\"host\":\"\(item.hostLabel)\",\"tmux\":\"\(item.session.tmuxName ?? "")\","
                + "\"local\":\(item.hostIsLocal),\"ssh\":\"\(item.hostSSHTarget ?? "")\",\"transport\":\"\(item.hostRemoteTransport.rawValue)\"}}"
        case .runningOutsideTmux(let host): decision = "{\"runningOutsideTmux\":\"\(host)\"}"
        case .heldByUnreachableHost(let minutes): decision = "{\"heldByUnreachableHost\":\(minutes)}"
        }
        print("{\"decision\":\(decision),\"tmux\":\"\(Opener.tmux)\",\"claude\":\"\(Opener.claude)\",\"codex\":\"\(Opener.codex)\"}")
        fflush(stdout)
        Darwin.exit(0)
    }
}

private struct CompactWindowControls: NSViewRepresentable {
    var compact: Bool
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.compact = compact
        view.apply()
    }
    final class Probe: NSView {
        var compact = false
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
        func apply() {
            window?.standardWindowButton(.miniaturizeButton)?.isHidden = compact
            window?.standardWindowButton(.zoomButton)?.isHidden = compact
            // Boards dA2-*: the title bar and the content are one surface; an
            // inactive window otherwise draws a hairline under the title bar.
            window?.titlebarSeparatorStyle = .none
            window?.toolbar?.showsBaselineSeparator = false
        }
    }
}

/// Off-screen window harness: proves the main window actually accepts a narrow
/// size and that its toolbar still fits every item there (no » overflow).
/// Runs without a visible screen, so it works over ssh / on a locked login.
enum WindowFitCLI {
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--window-fit" else { return }
        let widths = args.dropFirst(2).compactMap { Double($0) }.map { CGFloat($0) }
        guard !widths.isEmpty else {
            print("{\"ok\":false,\"error\":\"usage: lfg --window-fit <width> [width…] [--tasks]\"}")
            Darwin.exit(1)
        }
        let window = makeWindow(tasks: args.contains("--tasks"))
        settle(0.6)

        var rows: [String] = []
        var ok = true
        for width in widths {
            window.setContentSize(NSSize(width: width, height: 700))
            settle(0.5)
            // The compact toolbar is driven by a SwiftUI state change one
            // layout pass behind the resize; nudge and settle again so the
            // measurement reads the toolbar the user ends up looking at.
            window.setContentSize(NSSize(width: width + 1, height: 700))
            settle(0.3)
            window.setContentSize(NSSize(width: width, height: 700))
            settle(0.5)
            let actual = window.contentLayoutRect.width
            let items = window.toolbar?.items.count ?? -1
            let visible = window.toolbar?.visibleItems?.count ?? -1
            // -1 means AppKit never surfaced the toolbar to us; treat that as a
            // failed measurement rather than a silent pass.
            let fits = items > 0 && visible == items
            let honored = abs(actual - width) < 2
            if !fits || !honored { ok = false }
            let visibleIds = Set((window.toolbar?.visibleItems ?? []).map(\.itemIdentifier.rawValue))
            let dropped = (window.toolbar?.items ?? []).enumerated()
                .filter { !visibleIds.contains($0.element.itemIdentifier.rawValue) }
                .map { "\"#\($0.offset) w=\(Int(($0.element.view?.frame.width ?? -1).rounded()))\"" }
                .joined(separator: ",")
            let shown = (window.toolbar?.visibleItems ?? []).enumerated()
                .map { "\"#\($0.offset) w=\(Int(($0.element.view?.frame.width ?? -1).rounded()))\"" }
                .joined(separator: ",")
            rows.append("""
            {"requested":\(Int(width)),"contentWidth":\(Int(actual.rounded())),\
            "toolbarItems":\(items),"visibleToolbarItems":\(visible),\
            "shown":[\(shown)],"dropped":[\(dropped)],"fits":\(fits),"widthHonored":\(honored)}
            """)
        }
        window.orderOut(nil)
        print("{\"ok\":\(ok),\"widths\":[\(rows.joined(separator: ","))]}")
        fflush(stdout)
        Darwin.exit(ok ? 0 : 1)
    }

    /// Renders the real window — toolbar chrome included — at a given width,
    /// without Screen Recording permission or a woken display, by asking the
    /// window's frame view to draw itself into a bitmap.
    @MainActor
    static func runShotIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--window-shot" else { return }
        guard args.count >= 4, let width = Double(args[2]) else {
            print("{\"ok\":false,\"error\":\"usage: lfg --window-shot <width> <output.png> [--search] [--tasks]\"}")
            Darwin.exit(1)
        }
        let output = URL(fileURLWithPath: args[3])
        // Tasks screens against a real (or stand-in) host:
        //   --tasks-host <url>  load tasks from that host instead of the hardcoded fixtures
        //   --task <taskId>     open that task's view; add --edit for its edit page
        //   --height <points>   window height (default 560)
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        let tasksHost = value("--tasks-host")
        if let tasksHost, let taskID = value("--task") {
            let id = "\(tasksHost):\(taskID)"
            ScheduledTasksPane.launchPath = [.task(id)] + (args.contains("--edit") ? [.edit(id)] : [])
        } else if let tasksHost, args.contains("--create-task") {
            ScheduledTasksPane.launchPath = [.create(tasksHost)]
        } else if let tasksHost, args.contains("--create-task-chat") {
            ScheduledTasksPane.launchPath = [.createChat(tasksHost)]
        }
        let height = value("--height").flatMap(Double.init) ?? 560
        let live = args.contains("--live")
        // --collapse needsInput,working,recent: start with those groups folded.
        let collapsed = Set((value("--collapse") ?? "").split(separator: ",").map(String.init))
        let window = makeWindow(sessions: tasksHost == nil && !live, compactSearchShown: args.contains("--search"),
                                tasks: args.contains("--tasks") || tasksHost != nil, tasksHost: tasksHost,
                                boardFixture: args.contains("--board"), live: live, collapsedGroups: collapsed,
                                messages: args.contains("--messages"))
        // --live: the real hosts in the config dir (LFG_DESKTOP_CONFIG_DIR isolates it).
        // --refresh-twice <s>: refresh, wait, refresh again in this one process, so a
        // host stopped in between shows what the list does with a host that went away.
        if live, let store = liveStore {
            liveRefresh(store)
            if let wait = value("--refresh-twice").flatMap(Double.init) {
                settle(wait)
                liveRefresh(store)
            }
            // Exercise status changes in this same native view hierarchy.
            if let wait = value("--stream-for").flatMap(Double.init) {
                store.startStatusSync()
                settle(wait)
                store.stopStatusSync()
            }
        }
        // --flip: after the first draw, two Working rows go idle and a closed row
        // comes back working, as a later poll would report. Reproduces the stale
        // row Eugene saw (2026-10-16): the row kept its old content under the new header.
        if args.contains("--board"), args.contains("--flip"), let store = liveStore {
            settle(1.0)
            // "auth" stays in Needs input: its new title shows whether a row that
            // does not move still redraws.
            seedBoardFixture(store, flip: ["narrow", "fatigue", "copy", "auth"])
            settle(1.5)
        }
        window.setContentSize(NSSize(width: CGFloat(width), height: CGFloat(height)))
        // --onscreen: cacheDisplay draws Liquid Glass toolbar items as blank capsules, so
        // show the window for real and let screencapture grab it (needs an unlocked screen).
        if args.contains("--onscreen") {
            window.setFrameOrigin(NSPoint(x: 80, y: 80))
            // A shell-launched process cannot activate, so the window draws inactive (grey controls).
            if args.contains("--background") { window.orderBack(nil) } else { window.orderFrontRegardless() }
            if args.contains("--background"), let hold = value("--hold").flatMap(Double.init) {
                print("{\"probePid\":\(getpid()),\"window\":\(window.windowNumber)}")
                fflush(stdout)
                settle(hold)
            } else {
                settle(tasksHost == nil ? 1.5 : 4.5)
            }
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", output.path]
            try? capture.run(); capture.waitUntilExit()
            window.orderOut(nil)
            let ok = capture.terminationStatus == 0 && FileManager.default.fileExists(atPath: output.path)
            print(ok ? "{\"ok\":true,\"width\":\(Int(width)),\"shot\":\"\(output.path)\",\"onscreen\":true}"
                     : "{\"ok\":false,\"error\":\"screencapture failed (is the screen locked?)\"}")
            fflush(stdout)
            Darwin.exit(ok ? 0 : 1)
        }
        settle(tasksHost == nil ? 1.2 : 4)
        guard let frameView = window.contentView?.superview,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else {
            print("{\"ok\":false,\"error\":\"no frame view to draw\"}")
            Darwin.exit(1)
        }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            print("{\"ok\":false,\"error\":\"could not encode png\"}")
            Darwin.exit(1)
        }
        do {
            try png.write(to: output, options: .atomic)
        } catch {
            print("{\"ok\":false,\"error\":\"\(error.localizedDescription)\"}")
            Darwin.exit(1)
        }
        window.orderOut(nil)
        print("{\"ok\":true,\"width\":\(Int(width)),\"shot\":\"\(output.path)\"}")
        fflush(stdout)
        Darwin.exit(0)
    }

    /// The store a `--live` shot drives (set by makeWindow).
    @MainActor private static var liveStore: SessionStore?

    @MainActor
    private static func liveRefresh(_ store: SessionStore) {
        store.refreshing = false
        let before = store.lastRefreshed
        Task { await store.refresh() }
        let deadline = Date().addingTimeInterval(20)
        while store.lastRefreshed == before, Date() < deadline { settle(0.2) }
        settle(0.6)
        // One line per host, so the probe's claim does not rest on the picture.
        for host in store.hosts {
            let live = host.sessions.filter { !$0.closed }
            let offlineRows = store.items.filter { $0.hostURL == host.url && $0.hostOffline }.count
            print("{\"host\":\"\(host.label)\",\"error\":\"\(host.error ?? "")\",\"live\":\(live.count),"
                  + "\"offlineRows\":\(offlineRows),\"first\":\"\(live.first?.title ?? "")\"}")
        }
        fflush(stdout)
    }

    @MainActor
    private static func makeWindow(sessions: Bool = false, compactSearchShown: Bool = false,
                                   tasks: Bool = false, tasksHost: String? = nil,
                                   boardFixture: Bool = false, live: Bool = false,
                                   collapsedGroups: Set<String> = [], messages: Bool = false) -> NSWindow {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let store = SessionStore()
        store.showingScheduledTasks = tasks
        store.showingMessages = messages
        store.configuredHosts = tasksHost.map { [Config.HostEntry(url: $0, displayName: "Pro")] } ?? [
            Config.HostEntry(url: "http://studio:8766", displayName: "Creative Studio"),
            Config.HostEntry(url: "http://air:8766", displayName: "Travel Mac"),
        ]
        store.lastRefreshed = Date()
        if let tasksHost {
            store.hosts = [HostState(url: tasksHost, sshTarget: nil, displayName: "Pro",
                                     info: HostInfoResponse(hostId: "fixture-pro", hostName: "fixture"),
                                     sessions: [], needsInputSessionIds: [], isLocal: true)]
        }
        if sessions {
            store.hosts = [
                HostState(
                    url: "http://studio:8766",
                    sshTarget: nil,
                    displayName: "Creative Studio",
                    info: HostInfoResponse(hostId: "studio", hostName: "Studio.local"),
                    sessions: [
                        fixtureSession(id: "needs-input", title: "Choose the launch direction",
                                       project: "lfg", busy: true, status: "blocked", activity: 100),
                        fixtureSession(id: "working", title: "Make the desktop window narrower",
                                       project: "lfg", busy: true, activity: 300),
                        fixtureSession(id: "paused", title: "Restore remote authentication",
                                       project: "inbox", status: "blocked", activity: 250),
                        fixtureSession(id: "recent", title: "Polish onboarding copy",
                                       project: "studio", activity: 200),
                    ],
                    needsInputSessionIds: ["needs-input"],
                    isLocal: true
                )
            ]
        }

        if boardFixture { seedBoardFixture(store); liveStore = store }
        if live {
            store.configuredHosts = Config.loadHosts()
            store.lastRefreshed = nil
            // The view's own .task refresh would race ours; hold it until liveRefresh.
            store.refreshing = true
            liveStore = store
        }
        let host = NSHostingController(
            rootView: ContentView(compactSearchShown: compactSearchShown,
                                  taskNeedsInput: boardFixture ? 2 : 0,
                                  collapsedGroups: collapsedGroups).environmentObject(store)
        )
        // A task page's ideal height would otherwise pin the window to its content and ignore --height.
        if tasksHost != nil { host.sizingOptions = [.minSize] }
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = "lfg"
        // Match the shipping Window scene: `.navigationTitle("")` hides the
        // title, and the default scene toolbar style is unified.
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        // Off the visible desktop: this must not steal focus or flash a window
        // in front of whoever is using the Mac.
        window.setFrameOrigin(NSPoint(x: -8000, y: 200))
        window.orderFrontRegardless()
        return window
    }

    /// Board `dA2-sessions`: Pro with two questions, three working sessions and
    /// two closed ones (42 closed in all), and Air offline with its last row.
    @MainActor
    /// `flip`: ids whose state is inverted (busy ↔ idle; a closed row comes back live and busy),
    /// so `--flip` can move rows between groups in a running window.
    private static func seedBoardFixture(_ store: SessionStore, flip: Set<String> = []) {
        let now = Date().timeIntervalSince1970 * 1000
        let min = 60_000.0
        func row(_ id: String, _ title: String, _ project: String, agent: String = "claude", model: String? = nil,
                 busy: Bool = false, ago: Double, closed: Bool = false, task: Bool = false,
                 prompt: DesktopPrompt? = nil) -> APISession {
            let flipped = flip.contains(id)
            let busy = flipped ? !busy || closed : busy
            let closed = flipped ? false : closed
            var s = APISession(agent: agent, pid: abs(id.hashValue % 90_000) + 1, cwd: "/Users/eugene/dev/\(project)",
                               project: project, title: flipped ? title + " (flipped)" : title, sessionId: id, busy: busy,
                               lastActivityAt: flipped ? now : now - ago, tmuxName: closed ? nil : "lfg-\(id)", model: model,
                               status: nil, lastUserText: nil, closed: closed)
            s.prompt = prompt
            s.task = task ? TaskOrigin(id: "task-\(id)", name: title) : nil
            return s
        }
        store.configuredHosts = [
            Config.HostEntry(url: "http://pro:8766", displayName: "Pro"),
            Config.HostEntry(url: "http://air:8766", displayName: "Air"),
        ]
        var pro = HostState(url: "http://pro:8766", sshTarget: nil, displayName: "Pro",
                            info: HostInfoResponse(hostId: "pro", hostName: "Pro"),
                            sessions: [
                                row("launch", "Choose the launch direction", "fiftystrong", model: "claude-opus-5-5",
                                    busy: true, ago: 2 * min,
                                    prompt: DesktopPrompt(question: "which launch page direction first?",
                                                          kind: "question", askedAt: now - 2 * min)),
                                row("auth", "Restore remote authentication", "lfg", agent: "codex", model: "gpt-6.1",
                                    busy: true, ago: 6 * min,
                                    prompt: DesktopPrompt(question: "Do you want to proceed?", kind: "permission",
                                                          command: "launchctl kickstart -k gui/501/dev.omg.lfg",
                                                          askedAt: now - 6 * min)),
                                row("narrow", "Make the desktop window narrower", "lfg", model: "claude-opus-5-5",
                                    busy: true, ago: 1 * min),
                                row("sweep", "Nightly TestFlight crash sweep", "lfg", agent: "codex", busy: true,
                                    ago: 4 * min, task: true),
                                row("fatigue", "Reelly creative fatigue check", "reelly", model: "claude-sonnet-5",
                                    busy: true, ago: 9 * min),
                                row("copy", "Polish onboarding copy", "fiftystrong", ago: 3 * 60 * min, closed: true),
                                row("reconcile", "Fix queued message reconciliation", "lfg", agent: "codex",
                                    ago: 26 * 60 * min, closed: true),
                            ],
                            needsInputSessionIds: ["launch", "auth"], isLocal: true)
        pro.closedTotal = 42
        var air = HostState(url: "http://air:8766", sshTarget: "air", displayName: "Air",
                            info: HostInfoResponse(hostId: "air", hostName: "Air"),
                            sessions: [row("audit", "Weekly dependency audit", "lfg", agent: "codex",
                                           ago: 2 * 24 * 60 * min, task: true)])
        air.error = "unreachable"
        store.hosts = [pro, air]
        // Hold the store "refreshing" so the window's own refresh does not
        // reload the real hosts.json over the fixture before the shot.
        store.refreshing = true
    }

    private static func fixtureSession(
        id: String,
        title: String,
        project: String,
        busy: Bool = false,
        status: String? = nil,
        activity: Double
    ) -> APISession {
        APISession(
            agent: "claude",
            pid: id.hashValue,
            cwd: "/Users/eugene/dev/\(project)",
            project: project,
            title: title,
            sessionId: id,
            busy: busy,
            lastActivityAt: activity,
            tmuxName: "lfg-\(id)",
            model: "opus",
            status: status,
            lastUserText: nil
        )
    }

    /// SwiftUI installs toolbar items and re-lays-out on the main run loop, so
    /// measuring straight after `setContentSize` reads the previous layout.
    @MainActor
    private static func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

/// Off-screen fixture for visual verification without opening the status item.
enum DesktopMenuBarSnapshotCLI {
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--menu-bar-snapshot" else { return }
        guard args.count == 3 else {
            print("{\"ok\":false,\"error\":\"usage: lfg --menu-bar-snapshot <output-file>\"}")
            Darwin.exit(1)
        }
        do {
            let output = URL(fileURLWithPath: args[2])
            try render(to: output)
            print("{\"ok\":true,\"snapshot\":\"\(output.path)\"}")
            fflush(stdout)
            Darwin.exit(0)
        } catch {
            print("{\"ok\":false,\"error\":\"\(error.localizedDescription)\"}")
            fflush(stdout)
            Darwin.exit(1)
        }
    }

    @MainActor
    private static func render(to output: URL) throws {
        _ = NSApplication.shared
        let store = SessionStore()
        store.configuredHosts = [
            Config.HostEntry(url: "http://studio:8766", displayName: "Creative Studio")
        ]
        store.lastRefreshed = Date()
        store.hosts = [
            HostState(
                url: "http://studio:8766",
                sshTarget: nil,
                displayName: "Creative Studio",
                info: HostInfoResponse(hostId: "studio", hostName: "Studio.local"),
                sessions: [
                    session(
                        id: "needs-input",
                        title: "Choose the launch direction",
                        project: "lfg",
                        busy: true,
                        status: "blocked",
                        activity: 100
                    ),
                    session(
                        id: "working",
                        title: "Build menu-bar quick access",
                        project: "lfg",
                        busy: true,
                        activity: 300
                    ),
                    session(
                        id: "paused",
                        title: "Restore remote authentication",
                        project: "inbox",
                        status: "blocked",
                        activity: 250
                    ),
                    session(
                        id: "recent",
                        title: "Polish onboarding copy",
                        project: "studio",
                        activity: 200
                    ),
                ],
                needsInputSessionIds: ["needs-input"],
                isLocal: true
            )
        ]

        let content = MenuBarQuickAccessView(snapshotMode: true)
            .environmentObject(store)
            .preferredColorScheme(.dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        renderer.proposedSize = ProposedViewSize(width: 380, height: 410)
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotFailure("Could not render the menu-bar fixture")
        }
        try FileManager.default.createDirectory(
            at: output.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try png.write(to: output, options: .atomic)
    }

    private static func session(
        id: String,
        title: String,
        project: String,
        busy: Bool = false,
        status: String? = nil,
        activity: Double
    ) -> APISession {
        APISession(
            agent: "claude",
            pid: id.hashValue,
            cwd: "/Users/eugene/dev/\(project)",
            project: project,
            title: title,
            sessionId: id,
            busy: busy,
            lastActivityAt: activity,
            tmuxName: "lfg-\(id)",
            model: "opus",
            status: status,
            lastUserText: nil
        )
    }

    private struct SnapshotFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

private enum MenuBarArtwork {
    static let resourceURL = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png")

    static let templateImage: NSImage = {
        guard let url = resourceURL,
              let image = NSImage(contentsOf: url) else {
            let fallback = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "lfg")
                ?? NSImage(size: NSSize(width: 18, height: 18))
            fallback.isTemplate = true
            return fallback
        }

        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }()
}

/// Runs a real search against the real configured hosts and prints what came
/// back. Exists because the `--window-shot` harness renders fixtures, so it can
/// prove the LAYOUT of search but never the SEAM: whether this app actually
/// asks the hosts and whether they actually answer. Same spirit as
/// `--desktop-feature-test` — a CLI entry point in the production source,
/// because this app has no separate test target.
///
///     lfg --search-probe "preamble"
enum SearchProbeCLI {
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--search-probe" else { return }
        guard let query = args.dropFirst(2).first, !query.isEmpty else {
            print("{\"ok\":false,\"error\":\"usage: lfg --search-probe <query>\"}")
            fflush(stdout)
            Darwin.exit(1)
        }
        let store = SessionStore()
        let done = DispatchSemaphore(value: 0)
        var line = "{\"ok\":false}"
        Task { @MainActor in
            await store.refresh()                    // live ids, so live rows are excluded
            store.setSearchQuery(query)
            // The store debounces, then fans out. Poll rather than sleep a fixed
            // amount so a slow first search (cold index) still reports honestly.
            for _ in 0..<80 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if !store.searchLoading { break }
            }
            let titles = store.searchClosed.prefix(5).map {
                "\"\($0.session.title.replacingOccurrences(of: "\"", with: "'").prefix(60))\""
            }
            let hosts = store.hosts.filter { $0.error == nil }.count
            line = "{\"ok\":true,\"query\":\"\(query)\",\"hostsReachable\":\(hosts)," +
                   "\"matches\":\(store.searchClosed.count),\"canLoadMore\":\(store.canLoadMoreSearch)," +
                   "\"titles\":[\(titles.joined(separator: ","))]}"
            done.signal()
        }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print(line)
        fflush(stdout)
        Darwin.exit(0)
    }
}

/// Reports what the directory mute list is actually doing against the REAL
/// hosts: how many live sessions it hides, which directories did the hiding, and
/// what survives.
///
/// This exists because `--window-shot` draws FIXTURE sessions — it proves layout,
/// never filtering — and the whole feature is a claim about real session data. It
/// is also headless, so it works with the login session locked, which is the
/// normal state of this Mac.
///
///     lfg --hidden-dirs-probe
enum HiddenDirsProbeCLI {
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--hidden-dirs-probe" else { return }
        let store = SessionStore()
        let done = DispatchSemaphore(value: 0)
        var line = "{\"ok\":false}"
        Task { @MainActor in
            await store.refresh()
            let hidden = store.hiddenDirs
            let all = store.hosts.flatMap(\.sessions).filter { !$0.closed }
            let muted = all.filter { hidden.hides(cwd: $0.cwd) }
            // Group the hidden rows by the entry that caught them, so a pattern
            // that silently matches nothing is visible as a zero rather than
            // hiding inside a total.
            let byEntry = hidden.paths.map { entry -> String in
                let n = all.filter { HiddenDirs([entry]).hides(cwd: $0.cwd) }.count
                return "{\"entry\":\"\(entry)\",\"hides\":\(n)}"
            }
            let survivingDirs = Set(store.items.compactMap { $0.session.cwd }).sorted()
                .prefix(12)
                .map { "\"\($0)\"" }
            line = "{\"ok\":true,\"hostsReachable\":\(store.hosts.filter { $0.error == nil }.count)," +
                   "\"liveTotal\":\(all.count),\"liveHidden\":\(muted.count)," +
                   "\"liveVisible\":\(store.items.filter { !$0.session.closed }.count)," +
                   "\"hiddenLiveCount\":\(store.hiddenLiveCount)," +
                   "\"entries\":[\(byEntry.joined(separator: ","))]," +
                   "\"visibleDirs\":[\(survivingDirs.joined(separator: ","))]}"
            done.signal()
        }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print(line)
        fflush(stdout)
        Darwin.exit(0)
    }
}

enum CloudflareCredentialCLI {
    private struct ImportPayload: Decodable {
        let clientID: String
        let clientSecret: String
    }

    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let command = args.dropFirst().first,
              command == "--import-cloudflare-credential" || command == "--cloudflare-credential-status" else {
            return
        }

        do {
            if command == "--cloudflare-credential-status" {
                guard args.count == 3 else { throw CLIError.usage }
                let origin = DesktopCredentialStore.origin(for: args[2]) ?? args[2]
                let configured = DesktopCredentialStore.load(for: args[2]) != nil
                print("{\"ok\":true,\"host\":\"\(json(origin))\",\"configured\":\(configured)}")
                Darwin.exit(configured ? 0 : 1)
            }

            guard args.count == 4 else { throw CLIError.usage }
            let data = try Data(contentsOf: URL(fileURLWithPath: args[3]))
            let payload = try JSONDecoder().decode(ImportPayload.self, from: data)
            try DesktopCredentialStore.save(
                DesktopCloudflareCredential(clientID: payload.clientID, clientSecret: payload.clientSecret),
                for: args[2]
            )
            let origin = DesktopCredentialStore.origin(for: args[2]) ?? args[2]
            print("{\"ok\":true,\"host\":\"\(json(origin))\"}")
            Darwin.exit(0)
        } catch {
            print("{\"ok\":false,\"error\":\"\(json(error.localizedDescription))\"}")
            Darwin.exit(1)
        }
    }

    private static func json(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private enum CLIError: LocalizedError {
        case usage
        var errorDescription: String? {
            "usage: lfg --import-cloudflare-credential <https-host-url> <credential-json>"
        }
    }
}

@main
struct LFGSessionsApp: App {
    @StateObject private var store: SessionStore
    init() {
        let sessionStore = SessionStore()
        _store = StateObject(wrappedValue: sessionStore)
        CloudflareCredentialCLI.runIfRequested()
        DesktopFeatureTestCLI.runIfRequested()
        MacMarkdownTestCLI.runIfRequested()
        DesktopStatusSyncProbeCLI.runIfRequested()
        HiddenDirsProbeCLI.runIfRequested()
        SearchProbeCLI.runIfRequested()
        DesktopStatusSnapshotCLI.runIfRequested()
        DesktopMenuBarSnapshotCLI.runIfRequested()
        WindowFitCLI.runIfRequested()
        WindowFitCLI.runShotIfRequested()
        MoveTestCLI.runIfRequested()
        AttachCommandCLI.runIfRequested()
        ResumeCheckCLI.runIfRequested()
        OpenSessionCLI.runIfRequested()
        ForkSessionCLI.runIfRequested()
        DesktopNotificationProbeCLI.runIfRequested()
        DesktopNotificationController.shared.start(store: sessionStore)
        sessionStore.startStatusSync()
        Opener.warmTransportProbe()
    }

    var body: some Scene {
        Window("lfg", id: "sessions") {
            ContentView()
                .environmentObject(store)
        }
        .windowResizability(.contentMinSize)
        .commands { SearchSessionsCommands() }
        MenuBarExtra {
            MenuBarQuickAccessView()
                .environmentObject(store)
        } label: {
            let projection = MenuBarSessionProjection(items: store.items)
            HStack(spacing: 3) {
                Image(nsImage: MenuBarArtwork.templateImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 18, height: 18)
                if projection.needsInputCount > 0 {
                    Text("\(projection.needsInputCount)")
                }
            }
            .accessibilityLabel(projection.needsInputCount > 0
                                ? "lfg, \(projection.needsInputCount) need input"
                                : "lfg")
            .accessibilityIdentifier("menu_bar_status_item")
        }
        .menuBarExtraStyle(.window)
        Settings {
            HostsSettingsView()
                .environmentObject(store)
        }
    }
}
