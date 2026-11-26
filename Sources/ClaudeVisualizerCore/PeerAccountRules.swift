import Foundation

/// Account-level facts that one Mac observes and the other may not (s126):
/// the GLM/Kimi capacity windows and the DeepSeek and OpenRouter prepaid
/// balances.
///
/// Same posture as `PeerRules.mayAdoptPeerQuota`: the peer's reading is shown
/// ONLY when this Mac has nothing of its own for that account. GLM and Kimi do
/// not export an account fingerprint (their correlator is derived from the
/// credential), so there is no proof that two readings describe one account and
/// therefore no merge — a local observation always wins outright. Display-only:
/// adopted values never enter `state.json`, so the two Macs cannot echo each
/// other's numbers back and forth.
public extension PeerRules {
    /// The observation to display for a GLM/Kimi lane: the local one whenever it
    /// carries any window, otherwise the live peer's rebuilt observation.
    static func sharedCapacityObservation(
        local: SubscriptionCapacityObservation?,
        peer: PeerCapacity?,
        provider: SubscriptionConnectorProviderID,
        peerFreshness: Freshness,
        now: Date = Date()
    ) -> SubscriptionCapacityObservation? {
        if let local, !local.windows.isEmpty { return local }
        guard peerFreshness == .live,
              let remote = capacityObservation(from: peer, provider: provider, now: now) else { return local }
        return remote
    }

    /// Rebuilds a display observation from the peer's export, or nil when the
    /// export is unusable. Only windows the PEER itself decided to render are
    /// kept: `rendersPercent` is that build's verdict, and a window it refused to
    /// draw (stale, drifted) must not become a percentage here.
    static func capacityObservation(
        from peer: PeerCapacity?,
        provider: SubscriptionConnectorProviderID,
        now: Date = Date()
    ) -> SubscriptionCapacityObservation? {
        guard let peer,
              provider != .codex,
              peer.provider == nil || peer.provider == provider.rawValue,
              let observedAt = peer.observedAt,
              let rawState = peer.state,
              let state = SubscriptionConnectorState(rawValue: rawState),
              [.fresh, .partial, .stale].contains(state) else { return nil }

        let ceiling: TimeInterval
        let policy: SubscriptionRefreshPolicy
        let defaultAuthority: SubscriptionSourceAuthority
        switch provider {
        case .glm:
            ceiling = DomainTiming.GLM.staleCeiling
            policy = .glmExperimentalProbe
            defaultAuthority = .experimentalInternalProbe
        case .kimi:
            ceiling = DomainTiming.Kimi.staleCeiling
            policy = .kimiOptInProbe
            defaultAuthority = .firstPartyRemoteEndpoint
        case .codex:
            return nil
        }
        let authority = SubscriptionSourceAuthority.allCases.first { $0.qualityCode == peer.sourceQuality }
            ?? defaultAuthority

        let windows: [SubscriptionCapacityWindow] = peer.windows.compactMap { window in
            guard window.rendersPercent == true,
                  window.isStale != true,
                  let limitID = window.limitID,
                  let used = window.usedPercent,
                  (0...100).contains(used),
                  let units = SubscriptionWindowUnit(code: window.units ?? "percent") else { return nil }
            var credits: SubscriptionCreditTotals?
            if let total = window.creditTotal, let usedCredits = window.creditUsed, let remaining = window.creditRemaining {
                credits = SubscriptionCreditTotals(total: total, used: usedCredits, remaining: remaining)
            }
            let rebuilt = SubscriptionCapacityWindow(
                limitID: limitID,
                limitName: window.limitName,
                durationMinutes: window.durationMinutes,
                usedPercent: used,
                units: units,
                resetsAt: window.resetsAt,
                observedAt: window.observedAt ?? observedAt,
                stalenessCeiling: ceiling,
                creditTotals: credits
            )
            return rebuilt.isAccountQuotaBucket && !rebuilt.isStale(now: now) ? rebuilt : nil
        }
        guard !windows.isEmpty else { return nil }

        let observation = SubscriptionCapacityObservation(
            providerID: provider,
            state: state,
            accountFingerprint: nil,
            accountConfidence: .unidentified,
            planType: peer.planType,
            windows: windows,
            sourceAuthority: authority,
            observedAt: observedAt,
            lastSafeErrorCode: peer.lastSafeErrorCode,
            refreshPolicy: policy,
            sourceVersion: peer.sourceVersion,
            schemaDiscriminator: peer.schemaDiscriminator
        )
        return observation.withState(observation.refreshedState(now: now))
    }

    /// The DeepSeek balance to display when this Mac holds no key of its own:
    /// the live peer's last reading, or nil. Amounts must parse as plain
    /// decimals and currencies as three uppercase letters, or the entry is
    /// dropped rather than shown wrong.
    static func deepSeekBalance(from peer: PeerBalance?, peerFreshness: Freshness) -> DeepSeekBalanceObservation? {
        guard peerFreshness == .live, let peer, let observedAt = peer.observedAt else { return nil }
        let balances: [DeepSeekBalanceObservation.CurrencyBalance] = peer.amounts.compactMap { amount in
            guard amount.currency.count == 3,
                  amount.currency.allSatisfy({ $0.isASCII && $0.isUppercase }),
                  amount.total.count <= 24,
                  amount.total.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-") }),
                  let total = Decimal(string: amount.total, locale: Locale(identifier: "en_US_POSIX")),
                  !total.isNaN else { return nil }
            return .init(currency: amount.currency, total: total, granted: 0, toppedUp: 0)
        }
        guard !balances.isEmpty else { return nil }
        return DeepSeekBalanceObservation(isAvailable: true, balances: balances, observedAt: observedAt)
    }

    /// The OpenRouter balance to display when this Mac holds no management key
    /// of its own (s129, F-124): the live peer's USD reading under
    /// `balances.openrouter`, or nil. Same amount rules as DeepSeek's; the
    /// balance may be slightly negative. Display-only, never re-exported.
    static func openRouterBalance(from peer: PeerBalance?, peerFreshness: Freshness) -> OpenRouterCreditsObservation? {
        guard let usd = deepSeekBalance(from: peer, peerFreshness: peerFreshness)?
            .balances.first(where: { $0.currency == "USD" }),
              let observedAt = peer?.observedAt else { return nil }
        return OpenRouterCreditsObservation(balance: usd.total, totalCredits: nil, totalUsage: nil, observedAt: observedAt)
    }
}
