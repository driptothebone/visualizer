import Foundation

public struct CodexRolloutSelection: Equatable {
    public let visiblePaths: [String]
    public let visibleSessionIds: Set<String>
    public let missingSessionIds: Set<String>

    public init(
        visiblePaths: [String],
        visibleSessionIds: Set<String>,
        missingSessionIds: Set<String>
    ) {
        self.visiblePaths = visiblePaths
        self.visibleSessionIds = visibleSessionIds
        self.missingSessionIds = missingSessionIds
    }
}

public struct CodexParsedRolloutState: Equatable {
    public let path: String
    public let sessionId: String
    public let isOpen: Bool
    public let currentTaskIsActive: Bool

    public init(
        path: String,
        sessionId: String? = nil,
        isOpen: Bool,
        currentTaskIsActive: Bool
    ) {
        self.path = path
        self.sessionId = sessionId ?? CodexRolloutVisibility.sessionId(fromRolloutPath: path)
        self.isOpen = isOpen
        self.currentTaskIsActive = currentTaskIsActive
    }
}

public struct CodexParsedRolloutSelection: Equatable {
    public let displayPaths: [String]
    public let displaySessionIds: Set<String>
    public let missingSessionIds: Set<String>

    public init(
        displayPaths: [String],
        displaySessionIds: Set<String>,
        missingSessionIds: Set<String>
    ) {
        self.displayPaths = displayPaths
        self.displaySessionIds = displaySessionIds
        self.missingSessionIds = missingSessionIds
    }
}

public struct CodexRolloutLineageNode: Equatable, Sendable {
    public let sessionId: String
    public let parentThreadId: String?
    public let cwd: String
    public let startedAt: Date
    /// The T3 conversation it belongs to (#206), nil when T3 has none.
    public let conversation: String?

    public init(sessionId: String, parentThreadId: String?, cwd: String, startedAt: Date, conversation: String? = nil) {
        self.sessionId = sessionId
        self.parentThreadId = parentThreadId
        self.cwd = cwd
        self.startedAt = startedAt
        self.conversation = conversation
    }
}

public struct CodexRolloutLineageGroup: Equatable, Sendable {
    public let rootSessionId: String
    public let memberSessionIds: [String]

    public init(rootSessionId: String, memberSessionIds: [String]) {
        self.rootSessionId = rootSessionId
        self.memberSessionIds = memberSessionIds
    }
}

public enum CodexRolloutVisibility {
    /// Resolves explicit Codex `parent_thread_id` chains before applying the old
    /// same-CWD compatibility grouping. Explicit children with a missing parent,
    /// self-parent, or cycle are rejected rather than promoted into competing
    /// roots. Every accepted session appears in exactly one group.
    public static func lineageGroups(
        nodes: [CodexRolloutLineageNode]
    ) -> [CodexRolloutLineageGroup] {
        let byId = Dictionary(nodes.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        var membersByRoot: [String: Set<String>] = [:]
        var accepted = Set<String>()

        func explicitRoot(for node: CodexRolloutLineageNode) -> String? {
            var current = node
            var visited = Set<String>()
            while let parentId = current.parentThreadId {
                guard parentId != current.sessionId,
                      visited.insert(current.sessionId).inserted,
                      let parent = byId[parentId] else { return nil }
                current = parent
            }
            return current.sessionId
        }

        for node in byId.values where node.parentThreadId != nil {
            guard let rootId = explicitRoot(for: node), byId[rootId] != nil else { continue }
            membersByRoot[rootId, default: []].insert(rootId)
            membersByRoot[rootId, default: []].insert(node.sessionId)
            accepted.insert(rootId)
            accepted.insert(node.sessionId)
        }

        // Only parentless nodes are eligible for the legacy CWD fallback. A node
        // that declared a parent but failed lineage validation never becomes a
        // root merely because its directory happens to match another rollout.
        let fallback = byId.values.filter {
            $0.parentThreadId == nil && !accepted.contains($0.sessionId)
        }
        for sameCwd in Dictionary(grouping: fallback, by: \.cwd).values {
            // Rollouts of different T3 threads stay separate rows (#206).
            let groups = SameCwdGrouping.conversationGroups(sameCwd.map {
                .init(id: $0.sessionId, startedAt: $0.startedAt, conversation: $0.conversation)
            })
            for group in groups {
                guard let root = group.first else { continue }
                membersByRoot[root] = Set(group)
            }
        }

        return membersByRoot.compactMap { rootId, memberIds in
            guard byId[rootId] != nil else { return nil }
            let ordered = memberIds.compactMap { byId[$0] }.sorted {
                if $0.sessionId == rootId { return true }
                if $1.sessionId == rootId { return false }
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.sessionId < $1.sessionId
            }
            return CodexRolloutLineageGroup(
                rootSessionId: rootId,
                memberSessionIds: ordered.map(\.sessionId)
            )
        }.sorted {
            let lhs = byId[$0.rootSessionId]
            let rhs = byId[$1.rootSessionId]
            if lhs?.startedAt != rhs?.startedAt {
                return (lhs?.startedAt ?? .distantPast) < (rhs?.startedAt ?? .distantPast)
            }
            return $0.rootSessionId < $1.rootSessionId
        }
    }

    /// Maps each open rollout path in `lsof -F pn` output to its owning Codex PID.
    public static func owningPids(fromLsof output: String, sessionsRoot: String) -> [String: Int] {
        var currentPID: Int?
        var owners: [String: Int] = [:]

        for rawLine in output.split(whereSeparator: \.isNewline) {
            guard let tag = rawLine.first else { continue }
            let value = String(rawLine.dropFirst())
            if tag == "p" {
                currentPID = Int(value)
            } else if tag == "n",
                      let currentPID,
                      value.hasPrefix(sessionsRoot),
                      value.hasSuffix(".jsonl") {
                owners[value] = owners[value] ?? currentPID
            }
        }
        return owners
    }

    public static func selectVisibleRollouts(
        recentPaths: [String],
        openPaths: Set<String>,
        previousSessionIds: Set<String>
    ) -> CodexRolloutSelection {
        // Resumes can create multiple files for one UUID. Choose the owned
        // file before parsing, not whichever lexical path the scanner sees first.
        // Without ownership, the newest timestamp-prefixed path is deterministic.
        let candidates = Set(recentPaths).union(openPaths)
        let bySession = Dictionary(grouping: candidates, by: sessionId(fromRolloutPath:))
        let visiblePaths = bySession.values.compactMap { paths in
            paths.sorted {
                if openPaths.contains($0) != openPaths.contains($1) {
                    return openPaths.contains($0)
                }
                return $0 > $1
            }.first
        }.sorted()
        let visibleSessionIds = Set(visiblePaths.map(sessionId(fromRolloutPath:)))

        return CodexRolloutSelection(
            visiblePaths: visiblePaths,
            visibleSessionIds: visibleSessionIds,
            missingSessionIds: previousSessionIds.subtracting(visibleSessionIds)
        )
    }

    /// A UUID can resume into a different file whose size is greater than the
    /// old offset. Only the same selected path may reuse incremental state.
    public static func parserState(
        existing: CodexParserState?,
        previousPath: String?,
        selectedPath: String
    ) -> CodexParserState {
        guard previousPath == selectedPath, let existing else { return CodexParserState() }
        return existing
    }

    public static func shouldDisplayParsedRollout(
        isOpen: Bool,
        currentTaskIsActive: Bool
    ) -> Bool {
        isOpen || currentTaskIsActive
    }

    public static func selectDisplayableParsedRollouts(
        candidates: [CodexParsedRolloutState],
        previousSessionIds: Set<String>
    ) -> CodexParsedRolloutSelection {
        let displayable = candidates.filter {
            shouldDisplayParsedRollout(
                isOpen: $0.isOpen,
                currentTaskIsActive: $0.currentTaskIsActive
            )
        }
        let displayPaths = displayable.map(\.path).sorted()
        let displaySessionIds = Set(displayable.map(\.sessionId))

        return CodexParsedRolloutSelection(
            displayPaths: displayPaths,
            displaySessionIds: displaySessionIds,
            missingSessionIds: previousSessionIds.subtracting(displaySessionIds)
        )
    }

    public static func sessionId(fromRolloutPath path: String) -> String {
        let filename = (path as NSString).lastPathComponent
        let name = String(filename.dropLast(6)) // remove .jsonl
        let afterPrefix = String(name.dropFirst(8)) // remove "rollout-"

        if afterPrefix.count > 20 {
            return String(afterPrefix.dropFirst(20))
        }
        return name
    }

    // MARK: - Rollout-file window selection (F-097 item 7)
    //
    // Two similar-looking selectors with DELIBERATELY different semantics.
    // The scan service enumerates rollout files (IO); these decide which of
    // them matter. Keep the two rules apart: collapsing them onto one window
    // recreates the F-078 quota blackout (a finished rollout must not linger
    // as a session ROW, but the weekly window it reported stays valid for
    // days and is a sparsely-used machine's only quota evidence).

    public struct DatedFile: Equatable {
        public let path: String
        public let modDate: Date

        public init(path: String, modDate: Date) {
            self.path = path
            self.modDate = modDate
        }
    }

    /// Account-quota harvest: newest-first within `window` of now, bounded to
    /// `limit` files, NO clustering — quota is an account fact, so an isolated
    /// one-shot turn hours after the previous one is exactly the reading that
    /// matters.
    public static func quotaHarvestSelection(
        files: [DatedFile],
        now: Date,
        window: TimeInterval,
        limit: Int
    ) -> [DatedFile] {
        Array(
            files
                .filter { now.timeIntervalSince($0.modDate) < window }
                .sorted { $0.modDate > $1.modDate }
                .prefix(max(0, limit))
        )
    }

    /// Session-visibility candidates: within `window` of now AND clustered to
    /// within `clusterWindow` of the newest such file — a stale rollout from
    /// hours ago must not ride back in as a dashboard row beside a live one.
    public static func recentSessionSelection(
        files: [DatedFile],
        now: Date,
        window: TimeInterval,
        clusterWindow: TimeInterval
    ) -> [String] {
        let recent = files.filter { now.timeIntervalSince($0.modDate) < window }
        guard let newestMod = recent.max(by: { $0.modDate < $1.modDate })?.modDate else { return [] }
        return recent
            .filter { newestMod.timeIntervalSince($0.modDate) < clusterWindow }
            .map(\.path)
    }
}
