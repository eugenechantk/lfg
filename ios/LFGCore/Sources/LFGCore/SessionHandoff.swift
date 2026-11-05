import Foundation

public enum SessionHandoff {
    public struct ModelSection: Sendable {
        public let agent: AgentKind
        public let title: String
        public let models: [String]
    }

    /// Sessions expose provider handoff by default. Callers with a restricted
    /// provider can reuse the menu while keeping a saved custom model visible.
    public static func modelSections(
        current: AgentKind,
        closed: Bool = false,
        catalog: ModelCatalogResponse = .fallback,
        allowedAgents: [AgentKind]? = nil,
        preservingModel: String? = nil
    ) -> [ModelSection] {
        let other: AgentKind = current == .claude ? .codex : .claude
        var currentModels = [""] + catalog.models(for: current)
        if let preservingModel, !preservingModel.isEmpty, !currentModels.contains(preservingModel) {
            currentModels.append(preservingModel)
        }
        return [
            ModelSection(agent: current,
                         title: closed ? "Resume with model" : "Switch in place",
                         models: currentModels),
            ModelSection(agent: other,
                         title: "Switch to \(other == .claude ? "Claude Code" : "Codex")",
                         models: [""] + catalog.models(for: other)),
        ].filter { allowedAgents?.contains($0.agent) ?? true }
    }

    public enum ModelSwitchRoute: Equatable, Sendable { case inPlace, resume, handoff }

    public static func modelSwitchRoute(from source: AgentKind, to target: AgentKind, closed: Bool) -> ModelSwitchRoute {
        if source != target { return .handoff }
        return closed ? .resume : .inPlace
    }

    /// Title-bar activity shown only while the session is changing providers.
    /// Same-provider model changes keep the session's ordinary activity/path.
    public static func crossProviderSwitchStatus(from source: AgentKind, to target: AgentKind) -> String? {
        guard source != target else { return nil }
        return "Switching to \(target.displayName)…"
    }

    /// Live sources stay on their owner. Closed sessions have no live routing
    /// entry: use a reachable host that actually advertised this transcript.
    public static func sourceHost(
        sessionId: String,
        liveOwner: Host?,
        copies: [(host: Host, sessions: [ResumableSession])],
        isReachable: (Host) -> Bool
    ) -> Host? {
        if let liveOwner { return liveOwner }
        var best: (host: Host, timestamp: Double)?
        for copy in copies where isReachable(copy.host) {
            for session in copy.sessions where session.sessionId == sessionId {
                let timestamp = session.mtime ?? 0
                if best == nil || timestamp > best!.timestamp { best = (copy.host, timestamp) }
            }
        }
        return best?.host
    }
}
