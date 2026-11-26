import Foundation

public enum SameCwdGrouping {
    public struct ClaudeChild: Equatable {
        public let id: String
        public let pid: Int
        public let startedAt: Date

        public init(id: String, pid: Int, startedAt: Date) {
            self.id = id
            self.pid = pid
            self.startedAt = startedAt
        }
    }

    public struct CodexChild: Equatable {
        public let id: String
        public let startedAt: Date

        public init(id: String, startedAt: Date) {
            self.id = id
            self.startedAt = startedAt
        }
    }

    public struct NamedChild: Equatable {
        public let id: String
        public let displayName: String

        public init(id: String, displayName: String) {
            self.id = id
            self.displayName = displayName
        }
    }

    /// Sequential `Headless agent N` labels for Claude same-CWD subprocess
    /// children. Sort key is `(startedAt, id)` so children with identical
    /// timestamps stay in stable order across scan cycles — `RecentSessionEventStore`
    /// dedups by `displayName`, so any reshuffle would emit ghost availability
    /// events.
    public static func nameClaudeChildren(_ children: [ClaudeChild]) -> [NamedChild] {
        let sorted = children.sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.id < rhs.id
        }
        return sorted.enumerated().map { idx, child in
            NamedChild(id: child.id, displayName: "Headless agent \(idx + 1)")
        }
    }

    /// Sequential `Rollout N` labels for Codex same-CWD child rollouts. Same
    /// `(startedAt, id)` total ordering for stability.
    public static func nameCodexChildren(_ children: [CodexChild]) -> [NamedChild] {
        let sorted = children.sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.id < rhs.id
        }
        return sorted.enumerated().map { idx, child in
            NamedChild(id: child.id, displayName: "Rollout \(idx + 1)")
        }
    }
}
