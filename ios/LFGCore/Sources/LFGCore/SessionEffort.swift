import Foundation

/// Reasoning effort for a live session: the vocabulary both CLIs use and how
/// the session menu names it. Mirrors the server's `src/session-effort.ts`.
public enum SessionEffort {
    /// A model or host change keeps a draft override only when still offered.
    public static func reconciled(_ effort: String?, agent: AgentKind, model: String?, catalog: ModelCatalogResponse) -> String? {
        guard let effort, isSafe(effort), catalog.efforts(for: agent, model: model).contains(effort) else { return nil }
        return effort
    }

    /// Compatibility vocabulary only. Installed catalogs can add safe values.
    public static let known = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    public static func isKnown(_ level: String) -> Bool { known.contains(level) }

    public static func isSafe(_ level: String) -> Bool {
        guard (1...40).contains(level.utf8.count), let first = level.utf8.first,
              (97...122).contains(first) else { return false }
        return level.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }

    /// What each CLI offers when the host can't say per model: Claude Code's
    /// `--effort` values, and the levels every current Codex model supports.
    public static func usualLevels(for agent: AgentKind) -> [String] {
        switch agent {
        case .claude: return ["low", "medium", "high", "xhigh", "max"]
        case .codex: return ["low", "medium", "high", "xhigh"]
        }
    }

    /// Menu label, matching the CLIs' own pickers ("Extra high" for xhigh).
    public static func displayName(_ level: String) -> String {
        switch level {
        case "xhigh": return "Extra high"
        default: return level.prefix(1).uppercased() + level.dropFirst()
        }
    }

    /// The Claude model family an alias or full id belongs to.
    static func claudeFamily(of model: String) -> String? {
        let lower = model.lowercased()
        return ["opus", "sonnet", "haiku", "fable"].first { lower.contains($0) }
    }
}
