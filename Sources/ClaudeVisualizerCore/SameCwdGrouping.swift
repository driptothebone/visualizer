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

    /// One session in a folder, for `conversationGroups`.
    public struct Run: Equatable, Sendable {
        public let id: String
        public let startedAt: Date
        /// The T3 conversation it belongs to
        /// (`T3ThreadTitles.Snapshot.conversation`), nil when T3 has none.
        public let conversation: String?

        public init(id: String, startedAt: Date, conversation: String?) {
            self.id = id
            self.startedAt = startedAt
            self.conversation = conversation
        }
    }

    /// #206: the rows the sessions of ONE folder make, each group with its
    /// root (the oldest) first. Without T3 a shared folder is one row, as
    /// before. T3 says which sessions belong together: each conversation is a
    /// row of its own, so a thread at work is never hidden under another one
    /// that happens to use the same folder, while a thread's own subagent
    /// threads stay under it. A session T3 does not know keeps the old rule:
    /// it goes under the oldest row that was there before it, or is the
    /// oldest itself (with one conversation in the folder, its row too: #140).
    public static func conversationGroups(_ runs: [Run]) -> [[String]] {
        let ordered = runs.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
        guard Set(ordered.compactMap(\.conversation)).count > 1 else { return ordered.isEmpty ? [] : [ordered.map(\.id)] }
        var groups: [[String]] = []
        var ofConversation: [String: Int] = [:]
        var ofUnknown: Int?
        for run in ordered {
            let existing = run.conversation.map { ofConversation[$0] } ?? (ofUnknown ?? (groups.isEmpty ? nil : 0))
            let index = existing ?? groups.count
            if existing == nil { groups.append([]) }
            groups[index].append(run.id)
            if let conversation = run.conversation { ofConversation[conversation] = index } else { ofUnknown = index }
        }
        return groups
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
