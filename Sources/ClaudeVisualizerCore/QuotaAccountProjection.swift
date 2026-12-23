import Foundation

/// One account/window, not one source or one live conversation. Both local
/// fingerprints and already-pseudonymized peer identities have the SAME key.
/// Validity is computed once here and exported; clients need not infer it.
public enum QuotaAccountProjection {
    public enum Reason: String, Codable, Sendable { case current, sourceUnavailable, observationTooOld, windowExpired, clockSkew }
    public struct Candidate: Sendable {
        public let account: String
        public let label: String
        public let source: String
        public let percentage: Int
        public let observedAt: Date
        public let resetsAt: Date
        public let windowID: String
        public let duration: TimeInterval
        public let currentReadSucceeded: Bool
        public let maximumAge: TimeInterval
        public init(account: String, label: String, source: String, percentage: Int, observedAt: Date, resetsAt: Date,
                    windowID: String, duration: TimeInterval, currentReadSucceeded: Bool, maximumAge: TimeInterval) {
            self.account = account; self.label = label; self.source = source; self.percentage = percentage
            self.observedAt = observedAt; self.resetsAt = resetsAt; self.windowID = windowID; self.duration = duration
            self.currentReadSucceeded = currentReadSucceeded; self.maximumAge = maximumAge
        }
    }
    public struct Value: Codable, Sendable, Identifiable {
        public let account: String
        public let label: String
        public let source: String
        public let percentage: Int
        public let observedAt: Date
        public let resetsAt: Date
        public let windowID: String
        public let validUntil: Date
        public let reason: Reason
        public let isCurrent: Bool
        public var id: String { account + "|" + windowID }
    }
    public static func select(_ candidates: [Candidate], now: Date) -> [Value] {
        let groups = Dictionary(grouping: candidates.filter {
            !$0.account.isEmpty && (0...100).contains($0.percentage) && $0.duration > 0 && $0.maximumAge >= 0
        }) { NetworkStateProjection.accountPseudonym($0.account) + "|" + $0.windowID }
        return groups.values.compactMap { rows in
            // A known newer window supersedes the old one even when an old
            // peer snapshot was fetched again recently. No synthetic zero.
            let knownStart = rows.map { $0.resetsAt.addingTimeInterval(-$0.duration) }.max() ?? .distantPast
            let eligible = rows.filter {
                knownStart.timeIntervalSince($0.resetsAt.addingTimeInterval(-$0.duration))
                    <= DomainTiming.RateWindow.sameWindowResetTolerance
            }
            guard let chosen = eligible.sorted(by: {
                let lhs = $0.observedAt <= now && ($0.duration >= 86400 || ($0.currentReadSucceeded && $0.resetsAt > now && $0.observedAt.addingTimeInterval($0.maximumAge) >= now))
                let rhs = $1.observedAt <= now && ($1.duration >= 86400 || ($1.currentReadSucceeded && $1.resetsAt > now && $1.observedAt.addingTimeInterval($1.maximumAge) >= now))
                if lhs != rhs { return lhs }
                if $0.observedAt != $1.observedAt { return $0.observedAt > $1.observedAt }
                if $0.resetsAt != $1.resetsAt { return $0.resetsAt > $1.resetsAt }
                return $0.source < $1.source
            }).first else { return nil }
            let validity = QuotaWindowValidity(window: RateLimits.RateWindow(usedPercentage: chosen.percentage,
                resetsAt: chosen.resetsAt, windowType: chosen.duration >= 86400 ? .sevenDay : .fiveHour,
                canBeStaleImmediatelyAfterReset: false, observedAt: chosen.observedAt, maximumObservationAge: chosen.maximumAge),
                source: chosen.source, currentReadSucceeded: chosen.currentReadSucceeded, now: now)
            return Value(account: NetworkStateProjection.accountPseudonym(chosen.account), label: chosen.label, source: chosen.source,
                percentage: chosen.duration >= 86400 && chosen.resetsAt <= now ? 0 : chosen.percentage, observedAt: chosen.observedAt, resetsAt: chosen.resetsAt, windowID: chosen.windowID, validUntil: validity.validUntil, reason: validity.reason, isCurrent: validity.isCurrent)
        }.sorted { $0.label == $1.label ? $0.id < $1.id : $0.label < $1.label }
    }
}

public extension QuotaAccountProjection {
    /// #115: limits belong to the account, not to the Mac that read them. True
    /// only for a value the peer supplied for an account this Mac does not
    /// have; a same-account value the peer read last is still this Mac's
    /// account and carries no machine badge. `localAccounts` may hold raw
    /// fingerprints or pseudonyms (`accountPseudonym` keeps a pseudonym).
    static func isPeerOnlyAccount(_ value: Value, localAccounts: Set<String>) -> Bool {
        value.source == "peer" && !localAccounts.contains {
            NetworkStateProjection.accountPseudonym($0) == NetworkStateProjection.accountPseudonym(value.account)
        }
    }

    /// Whether a Codex row is rendered: the user's per-window preference, or
    /// force-shown at the alert floor while the reading is current. The one
    /// rule behind the popover rows, the compact lines and the heading badge.
    static func isVisible(_ value: Value, selection: RateLimitRowVisibility.Decision, now: Date) -> Bool {
        if value.isCurrent && value.validUntil > now && value.percentage >= RateLimitRowVisibility.alertFloorPercent { return true }
        return value.windowID == "fiveHour" ? selection.showFiveHour : selection.showWeekly
    }

    /// #115: the heading badge appears only when a row that is actually
    /// rendered (same visibility and alert-floor force-show as the rows) is
    /// another machine's account. A hidden peer-only row names no machine.
    static func displaysPeerOnlyAccount(_ values: [Value], localAccounts: Set<String>,
                                        selection: RateLimitRowVisibility.Decision, now: Date) -> Bool {
        values.contains { isVisible($0, selection: selection, now: now) && isPeerOnlyAccount($0, localAccounts: localAccounts) }
    }

    /// The row label for a peer candidate: this Mac's own name for an account
    /// it has (so the newest reading never renames the row after the machine
    /// that polled it), otherwise the other machine's account label.
    static func peerCandidateLabel(account: String, localAccounts: Set<String>,
                                   localLabels: [String: String], localFallback: String,
                                   peerAccountLabel: String) -> String {
        let key = NetworkStateProjection.accountPseudonym(account)
        guard localAccounts.contains(where: { NetworkStateProjection.accountPseudonym($0) == key }) else {
            return peerAccountLabel
        }
        return localLabels[key] ?? localFallback
    }
}

/// Shared export/native validity rule for a raw provider window. A failed read
/// never refreshes its observation time or turns an expired value into zero.
public struct QuotaWindowValidity: Codable, Sendable {
    public let validUntil: Date
    public let source: String
    public let reason: QuotaAccountProjection.Reason
    public let isCurrent: Bool

    public init(window: RateLimits.RateWindow, source: String, currentReadSucceeded: Bool = true, now: Date) {
        self.source = source
        validUntil = window.windowType == .sevenDay ? window.resetsAt : min(window.resetsAt, window.maximumObservationAge.flatMap { age in
            window.observedAt?.addingTimeInterval(age)
        } ?? window.resetsAt)
        if let observed = window.observedAt, observed > now { reason = .clockSkew }
        else if window.windowType == .sevenDay { reason = .current }
        else if window.resetsAt <= now { reason = .windowExpired }
        else if !currentReadSucceeded { reason = .sourceUnavailable }
        else if window.isStale(now: now) || validUntil < now { reason = .observationTooOld }
        else { reason = .current }
        isCurrent = reason == .current
    }
}
