import Foundation
import ClaudeVisualizerCore

/// Polls Claude's account usage endpoint through a bounded read-only child.
/// The child never recovers credentials or writes Claude state. Bounded source
/// health is separate from the last successful observation; failed current reads
/// cannot be hidden by the success cache or mislabelled as a sign-out.
actor ClaudeQuotaScanService {
    enum ScanResult: Sendable {
        case observation(RateLimits)
        case unavailable(health: ClaudeQuotaReadHealth, lastKnown: RateLimits? = nil)
    }

    private struct Envelope: Decodable {
        let ok: Bool
    }

    private let probe: @Sendable (URL) -> Data?

    init(probe: (@Sendable (URL) -> Data?)? = nil) {
        self.probe = probe ?? { Self.runProbe($0) }
    }

    private nonisolated static func runProbe(_ claudeHome: URL) -> Data? {
        QuotaProcessBridge.run(
            executable: "/usr/bin/python3",
            arguments: ["-I", "-c", ClaudeReadOnlyUsageProbe.script],
            environment: ["CLAUDE_HOME": claudeHome.path,
                          "HOME": FileManager.default.homeDirectoryForCurrentUser.path],
            timeout: DomainTiming.Claude.quotaProcessTimeout
        )
    }

    private var lastAttemptAt: Date?
    private var cachedRateLimits: RateLimits?
    private var cachedAt: Date?
    /// The last attempt's verdict, repeated between throttled attempts.
    private(set) var health: ClaudeQuotaReadHealth?
    private var scope: String?


    func scanIfNeeded(claudeHome: URL, scope: String = "local", now: Date = Date()) -> ScanResult {
        let nextScope = claudeHome.path + "|" + scope
        if self.scope != nextScope {
            self.scope = nextScope
            cachedRateLimits = nil
            cachedAt = nil
            lastAttemptAt = nil
            health = nil
        }
        // Age changes authority, not retention. Only clock reversal or a
        // changed account/home may invalidate the retained observation.
        if let cachedAt, now.timeIntervalSince(cachedAt) < 0 {
            cachedRateLimits = nil
            self.cachedAt = nil
        }

        let retryInterval = cachedRateLimits == nil || health?.failureCode != nil
            ? min(DomainTiming.Claude.quotaPollInterval, 30)
            : DomainTiming.Claude.quotaPollInterval
        if let lastAttemptAt,
           now.timeIntervalSince(lastAttemptAt) >= 0,
           now.timeIntervalSince(lastAttemptAt) < retryInterval {
            if let health, health.failureCode != nil { return .unavailable(health: health, lastKnown: cachedRateLimits?.withholdingCurrentRead()) }
            return cachedRateLimits.map(ScanResult.observation)
                ?? .unavailable(health: health ?? .init(failureCode: .invalidResponse, attemptedAt: lastAttemptAt))
        }
        lastAttemptAt = now

        let output = probe(claudeHome)
        let failure = ClaudeQuotaReadFailure.decode(output)
        health = .init(failureCode: failure, attemptedAt: now)
        guard let data = output, let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
           envelope.ok,
           let limits = ClaudeUsageRules.decodeRateLimits(data, observedAt: now) else {
            let failedHealth = ClaudeQuotaReadHealth(failureCode: failure ?? .invalidResponse, attemptedAt: now)
            health = failedHealth
            // An explicit missing sign-in is not a missed provider poll.
            if failedHealth.failureCode == .absent { cachedRateLimits = nil; cachedAt = nil }
            return .unavailable(health: failedHealth, lastKnown: cachedRateLimits?.withholdingCurrentRead())
        }

        cachedRateLimits = limits
        cachedAt = now
        return .observation(limits)
    }
}