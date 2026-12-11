import Foundation

/// Presentation facts shared by local rows and the exported wire. This is not
/// an ingestion/accounting model: transport caps never change root counts.
public struct LiveSessionSnapshot: Sendable {
    public struct Row: Equatable, Sendable {
        public let id: String
        public let provider: String
        public let displayName: String
        public let status: String
        public let operationalState: String
        public let activeAgentCount: Int
        public let runTimerStart: Date?
        public let profile: HermesConversationMetadata?
        public var contextFraction: Double?
        public var lastActivityAt: Date?
        public let sourceObservedAt: Date?
        /// The tool's own lifecycle, where its source records one (#11).
        public var lifecycle: SessionLifecycle?

        public init(id: String, provider: String, displayName: String, status: String,
                    profile: HermesConversationMetadata? = nil, contextFraction: Double? = nil,
                    lastActivityAt: Date? = nil, sourceObservedAt: Date? = nil,
                    operationalState: String? = nil, activeAgentCount: Int = 0, runTimerStart: Date? = nil,
                    lifecycle: SessionLifecycle? = nil) {
            self.lifecycle = lifecycle
            self.id = id; self.provider = provider; self.displayName = displayName
            self.status = operationalState == "agentsWorking" && status == "working" ? "available" : status
            self.operationalState = operationalState ?? ExternalStateRules.operationalState(rosterStatus: status, activeChildAgentCount: activeAgentCount)
            self.activeAgentCount = activeAgentCount
            self.runTimerStart = self.status == "working" && self.operationalState == "working" ? runTimerStart : nil
            self.profile = profile
            self.contextFraction = contextFraction; self.lastActivityAt = lastActivityAt
            self.sourceObservedAt = sourceObservedAt
        }
        public var availabilityLabel: String {
            if let refined = SessionLifecycle.availabilityLabel(status: status, operationalState: operationalState,
                                                                lifecycle: lifecycle) {
                return refined
            }
            return ExternalStateRules.availabilityLabel(status: status, operationalState: operationalState, activeAgents: activeAgentCount)
        }
        public var groupKey: String { profile?.profileID ?? "\(provider):\(id)" }
        public var groupLabel: String { profile?.profileLabel ?? displayName }
    }

    public let orderedRows: [Row]
    public let transportedRows: [Row]
    public let counts: ExternalStateRules.Counts

    public init(rows: [Row], transportCap: Int = .max) {
        counts = ExternalStateRules.counts(for: rows.map(\.status))
        // Group BEFORE state partitioning. A working conversation promotes its
        // entire profile; children do not get split into separate state lanes.
        let groups = Dictionary(grouping: rows, by: \.groupKey)
        let ordered = groups.values.sorted { lhs, rhs in
            let a = lhs.first!, b = rhs.first!
            let aDead = lhs.allSatisfy { $0.status == "dead" }
            let bDead = rhs.allSatisfy { $0.status == "dead" }
            if aDead != bDead { return !aDead }
            let aWorking = lhs.contains { $0.status == "working" }
            let bWorking = rhs.contains { $0.status == "working" }
            if aWorking != bWorking { return aWorking }
            let nameOrder = Self.compareNames(a.groupLabel, b.groupLabel)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return Self.compareNames(a.groupKey, b.groupKey) == .orderedAscending
        }.flatMap { group in
            group.sorted {
                let a = $0.profile?.ordinal ?? 0, b = $1.profile?.ordinal ?? 0
                if a != b { return a < b }
                return Self.compareNames($0.id, $1.id) == .orderedAscending
            }
        }
        orderedRows = ordered
        transportedRows = Array(ordered.prefix(max(0, transportCap)))
    }

    /// Locale-independent case-insensitive Unicode-scalar ordering. JS uses the
    /// same lowercasing/scalar comparison, not the browser's locale collation.
    public static func compareNames(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = lhs.lowercased().unicodeScalars.map(\.value)
        let b = rhs.lowercased().unicodeScalars.map(\.value)
        if a == b { return .orderedSame }
        return a.lexicographicallyPrecedes(b) ? .orderedAscending : .orderedDescending
    }
}

public extension PeerSession {
    var liveSnapshot: LiveSessionSnapshot.Row {
        .init(id: id, provider: provider ?? "claude", displayName: name,
              status: status ?? "unknown", profile: hermesConversation,
              contextFraction: contextFraction, lastActivityAt: timestamps?.lastActiveAt,
              sourceObservedAt: timestamps?.sourceObservedAt, operationalState: operationalState,
              activeAgentCount: (children ?? []).filter(\.isWorking).count, runTimerStart: runTimerStart,
              lifecycle: lifecycle)
    }
}
