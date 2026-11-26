import Foundation

/// Keeps one provider-level quota tied to the account used by the intended
/// Hermes profile. Another profile may supply the observation only when its
/// stable, non-secret account fingerprint matches the target account.
public enum HermesCodexAccountSelectionRules {
    public enum LocalQuotaSource: Equatable, Sendable {
        /// Plan 5: the official app-server lane, preferred when it is observed.
        case appServer
        case rollout
        case hermes
    }

    public struct LocalQuotaSelection: Sendable {
        public let source: LocalQuotaSource
        public let accountFingerprint: String?
        public let rateLimits: RateLimits
    }


    /// Chooses one local Codex quota lane without combining observations whose
    /// account relationship cannot be proved. Rollout events carry no stable
    /// account fingerprint, so an identified Hermes account snapshot supersedes
    /// that entire lane rather than merging individual windows by freshness.
    ///
    /// Plan 5 adds the official app-server lane AHEAD of both, and only when it
    /// is genuinely observed (`appServerState == .fresh`) and account-identified:
    /// an unidentified, stale, unsupported or signed-out connector never
    /// displaces the accepted local lanes, and a disabled connector (the
    /// default) changes nothing at all.
    public static func selectLocalRateLimits(
        rollout: RateLimits?,
        hermes: RateLimits?,
        hermesAccountFingerprint: String?,
        appServer: RateLimits? = nil,
        appServerAccountFingerprint: String? = nil,
        appServerState: SubscriptionConnectorState? = nil,
        rolloutAccountFingerprint: String? = nil,
        now: Date = Date()
    ) -> LocalQuotaSelection? {
        if let appServer,
           let fingerprint = normalizedFingerprint(appServerAccountFingerprint),
           appServerState == .fresh {
            return LocalQuotaSelection(
                source: .appServer,
                accountFingerprint: fingerprint,
                rateLimits: appServer
            )
        }
        if let hermes,
           let fingerprint = normalizedFingerprint(hermesAccountFingerprint) {
            // Retained Hermes evidence may expire while a CLI reports a fresh
            // weekly window. Prefer that whole lane only with independent proof
            // that it belongs to the SAME account; never merge unrelated windows.
            if let rollout,
               normalizedFingerprint(rolloutAccountFingerprint) == fingerprint,
               hermes.sevenDay.map({ $0.isStale(now: now) }) ?? true,
               let weekly = rollout.sevenDay, !weekly.isStale(now: now) {
                return LocalQuotaSelection(source: .rollout, accountFingerprint: fingerprint, rateLimits: rollout)
            }
            return LocalQuotaSelection(
                source: .hermes,
                accountFingerprint: fingerprint,
                rateLimits: hermes
            )
        }
        guard let rollout else { return nil }
        return LocalQuotaSelection(
            source: .rollout,
            accountFingerprint: nil,
            rateLimits: rollout
        )
    }

    private static func normalizedFingerprint(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    public struct Probe: Sendable {
        public let profileName: String
        public let accountFingerprint: String?
        public let rateLimits: RateLimits?

        public init(profileName: String, accountFingerprint: String?, rateLimits: RateLimits?) {
            self.profileName = profileName
            self.accountFingerprint = accountFingerprint
            self.rateLimits = rateLimits
        }
    }

    public struct Selection: Sendable {
        public let targetProfileName: String
        public let observedProfileName: String
        public let accountFingerprint: String?
        public let rateLimits: RateLimits
    }

    public static func shouldThrottleAttempt(
        lastAttemptAt: Date?,
        lastAttemptTargetProfileName: String?,
        targetProfileName: String,
        now: Date,
        retryInterval: TimeInterval
    ) -> Bool {
        guard let lastAttemptAt,
              lastAttemptTargetProfileName == targetProfileName else { return false }
        let age = now.timeIntervalSince(lastAttemptAt)
        return age >= 0 && age < retryInterval
    }

    public static func select(orderedProfiles: [String], probes: [Probe]) -> Selection? {
        let probesByProfile = Dictionary(uniqueKeysWithValues: probes.map { ($0.profileName, $0) })
        guard let target = orderedProfiles.compactMap({ probesByProfile[$0] }).first else {
            return nil
        }

        guard let fingerprint = target.accountFingerprint, !fingerprint.isEmpty else {
            return nil
        }
        for profileName in orderedProfiles {
            guard let probe = probesByProfile[profileName],
                  probe.accountFingerprint == fingerprint,
                  let rateLimits = probe.rateLimits else { continue }
            return Selection(
                targetProfileName: target.profileName,
                observedProfileName: profileName,
                accountFingerprint: fingerprint,
                rateLimits: rateLimits
            )
        }
        return nil
    }
}
