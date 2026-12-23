import Foundation

/// Production publication seams. These return presentation-only records, never
/// RateLimits or connector observations reconstructed from disk.
public enum QuotaHistoryCapture {
    /// Both configured routes identify one pairing. Route fallback cannot change
    /// ownership, while any configuration change produces a different namespace.
    public static func peerScope(enabled: Bool, lan: String, tailscale: String,
                                 authenticationRefused: Bool, credentialBlocked: Bool) -> String? {
        guard enabled, !authenticationRefused, !credentialBlocked,
              !PeerRules.addressCandidates(lan: lan, tailscale: tailscale).isEmpty else { return nil }
        return AccountFingerprintRules.fingerprint(forStableIdentity: "quota-peer-v1|\(lan)|\(tailscale)")
    }

    public static func peer(_ peer: PeerRateLimits?, provider: String, peerID: String,
                            localAccount: String?, local: RateLimits?, now: Date, allowDistinctAccount: Bool = false) -> [QuotaHistoryRecord] {
        // A dashboard account correlator is deliberately not decoded as this
        // proof. Even the no-local-evidence adoption lane must supply a proof.
        guard ["claude", "codex"].contains(provider),
              let proof = peer?.weeklyAccountFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !proof.isEmpty,
              (allowDistinctAccount && provider == "codex") || PeerRules.accountMatches(localFingerprint: localAccount, peer: peer)
                || PeerRules.mayAdoptPeerQuota(localFingerprint: localAccount, local: local) else { return [] }
        let scope = QuotaHistoryScope(provider: provider, source: "peer", profile: peerID)
        // History is not live authority. An old observation may first arrive
        // after its reset or after the sender restarts; never re-date it.
        return [("fiveHour", 300, peer?.fiveHour), ("weekly", 10080, peer?.weekly),
                ("fableWeekly", 10080, peer?.fableWeekly)].compactMap { id, duration, window in
            guard let window, let observedAt = window.observedAt, observedAt <= now,
                  observedAt.timeIntervalSince1970 > 0, let reset = window.resetsAt,
                  reset > observedAt, reset.timeIntervalSince(observedAt) <= Double(duration * 60 + 3600),
                  let percent = window.reportedPercent, (0...100).contains(percent) else { return nil }
            return QuotaHistoryRecord(scope: scope, account: NetworkStateProjection.accountPseudonym(proof),
                windowID: id, durationMinutes: duration, percentage: percent,
                observedAt: observedAt, resetsAt: reset)
        }
    }

    /// This Mac's own reading of one account (the statusline, usage API,
    /// Codex rollout or account API): one record per window that has an
    /// observation date and is not stale. No account, no record.
    public static func local(_ limits: RateLimits?, provider: String, source: String,
                             account: String?, profile: String = "local", now: Date) -> [QuotaHistoryRecord] {
        guard let account else { return [] }
        let scope = QuotaHistoryScope(provider: provider, source: source, profile: profile)
        let windows: [(String, Int, RateLimits.RateWindow?)] = [
            ("fiveHour", 300, limits?.fiveHour), ("weekly", 10080, limits?.sevenDay),
            ("fableWeekly", 10080, limits?.fableWeekly)
        ]
        return windows.compactMap { id, duration, window in
            guard let window, let observedAt = window.observedAt, !window.isStale(now: now) else { return nil }
            return QuotaHistoryRecord(scope: scope, account: account, windowID: id, durationMinutes: duration,
                percentage: window.usedPercentage, observedAt: observedAt, resetsAt: window.resetsAt)
        }
    }

    /// Read the committed SUCCESS, not its time-degraded display copy. A failed
    /// attempt is not evidence, even if a caller accidentally carries windows.
    public static func capacity(_ success: SubscriptionCapacityObservation, now: Date) -> [QuotaHistoryRecord] {
        guard success.state.rendersCapacityPercentage, success.accountConfidence == .identified,
              let account = success.accountFingerprint?.digest else { return [] }
        let scope = QuotaHistoryScope(provider: success.providerID.rawValue, source: "connector", profile: "local")
        return success.windows.compactMap { window in
            let observedAt = window.observedAt ?? success.observedAt
            guard observedAt <= now, !window.isStale(now: observedAt) else { return nil }
            return QuotaHistoryRecord(scope: scope, account: account, windowID: window.limitID,
                durationMinutes: window.durationMinutes, percentage: window.usedPercent,
                observedAt: observedAt, resetsAt: window.resetsAt)
        }
    }
}
