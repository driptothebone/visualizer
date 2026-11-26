import Foundation

/// Local history is deliberately not a RateLimits/connector observation: restoring
/// it can never grant current authority, drive an alert, or refresh a timestamp.
public struct QuotaHistoryScope: Codable, Hashable, Sendable {
    public let provider: String
    public let source: String
    public let profile: String

    public init(provider: String, source: String, profile: String) {
        self.provider = provider
        self.source = source
        self.profile = profile
    }
}

public struct QuotaHistoryRecord: Codable, Equatable, Sendable {
    public let scope: QuotaHistoryScope
    public let account: String
    public let windowID: String
    public let durationMinutes: Int?
    public let percentage: Int
    public let observedAt: Date
    public let resetsAt: Date?

    public init(scope: QuotaHistoryScope, account: String, windowID: String, durationMinutes: Int?,
                percentage: Int, observedAt: Date, resetsAt: Date?) {
        self.scope = scope
        self.account = account
        self.windowID = windowID
        self.durationMinutes = durationMinutes
        self.percentage = percentage
        self.observedAt = observedAt
        self.resetsAt = resetsAt
    }
}

public struct QuotaHistoryValue: Sendable {
    public let record: QuotaHistoryRecord
    /// Unknown identity is explicitly historical, never the current account.
    public let ownershipVerified: Bool
    public let currentUnknown: Bool
}

/// The only historical shape allowed into UI/export. Ownership is a boolean;
/// neither account correlators nor local profile identity leave the store.
public struct QuotaHistoryPresentation: Encodable, Equatable, Sendable {
    // `limitID` is the existing dashboard-safe product/window identity key.
    private enum CodingKeys: String, CodingKey {
        case provider, source, durationMinutes, percentage, observedAt, resetsAt, ownershipVerified, currentUnknown
        case windowID = "limitID"
    }
    public let provider: String
    public let source: String
    public let windowID: String
    public let durationMinutes: Int?
    public let percentage: Int
    public let observedAt: Date
    public let resetsAt: Date?
    public let ownershipVerified: Bool
    public let currentUnknown: Bool

    public init(_ value: QuotaHistoryValue) {
        provider = value.record.scope.provider
        source = value.record.scope.source
        windowID = value.record.windowID
        durationMinutes = value.record.durationMinutes
        percentage = value.record.percentage
        observedAt = value.record.observedAt
        resetsAt = value.record.resetsAt
        ownershipVerified = value.ownershipVerified
        currentUnknown = !(value.ownershipVerified && ["claude", "codex"].contains(provider)
            && (["weekly", "fableWeekly"].contains(windowID) || (provider == "codex" && windowID == "codex" && (durationMinutes ?? 0) >= 1440)) && resetsAt != nil)
    }

    /// Account-verified weekly history obeys the same reset-only rule as memory.
    public func weeklyPercentage(now: Date) -> Int? {
        guard ownershipVerified, ["claude", "codex"].contains(provider),
              (["weekly", "fableWeekly"].contains(windowID) || (provider == "codex" && windowID == "codex" && (durationMinutes ?? 0) >= 1440)),
              observedAt <= now, let resetsAt else { return nil }
        return resetsAt <= now ? 0 : percentage
    }
}

public struct QuotaHistoryWindowIdentity: Hashable, Sendable {
    public let provider: String
    public let windowID: String
    public let durationMinutes: Int?

    public init(provider: String, windowID: String, durationMinutes: Int?) {
        self.provider = provider
        // Only the documented account bucket may share the legacy identity.
        // A named model bucket must never borrow the account-wide window.
        if provider == "codex" && windowID == "codex" && durationMinutes == 300 {
            self.windowID = "fiveHour"
        } else if provider == "codex" && windowID == "codex" && durationMinutes == 10080 {
            self.windowID = "weekly"
        } else { self.windowID = windowID }
        self.durationMinutes = durationMinutes
    }
}

public enum QuotaHistoryPolicy {
    /// Current evidence includes a genuinely observed zero. It does not include
    /// stale/effective zeroes. Restored history never supplies current evidence.
    public static func select(_ values: [QuotaHistoryValue], current: Set<QuotaHistoryWindowIdentity>) -> [QuotaHistoryPresentation] {
        // Per-scope reads are not enough: two individually unambiguous
        // sources can still belong to different accounts of the same provider.
        let ambiguous = Set(Dictionary(grouping: values, by: { $0.record.scope.provider }).compactMap { provider, rows in
            rows.contains(where: { !$0.ownershipVerified })
                && Set(rows.map { NetworkStateProjection.accountPseudonym($0.record.account) }).count > 1 ? provider : nil
        })
        // Every usage-api record is written only after a validated full Claude
        // response. Its observation time also supersedes an older five-hour
        // window omitted by that response. Persisted weekly/Fable observations
        // preserve this evidence across restart and subsequent failed reads.
        let claudeSuccesses = values.filter { $0.record.scope.provider == "claude"
            && $0.record.scope.source == "usage-api" && $0.ownershipVerified }
        var selected: [QuotaHistoryWindowIdentity: QuotaHistoryPresentation] = [:]
        for value in values where !ambiguous.contains(value.record.scope.provider) {
            let row = QuotaHistoryPresentation(value)
            if row.provider == "claude", row.windowID == "fiveHour", value.ownershipVerified,
               claudeSuccesses.contains(where: {
                   NetworkStateProjection.accountPseudonym($0.record.account) == NetworkStateProjection.accountPseudonym(value.record.account)
                       && $0.record.observedAt > row.observedAt
               }) { continue }
            let key = QuotaHistoryWindowIdentity(provider: row.provider, windowID: row.windowID, durationMinutes: row.durationMinutes)
            guard !current.contains(key) else { continue }
            if let old = selected[key], old.observedAt >= row.observedAt { continue }
            selected[key] = row
        }
        return selected.values.sorted {
            if $0.provider != $1.provider { return $0.provider < $1.provider }
            if $0.durationMinutes != $1.durationMinutes { return ($0.durationMinutes ?? Int.max) < ($1.durationMinutes ?? Int.max) }
            return $0.windowID < $1.windowID
        }
    }
}

/// One bounded, sanitized, versioned local last-success file. The caller owns
/// serialization (the app uses its MainActor) and supplies time and location.
public final class QuotaHistoryStore {
    private struct Envelope: Codable {
        let version: Int
        let records: [QuotaHistoryRecord]
    }
    public static let maximumRecords = 256
    public static let maximumBytes = 256 * 1024
    private let url: URL
    private var records: [QuotaHistoryRecord] = []

    public init(url: URL, now: Date) {
        self.url = url
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? Int, size <= Self.maximumBytes,
              let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.version == 1, envelope.records.count <= Self.maximumRecords,
              envelope.records.allSatisfy({ Self.valid($0, now: now) }) else { return }
        records = envelope.records
    }

    /// Only validated successes enter here. Empty/sparse reads never delete a
    /// different window; a newer observation may lower a percentage, including 0.
    public func record(_ successes: [QuotaHistoryRecord], now: Date) throws {
        var next = records
        for row in successes where Self.valid(row, now: now) {
            let index = next.firstIndex {
                $0.scope == row.scope && $0.account == row.account
                    && $0.windowID == row.windowID && $0.durationMinutes == row.durationMinutes
            }
            if let index {
                if row.observedAt > next[index].observedAt { next[index] = row }
            } else { next.append(row) }
        }
        next = Array(next.sorted { $0.observedAt > $1.observedAt }.prefix(Self.maximumRecords))
        guard next != records else { return }
        let data = try JSONEncoder().encode(Envelope(version: 1, records: next))
        guard data.count <= Self.maximumBytes else { return }
        try SecureAtomicFileWriter.write(data, to: url, createPrivateParent: true)
        records = next
    }

    public func revokePeer(_ peerID: String) throws {
        let next = records.filter { !($0.scope.source == "peer" && $0.scope.profile == peerID) }
        guard next != records else { return }
        let data = try JSONEncoder().encode(Envelope(version: 1, records: next))
        try SecureAtomicFileWriter.write(data, to: url, createPrivateParent: true)
        records = next
    }

    public func read(scope: QuotaHistoryScope, account: String?, since: Date?, now: Date) -> [QuotaHistoryValue] {
        // Do not pick a "likely" owner if identity is absent. A distinct,
        // explicitly unverified history channel is allowed only for ONE owner.
        let scoped = records.filter {
            $0.scope == scope && Self.valid($0, now: now)
                && (since == nil || $0.observedAt >= since!)
                && (account == nil || NetworkStateProjection.accountPseudonym($0.account)
                    == NetworkStateProjection.accountPseudonym(account!))
        }
        guard account != nil || Set(scoped.map { NetworkStateProjection.accountPseudonym($0.account) }).count == 1 else { return [] }
        return scoped.sorted {
            if $0.durationMinutes != $1.durationMinutes { return ($0.durationMinutes ?? Int.max) < ($1.durationMinutes ?? Int.max) }
            return $0.windowID < $1.windowID
        }.map { QuotaHistoryValue(record: $0, ownershipVerified: account != nil, currentUnknown: true) }
    }

    /// Account inventory presentation. Local history is limited to currently
    /// discovered accounts; a single unverified historical owner is permitted
    /// before discovery finishes. Peer history stays in the active pairing.
    public func accountRecords(provider: String, localAccounts: Set<String>, peerID: String?, now: Date) -> [QuotaHistoryRecord] {
        let keys = Set(localAccounts.map(NetworkStateProjection.accountPseudonym))
        let local = records.filter { $0.scope.provider == provider && $0.scope.source != "peer" && Self.valid($0, now: now) }
        let unambiguous = Set(local.map { NetworkStateProjection.accountPseudonym($0.account) }).count == 1
        return records.filter { row in
            guard row.scope.provider == provider, Self.valid(row, now: now) else { return false }
            if row.scope.source == "peer" { return peerID != nil && row.scope.profile == peerID }
            return keys.contains(NetworkStateProjection.accountPseudonym(row.account)) || (keys.isEmpty && unambiguous)
        }
    }

    private static func valid(_ row: QuotaHistoryRecord, now: Date) -> Bool {
        func code(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 128
                && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || [45, 46, 95].contains($0) }
        }
        func digest(_ value: String) -> Bool {
            value.utf8.count == 20 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        return ["claude", "codex", "glm", "kimi"].contains(row.scope.provider)
            && ["usage-api", "statusline", "rollout", "hermes", "account-api", "connector", "peer"].contains(row.scope.source)
            && (row.scope.profile == "local" || digest(row.scope.profile))
            && (digest(row.account) || (row.account.hasPrefix("pa2-") && row.account.count == 68
                && row.account.dropFirst(4).allSatisfy { "0123456789abcdef".contains($0) })) && code(row.windowID)
            && (row.durationMinutes == nil || (1...525600).contains(row.durationMinutes!))
            && (0...100).contains(row.percentage)
            && row.observedAt.timeIntervalSince1970.isFinite
            && row.observedAt.timeIntervalSince1970 > 0 && row.observedAt <= now
            && (row.resetsAt == nil || (row.resetsAt!.timeIntervalSince1970.isFinite
                && row.resetsAt!.timeIntervalSince1970 > 0
                && row.resetsAt!.timeIntervalSince(row.observedAt) <= 366 * 86400))
    }
}
