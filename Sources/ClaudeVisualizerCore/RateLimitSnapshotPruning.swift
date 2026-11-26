import Foundation

/// Bounded retention for captured statusline snapshots. The current hook uses
/// one filename per session; such a sole (newest) reading is always retained.
public enum RateLimitSnapshotPruning {
    public struct Snapshot: Sendable {
        public let name: String
        public let sessionID: String
        public let modifiedAt: Date

        public init(name: String, sessionID: String, modifiedAt: Date) {
            self.name = name
            self.sessionID = sessionID
            self.modifiedAt = modifiedAt
        }
    }

    public static func namesToRemove(_ snapshots: [Snapshot], now: Date,
                                     retentionDays: Int = 30) -> Set<String> {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        var newest: [String: Snapshot] = [:]
        for snapshot in snapshots where !snapshot.sessionID.isEmpty {
            if let previous = newest[snapshot.sessionID],
               (previous.modifiedAt > snapshot.modifiedAt ||
                (previous.modifiedAt == snapshot.modifiedAt && previous.name > snapshot.name)) {
                continue
            }
            newest[snapshot.sessionID] = snapshot
        }
        return Set(snapshots.compactMap { snapshot in
            guard snapshot.name.hasPrefix("rate-limits-"), snapshot.name.hasSuffix(".json"),
                  snapshot.modifiedAt < cutoff,
                  newest[snapshot.sessionID]?.name != snapshot.name else { return nil }
            return snapshot.name
        })
    }
}
