import Foundation

/// Which Hermes profiles count as "in use" and how the roster is ordered.
///
/// A profile is in use while it is working, or while it holds context in a
/// session that is still OPEN. Context alone stopped being enough in s122, when
/// gateway-less sessions began carrying real context readings: a cron job's
/// two-minute session from the morning, or a local worker its orchestrator had
/// stopped, kept a few thousand tokens forever and sat in the "in use" group
/// ahead of the profiles the owner was actually talking to (owner report, s125).
/// Those sessions carry `endedAt`; an open conversation does not.
public enum HermesRosterRules {
    public static func isEngaged(hasActiveWork: Bool, isAlive: Bool, contextUsed: Int?, endedAt: Date?) -> Bool {
        if hasActiveWork { return true }
        guard isAlive, endedAt == nil else { return false }
        return (contextUsed ?? 0) > 0
    }

    /// Whether a profile row shows its selected session's context as a live
    /// reading (bar, "Available", export). An ENDED session's last reading is
    /// history, not a conversation in progress: showing it live made a row read
    /// "Available · 7K" while `isEngaged` (which requires an open session)
    /// sorted it with the idle roster and left it out of "in use" — owner
    /// report s129, J001's Telegram session reset. One rule for both keeps the
    /// label, the bar and the order in agreement.
    public static func carriesLiveContext(isWorking: Bool, endedAt: Date?) -> Bool {
        isWorking || endedAt == nil
    }

    public struct Entry: Equatable, Sendable {
        public let name: String
        public let isEngaged: Bool
        public let lastActiveAt: Date?

        public init(name: String, isEngaged: Bool, lastActiveAt: Date?) {
            self.name = name
            self.isEngaged = isEngaged
            self.lastActiveAt = lastActiveAt
        }
    }

    /// In-use profiles first, most recently active on top (the one being talked
    /// to leads); the idle roster below stays alphabetical so it never
    /// reshuffles. Ties and missing times fall back to the name.
    public static func precedes(_ a: Entry, _ b: Entry) -> Bool {
        if a.isEngaged != b.isEngaged { return a.isEngaged }
        if a.isEngaged {
            switch (a.lastActiveAt, b.lastActiveAt) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        }
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
}
