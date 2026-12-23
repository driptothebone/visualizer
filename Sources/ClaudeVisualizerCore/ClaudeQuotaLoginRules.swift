import Foundation

/// Safe source health, independent from the timestamp of a quota observation.
public enum ClaudeQuotaReadFailure: String, Codable, Sendable, CaseIterable {
    case absent, expired, timeout, transport
    case accessBlocked = "access_blocked"
    case http401 = "http_401"
    case httpRefused = "http_refused"
    case invalidResponse = "invalid_response"

    public var message: String {
        switch self {
        case .absent: return "Claude credential unavailable · waiting for Claude"
        case .expired: return "Claude credential expired · waiting for Claude refresh"
        case .accessBlocked: return "Claude credential access blocked · approval may be needed"
        case .timeout: return "Claude usage read timed out · retrying"
        case .http401: return "Claude usage credential refused · waiting for Claude"
        case .httpRefused: return "Claude usage request refused · retrying"
        case .transport: return "Claude usage connection unavailable · retrying"
        case .invalidResponse: return "Claude usage response unavailable · retrying"
        }
    }

    public static func decode(_ data: Data?) -> Self? {
        guard let data else { return .transport }
        struct Envelope: Decodable { let ok: Bool; let reason: String? }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return .invalidResponse }
        if envelope.ok { return nil }
        return envelope.reason.flatMap(Self.init(rawValue:)) ?? .invalidResponse
    }
}

public struct ClaudeQuotaReadHealth: Codable, Equatable, Sendable {
    public let failureCode: ClaudeQuotaReadFailure?
    public let attemptedAt: Date
    public init(failureCode: ClaudeQuotaReadFailure?, attemptedAt: Date) {
        self.failureCode = failureCode
        self.attemptedAt = attemptedAt
    }

    /// A validated complete response supersedes older missing/reset windows;
    /// a failed attempt (or a frozen success) is not evidence of current usage.
    public func isCurrentSuccess(now: Date) -> Bool {
        failureCode == nil && attemptedAt <= now
            && now.timeIntervalSince(attemptedAt) < DomainTiming.Claude.quotaCacheTTL
    }
}

/// 1.3.30 (owner): when Claude's account usage cannot be read because Claude
/// Code's sign-in is missing or expired, the Claude limit rows say so instead
/// of showing empty or 0% bars. The state is decided ONLY from the read-only
/// probe's own envelope (`ClaudeReadOnlyUsageProbe` emits
/// `{"ok": false, "reason": "signed_out"}`); nothing here reads, refreshes or
/// inspects a credential.
public enum ClaudeQuotaLoginRules {
    /// The probe's reason for "no usable Claude sign-in".
    public static let signedOutReason = "signed_out"

    /// The short state a waiting limit row shows (native and web).
    public static let waitingText = "Waiting for Claude login"

    private struct Envelope: Decodable {
        let ok: Bool?
        let reason: String?
    }

    /// True when the probe output says the Claude sign-in is missing/expired.
    /// Any other failure (network, malformed output, a timeout) is NOT a login
    /// problem and keeps the ordinary "—" / "No recent reading".
    public static func probeReportsSignedOut(_ data: Data?) -> Bool {
        guard let data, let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return false }
        return envelope.ok == false && envelope.reason == signedOutReason
    }

    /// A row reads "Waiting for Claude login" only while the probe reports a
    /// missing sign-in AND the row has no usable reading of its own: a fresh
    /// status-line or same-account peer reading still shows its percentage.
    public static func showsWaiting(signedOut: Bool, value: RateLimitDisplayValue) -> Bool {
        signedOut && value.percentage == nil
    }

    /// When EVERY shown row is waiting, the surface says it once, on one row
    /// naming the rows it stands for ("5-hour · Weekly · Fable · weekly"), instead of
    /// repeating the same sentence under each label. Nil when any row has a
    /// reading of its own (each waiting row then says it itself) or none shows.
    public static func combinedWaitingLabel(signedOut: Bool, rows: [(label: String, value: RateLimitDisplayValue)]) -> String? {
        guard !rows.isEmpty, rows.allSatisfy({ showsWaiting(signedOut: signedOut, value: $0.value) }) else { return nil }
        return rows.map(\.label).joined(separator: " · ")
    }
}
