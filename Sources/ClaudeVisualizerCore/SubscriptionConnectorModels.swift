import Foundation

/// Plan 5 — the generic subscription-capacity connector vocabulary.
///
/// A connector observes a PROVIDER ACCOUNT's remaining subscription capacity.
/// That is a different thing from execution usage: this file deliberately
/// carries no token totals, no cost, and no session identity. Capacity windows
/// are keyed by the provider's own limit ID and explicit duration, so a plan
/// that reports one weekly limit in the `primary` slot (observed live on the
/// installed 0.154.0 CLI: `primary.windowDurationMins = 10080`) can never be
/// mistaken for the legacy positional five-hour window.

/// Which provider account a connector observes. Deliberately a small closed set:
/// adding a second connector is a plan-level decision, not a per-file one.
public enum SubscriptionConnectorProviderID: String, Sendable, CaseIterable {
    case codex
    /// Plan 6 — the experimental GLM Coding Plan capacity lane. One of the two
    /// reviewed credential readers: the GLM lane reads a credential only
    /// through its own pinned isolated child. Adding it authorized no second
    /// credential reader.
    case glm
    /// Plan 14 — the opt-in Kimi Code capacity lane. The owner explicitly
    /// approved THIS boundary on 2026-09-21: read only the already-configured
    /// Kimi Code credential from OpenCode's canonical store, send it only to
    /// Kimi's fixed first-party usage endpoint, inside its own bounded isolated
    /// probe. Like `glm`, it authorizes no other connector and widens nothing.
    case kimi

    /// The row title a capacity surface prints for this provider. The GLM title
    /// is the owner-mandated experimental label and is never abbreviated away;
    /// the Kimi title is the connector's own capacity title.
    public var connectorDisplayName: String {
        switch self {
        case .codex: return "Codex"
        case .glm: return "GLM"
        case .kimi: return "Kimi"
        }
    }

    /// Whether this lane's account fingerprint may leave LOCAL connector state.
    /// The Codex digest is derived from a documented, non-secret account id. The
    /// Plan 6 correlator is derived from the credential itself, and is therefore
    /// confined to local state and the reviewed Plan 9/10 authenticated peer
    /// envelope — never a receipt, an export, a report, an archive, a log or a
    /// fixture.
    public var exportsAccountFingerprint: Bool {
        switch self {
        case .codex: return true
        case .glm: return false
        case .kimi: return false
        }
    }

    /// The capacity row this connector feeds. Every connector id maps onto its
    /// own provider row — the mapping is total, so a new lane cannot silently
    /// fall through to the wrong provider's row.
    public var usageCapacityProvider: UsageCapacityProvider {
        switch self {
        case .codex: return .codex
        case .glm: return .glm
        case .kimi: return .kimi
        }
    }
}

public enum SubscriptionConnectorVersion {
    /// Bumped whenever the connector's observation contract changes shape.
    public static let current = 1
}

/// Lifecycle states of one connector. The four non-`fresh` "not observed"
/// states are distinct on purpose: "the user turned it off", "we are reading",
/// "this CLI version has no such method", "the account is signed out" and "the
/// read failed" must never render as the same thing.
public enum SubscriptionConnectorState: String, Sendable, Equatable, CaseIterable {
    case disabled
    case starting
    case fresh
    case stale
    /// A GLM-capacity correction: the source read succeeded and at least one
    /// known window validated, but the payload carried PROVEN-HARMLESS additive
    /// drift (an extra entry this build does not map). Independently validated,
    /// non-stale windows render their percentages; the drift is never silently
    /// upgraded into `fresh`, and it is never an alias for `unsupported`, which
    /// stays reserved for outcomes where nothing may be rendered at all.
    case partial
    case unsupported
    case authenticationRequired
    case unavailable
    case failed

    /// The public display triad every surface maps onto.
    public enum PublicTriad: String, Sendable, Equatable {
        case observed
        case stale
        case unavailable
    }

    public var triad: PublicTriad {
        switch self {
        case .fresh, .partial: return .observed
        case .stale: return .stale
        case .disabled, .starting, .unsupported, .authenticationRequired, .unavailable, .failed:
            return .unavailable
        }
    }

    /// Only an OBSERVED connector may render a capacity percentage. Everything
    /// else prints its typed state instead — never a 0%, which would invent
    /// capacity the provider never reported. `partial` is observed: its
    /// independently validated windows may render, each still gated by its own
    /// staleness at every render site.
    public var rendersCapacityPercentage: Bool { self == .fresh || self == .partial }

    public var isFailure: Bool {
        switch self {
        case .unsupported, .authenticationRequired, .unavailable, .failed: return true
        case .disabled, .starting, .fresh, .stale, .partial: return false
        }
    }
}

/// How sure the connector is that it knows WHICH account it observed.
public enum SubscriptionAccountConfidence: String, Sendable, Equatable {
    case identified
    case unidentified
    case ambiguous
}

/// A non-secret account fingerprint: the truncated digest shape the accepted
/// credential-free identity rule already uses (`AccountFingerprintRules`).
///
/// The raw account id never leaves the decoder: an observation, a receipt or a
/// log line may carry only this digest, and two lanes agree only when their
/// digests are byte-identical.
public struct SubscriptionAccountFingerprint: Sendable, Equatable, Hashable {
    public let digest: String

    public init?(digest: String) {
        let value = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count == AccountFingerprintRules.fingerprintLength,
              value.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              value.allSatisfy({ $0.isASCII }) else { return nil }
        self.digest = value
    }

    /// Digests a raw stable identity claim. The claim is not retained.
    public init?(stableIdentity: String?) {
        guard let digest = AccountFingerprintRules.fingerprint(forStableIdentity: stableIdentity) else {
            return nil
        }
        self.digest = digest
    }

    /// Digests the app-server's documented `accountId`. Same rule as the CLI
    /// login artifact, so the official lane and the accepted local-artifact lane
    /// produce the SAME digest for one account and can be reconciled.
    public init?(appServerAccountID: String?) {
        self.init(stableIdentity: appServerAccountID)
    }
}

/// The unit a window is measured in. `providerDefined` codes are bounded:
/// a provider may not turn this field into arbitrary free text.
public enum SubscriptionWindowUnit: Sendable, Equatable, Hashable {
    case tokens
    case requests
    case credits
    case percent
    case providerDefined(String)

    public static let maximumProviderCodeLength = 32

    public init?(code: String) {
        switch code {
        case "tokens": self = .tokens
        case "requests": self = .requests
        case "credits": self = .credits
        case "percent": self = .percent
        default:
            guard code.count <= Self.maximumProviderCodeLength,
                  !code.isEmpty,
                  code.allSatisfy({ $0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." })
            else { return nil }
            self = .providerDefined(code)
        }
    }

    public var code: String {
        switch self {
        case .tokens: return "tokens"
        case .requests: return "requests"
        case .credits: return "credits"
        case .percent: return "percent"
        case .providerDefined(let code): return code
        }
    }
}

/// Window classes the display layer understands. `providerDefined` is a real
/// answer, not a failure: the window is still observable, it simply is not the
/// five-hour or weekly allowance.
public enum SubscriptionCapacityWindowClass: String, Sendable, Equatable, CaseIterable {
    case fiveHour
    case sevenDay
    case providerDefined

    /// The window's staleness tolerance, mirroring the legacy thresholds.
    public var stalenessThreshold: TimeInterval {
        switch self {
        case .fiveHour: return DomainTiming.RateWindow.fiveHourStalenessThreshold
        case .sevenDay: return DomainTiming.RateWindow.sevenDayStalenessThreshold
        case .providerDefined: return DomainTiming.RateWindow.sevenDayStalenessThreshold
        }
    }

    /// Classifies a window from the provider's EXPLICIT duration only. A window
    /// without one is never guessed into a slot.
    public init(durationMinutes: Int?) {
        guard let durationMinutes else {
            self = .providerDefined
            return
        }
        if durationMinutes >= 24 * 60 {
            self = .sevenDay
        } else if durationMinutes <= 6 * 60 {
            self = .fiveHour
        } else {
            self = .providerDefined
        }
    }
}

public struct SubscriptionCapacityWindowKey: Sendable, Equatable, Hashable {
    public let limitID: String
    public let durationMinutes: Int?

    public init(limitID: String, durationMinutes: Int?) {
        self.limitID = limitID
        self.durationMinutes = durationMinutes
    }
}

/// One provider-defined capacity window.
public struct SubscriptionCapacityWindow: Sendable, Equatable {
    public let limitID: String
    public let limitName: String?
    public let durationMinutes: Int?
    public let usedPercent: Int
    public let units: SubscriptionWindowUnit
    public let resetsAt: Date?
    public let windowClass: SubscriptionCapacityWindowClass
    public let observedAt: Date?
    /// Optional hard ceiling on how long this window may present as merely
    /// stale. Past it the window is unavailable rather than old-but-real.
    /// `nil` keeps the legacy behavior exactly.
    public let stalenessCeiling: TimeInterval?
    /// The provider's detailed credit triple, only when it is internally
    /// consistent. `nil` means the detailed totals are unavailable — the
    /// percentage and reset may still be independently valid, and neither may
    /// ever be replaced by a 0%.
    public let creditTotals: SubscriptionCreditTotals?

    public init(
        limitID: String,
        limitName: String? = nil,
        durationMinutes: Int?,
        usedPercent: Int,
        units: SubscriptionWindowUnit = .percent,
        resetsAt: Date? = nil,
        observedAt: Date? = nil,
        stalenessCeiling: TimeInterval? = nil,
        creditTotals: SubscriptionCreditTotals? = nil
    ) {
        self.limitID = limitID
        self.limitName = limitName
        self.durationMinutes = durationMinutes
        self.usedPercent = usedPercent
        self.units = units
        self.resetsAt = resetsAt
        self.windowClass = SubscriptionCapacityWindowClass(durationMinutes: durationMinutes)
        self.observedAt = observedAt
        self.stalenessCeiling = stalenessCeiling
        self.creditTotals = creditTotals
    }

    public var key: SubscriptionCapacityWindowKey {
        SubscriptionCapacityWindowKey(limitID: limitID, durationMinutes: durationMinutes)
    }

    public var remainingPercent: Int { max(0, 100 - usedPercent) }

    /// The account-wide quota bucket. Named model buckets (for example
    /// `codex_bengalfox`) have their own reset schedule and must never appear in
    /// the account lane, or a later-resetting model window masks the real
    /// account usage. Legacy payloads with no ID remain eligible, `glm` is
    /// the Plan 6 account-level bucket that the credit-limit mapping produces,
    /// and `kimi` is the Plan 14 account-level bucket.
    public var isAccountQuotaBucket: Bool {
        let normalized = limitID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty || normalized == "codex" || normalized == "glm" || normalized == "kimi"
    }

    /// Mirrors the legacy `RateLimits.RateWindow` staleness contract.
    public func isStale(now: Date) -> Bool {
        if let resetsAt, now > resetsAt { return true }
        if let observedAt, now.timeIntervalSince(observedAt) < 0 { return true }
        // A window with an explicit ceiling stops being merely stale (and so
        // stops being rendered at all) once the ceiling passes — the Plan 6
        // "six hours or the observed reset boundary, whichever comes first".
        if let stalenessCeiling, let observedAt,
           now.timeIntervalSince(observedAt) > stalenessCeiling {
            return true
        }
        guard let resetsAt else { return false }
        let canBeStaleImmediatelyAfterReset = windowClass == .fiveHour && usedPercent <= 1
        let remaining = resetsAt.timeIntervalSince(now)
        return canBeStaleImmediatelyAfterReset
            && usedPercent > 0
            && remaining > windowClass.stalenessThreshold
    }

    public func effectivePercentage(now: Date) -> Int {
        isStale(now: now) ? 0 : usedPercent
    }
}

/// Optional credits/balance fields, only when the provider documents them.
/// The balance is a bounded decimal string: it is never parsed into money here
/// (fixed subscription fees and account-level balances are out of quota scope).
public struct SubscriptionCreditsSnapshot: Sendable, Equatable {
    public static let maximumBalanceLength = 24

    public let hasCredits: Bool
    public let unlimited: Bool
    public let balance: String?

    public init(hasCredits: Bool, unlimited: Bool, balance: String? = nil) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count <= Self.maximumBalanceLength,
                  trimmed.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
            return trimmed
        }
    }
}

/// Where an observation came from, and how much it may be trusted.
public enum SubscriptionSourceAuthority: String, Sendable, Equatable, CaseIterable {
    /// The official, documented, locally installed provider app-server.
    case officialAppServer
    /// A documented first-party local artifact (rollout, local store).
    case firstPartyLocalArtifact
    /// A documented first-party provider endpoint reached read-only. This is
    /// distinct from Codex's local app-server and from GLM's undocumented
    /// internal route, so Kimi can never inherit either source label.
    case firstPartyRemoteEndpoint
    /// The pre-existing undocumented probe. Kept working, always labeled.
    case legacyUnsupportedProbe
    /// Plan 6 — the owner-approved experimental GLM probe: an internal,
    /// undocumented Z.ai route reached through an isolated child. It is the
    /// designed source authority for the GLM lane, so a valid observation of it
    /// is never force-downgraded from `fresh` — but it is an undocumented
    /// source, so it is **not supported** and is never described as documented,
    /// stable or official.
    case experimentalInternalProbe

    public var isPreferred: Bool { self == .officialAppServer }

    /// Truthfulness metadata ONLY: "may this source be described as supported?"
    /// True exclusively for the official app-server and documented first-party
    /// local/remote sources. Both undocumented probes — the legacy fallback and
    /// the Plan 6 experimental internal source — answer `false`.
    ///
    /// This deliberately has NO eligibility meaning. Nothing in the connector,
    /// the normalizer, the UI or the export consults it to decide whether an
    /// observation may be kept or shown; a valid GLM observation stays `.fresh`
    /// with `isSupported == false`. Only `state.rendersCapacityPercentage`
    /// gates rendering.
    public var isSupported: Bool {
        switch self {
        case .officialAppServer, .firstPartyLocalArtifact, .firstPartyRemoteEndpoint: return true
        case .legacyUnsupportedProbe, .experimentalInternalProbe: return false
        }
    }

    /// The bounded machine code an export carries for this source's quality.
    public var qualityCode: String {
        switch self {
        case .officialAppServer: return "official"
        case .firstPartyLocalArtifact: return "first_party_local"
        case .firstPartyRemoteEndpoint: return "first_party_endpoint"
        case .legacyUnsupportedProbe: return "legacy_unsupported"
        case .experimentalInternalProbe: return "experimental_internal"
        }
    }

    public var disclosure: String {
        switch self {
        case .officialAppServer: return "Official Codex app-server (read-only)"
        case .firstPartyLocalArtifact: return "First-party local artifact (rollout)"
        case .firstPartyRemoteEndpoint: return "First-party Kimi usage endpoint (read-only)"
        case .legacyUnsupportedProbe: return "Legacy unsupported probe (fallback only)"
        case .experimentalInternalProbe: return "internal Z.ai source (undocumented)"
        }
    }
}

/// Refresh/cache/backoff policy. Capacity moves slowly, so the connector holds
/// a cached observation for the TTL and backs off after failures instead of
/// retrying on every scanner tick.
public struct SubscriptionRefreshPolicy: Sendable, Equatable {
    public let cacheTTL: TimeInterval
    public let failureBackoffBase: TimeInterval
    public let failureBackoffMaximum: TimeInterval
    /// Hard floor between two network attempts. Defaults to `cacheTTL`, which
    /// keeps every pre-Plan-6 policy byte-for-byte identical: for those lanes
    /// the attempt gate and the freshness window are the same number.
    public let minimumAttemptInterval: TimeInterval
    /// Optional point past which a retained observation is UNAVAILABLE rather
    /// than stale. `nil` keeps the legacy "stale indefinitely" behavior.
    public let unavailableAfter: TimeInterval?

    public init(
        cacheTTL: TimeInterval,
        failureBackoffBase: TimeInterval = 60,
        failureBackoffMaximum: TimeInterval = 15 * 60,
        minimumAttemptInterval: TimeInterval? = nil,
        unavailableAfter: TimeInterval? = nil
    ) {
        self.cacheTTL = cacheTTL
        self.failureBackoffBase = failureBackoffBase
        self.failureBackoffMaximum = failureBackoffMaximum
        self.minimumAttemptInterval = minimumAttemptInterval ?? cacheTTL
        self.unavailableAfter = unavailableAfter
    }

    public static let codexAppServer = SubscriptionRefreshPolicy(
        cacheTTL: DomainTiming.Codex.appServerConnectorCacheTTL,
        failureBackoffBase: DomainTiming.Codex.appServerConnectorFailureBackoff,
        failureBackoffMaximum: DomainTiming.Codex.appServerConnectorFailureBackoffMaximum
    )

    /// Plan 6 — the experimental GLM probe. A 15-minute attempt FLOOR that is
    /// deliberately shorter than the 20-minute freshness window, backoff
    /// 15 → 30 → 60 minutes capped at 60, and a six-hour stale ceiling.
    public static let glmExperimentalProbe = SubscriptionRefreshPolicy(
        cacheTTL: DomainTiming.GLM.observationFreshness,
        failureBackoffBase: DomainTiming.GLM.failureBackoffBase,
        failureBackoffMaximum: DomainTiming.GLM.failureBackoffMaximum,
        minimumAttemptInterval: DomainTiming.GLM.minimumAttemptInterval,
        unavailableAfter: DomainTiming.GLM.staleCeiling
    )

    /// Plan 14 — the opt-in Kimi probe. The same restraint shape as the GLM
    /// sibling: a 15-minute attempt FLOOR shorter than the 20-minute freshness
    /// window, backoff 15 → 30 → 60 minutes capped at 60, and a six-hour stale
    /// ceiling past which the observation is unavailable rather than old.
    public static let kimiOptInProbe = SubscriptionRefreshPolicy(
        cacheTTL: DomainTiming.Kimi.observationFreshness,
        failureBackoffBase: DomainTiming.Kimi.failureBackoffBase,
        failureBackoffMaximum: DomainTiming.Kimi.failureBackoffMaximum,
        minimumAttemptInterval: DomainTiming.Kimi.minimumAttemptInterval,
        unavailableAfter: DomainTiming.Kimi.staleCeiling
    )

    /// Exponential backoff, clamped. `attempt` is 1-based (the first failure).
    public func backoff(attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        var value = failureBackoffBase
        for _ in 1..<attempt {
            value *= 2
            if value >= failureBackoffMaximum { return failureBackoffMaximum }
        }
        return min(value, failureBackoffMaximum)
    }
}

/// One complete capacity observation for one provider account.
public struct SubscriptionCapacityObservation: Sendable, Equatable {
    public let providerID: SubscriptionConnectorProviderID
    public let connectorVersion: Int
    public let state: SubscriptionConnectorState
    public let accountFingerprint: SubscriptionAccountFingerprint?
    public let accountConfidence: SubscriptionAccountConfidence
    public let planType: String?
    public let windows: [SubscriptionCapacityWindow]
    public let credits: SubscriptionCreditsSnapshot?
    public let sourceAuthority: SubscriptionSourceAuthority
    public let observedAt: Date
    public let lastSafeErrorCode: String?
    public let refreshPolicy: SubscriptionRefreshPolicy
    /// The observed source's own version string, when it has one. Bounded and
    /// non-secret: Plan 6 records the probe contract version here.
    public let sourceVersion: String?
    /// The bounded machine code naming WHICH provider schema the numbers were
    /// read under, so a later schema can never be differenced against them.
    public let schemaDiscriminator: String?

    public init(
        providerID: SubscriptionConnectorProviderID,
        connectorVersion: Int = SubscriptionConnectorVersion.current,
        state: SubscriptionConnectorState,
        accountFingerprint: SubscriptionAccountFingerprint?,
        accountConfidence: SubscriptionAccountConfidence,
        planType: String? = nil,
        windows: [SubscriptionCapacityWindow],
        credits: SubscriptionCreditsSnapshot? = nil,
        sourceAuthority: SubscriptionSourceAuthority,
        observedAt: Date,
        lastSafeErrorCode: String? = nil,
        refreshPolicy: SubscriptionRefreshPolicy,
        sourceVersion: String? = nil,
        schemaDiscriminator: String? = nil
    ) {
        self.providerID = providerID
        self.connectorVersion = connectorVersion
        self.state = state
        self.accountFingerprint = accountFingerprint
        self.accountConfidence = accountConfidence
        self.planType = planType
        self.windows = windows
        self.credits = credits
        self.sourceAuthority = sourceAuthority
        self.observedAt = observedAt
        self.lastSafeErrorCode = lastSafeErrorCode
        self.refreshPolicy = refreshPolicy
        self.sourceVersion = sourceVersion
        self.schemaDiscriminator = schemaDiscriminator
    }

    public func window(windowClass: SubscriptionCapacityWindowClass) -> SubscriptionCapacityWindow? {
        windows.first { $0.windowClass == windowClass && $0.isAccountQuotaBucket }
    }

    public func window(durationMinutes: Int) -> SubscriptionCapacityWindow? {
        windows.first { $0.durationMinutes == durationMinutes && $0.isAccountQuotaBucket }
    }

    public var fiveHour: SubscriptionCapacityWindow? { window(windowClass: .fiveHour) }
    public var weekly: SubscriptionCapacityWindow? { window(windowClass: .sevenDay) }

    public var fiveHourPercent: Int? { fiveHour?.usedPercent }
    public var weeklyPercent: Int? { weekly?.usedPercent }

    /// Freshness of the whole observation (never of one window alone).
    ///
    /// `partial` participates in the same freshness resolution as `fresh`: an
    /// aged partial observation becomes `stale` (and past the ceiling,
    /// `unavailable`) exactly as a fresh one does, so a partial lane can never
    /// outlive its numbers. `rendersAnyPercentage` accepts `fresh` and `partial`,
    /// which is Codex's own display contract plus the GLM partial correction.
    public func refreshedState(now: Date) -> SubscriptionConnectorState {
        guard state == .fresh || state == .partial || state == .stale else { return state }
        let resolved = SubscriptionCapacityRules.state(
            hasWindows: !windows.isEmpty,
            observedAt: observedAt,
            now: now,
            policy: refreshPolicy
        )
        // A `partial` observation degrades with age exactly like a fresh one,
        // but never resolves UP to `fresh`: its additive drift stays typed.
        if state == .partial, resolved == .fresh { return .partial }
        return resolved
    }

    /// True only when the connector is genuinely observed and at least one
    /// account window is currently renderable. `partial` is observed: its
    /// independently validated windows count here, each still staleness-gated.
    public func rendersAnyPercentage(now: Date) -> Bool {
        [SubscriptionConnectorState.fresh, .partial].contains(refreshedState(now: now))
            && windows.contains { $0.isAccountQuotaBucket && !$0.isStale(now: now) }
    }

    /// A copy carrying a different lifecycle state (used by source selection,
    /// which may downgrade an authority's freshness but never its data).
    public func withState(_ state: SubscriptionConnectorState) -> SubscriptionCapacityObservation {
        SubscriptionCapacityObservation(
            providerID: providerID,
            connectorVersion: connectorVersion,
            state: state,
            accountFingerprint: accountFingerprint,
            accountConfidence: accountConfidence,
            planType: planType,
            windows: windows,
            credits: credits,
            sourceAuthority: sourceAuthority,
            observedAt: observedAt,
            lastSafeErrorCode: lastSafeErrorCode,
            refreshPolicy: refreshPolicy,
            sourceVersion: sourceVersion,
            schemaDiscriminator: schemaDiscriminator
        )
    }
}

public enum SubscriptionCapacityRules {
    /// Fresh when observed within the policy's cache TTL; stale afterwards.
    /// No windows at all is `unavailable` — never a zeroed percentage.
    public static func state(
        hasWindows: Bool,
        observedAt: Date,
        now: Date,
        policy: SubscriptionRefreshPolicy
    ) -> SubscriptionConnectorState {
        guard hasWindows else { return .unavailable }
        let age = now.timeIntervalSince(observedAt)
        guard age >= 0 else { return .stale }
        if age <= policy.cacheTTL { return .fresh }
        // A lane that declares a ceiling stops being stale there: past it the
        // window is unavailable, so no surface can render old numbers as real.
        if let unavailableAfter = policy.unavailableAfter, age > unavailableAfter {
            return .unavailable
        }
        return .stale
    }

    /// Merges window sets keyed by (limit id, duration). Same-key windows use the
    /// F-076-safe preference: a reset stamp inside the tolerance is the SAME
    /// window, so the fresher `observedAt` wins rather than latching the larger
    /// stamp; a genuine rollover (far-apart resets) still wins on `resetsAt`.
    public static func mergeWindows(
        _ a: [SubscriptionCapacityWindow],
        _ b: [SubscriptionCapacityWindow]
    ) -> [SubscriptionCapacityWindow] {
        var merged: [SubscriptionCapacityWindowKey: SubscriptionCapacityWindow] = [:]
        for window in a + b {
            let key = window.key
            guard let existing = merged[key] else {
                merged[key] = window
                continue
            }
            merged[key] = preferredWindow(existing, window)
        }
        return merged.values.sorted { lhs, rhs in
            if lhs.limitID != rhs.limitID { return lhs.limitID < rhs.limitID }
            return (lhs.durationMinutes ?? Int.max) < (rhs.durationMinutes ?? Int.max)
        }
    }

    public static func preferredWindow(
        _ a: SubscriptionCapacityWindow,
        _ b: SubscriptionCapacityWindow
    ) -> SubscriptionCapacityWindow {
        if let ar = a.resetsAt, let br = b.resetsAt {
            if abs(ar.timeIntervalSince(br)) > DomainTiming.RateWindow.sameWindowResetTolerance {
                return br > ar ? b : a
            }
            if let ao = a.observedAt, let bo = b.observedAt, ao != bo {
                return bo > ao ? b : a
            }
            if a.observedAt == nil, b.observedAt != nil { return b }
            if b.observedAt == nil, a.observedAt != nil { return a }
        } else if a.resetsAt == nil, b.resetsAt != nil {
            return b
        } else if b.resetsAt == nil, a.resetsAt != nil {
            return a
        }
        return b.usedPercent > a.usedPercent ? b : a
    }

    /// The compatibility adapter: expresses an observation as the legacy
    /// positional `RateLimits` the rest of the app already renders, with the
    /// SAME field semantics the legacy Codex rollout decoder produces.
    ///
    /// Only account-quota windows with an EXPLICIT duration are mapped; a window
    /// without one is not guessed into a slot, and an absent window stays absent.
    public static func compatibilityRateLimits(
        _ observation: SubscriptionCapacityObservation,
        now: Date
    ) -> RateLimits? {
        var fiveHour: RateLimits.RateWindow?
        var sevenDay: RateLimits.RateWindow?

        for window in observation.windows where window.isAccountQuotaBucket {
            guard let resetsAt = window.resetsAt else { continue }
            let windowType: RateLimits.RateWindow.WindowType
            switch window.windowClass {
            case .fiveHour: windowType = .fiveHour
            case .sevenDay: windowType = .sevenDay
            case .providerDefined: continue
            }
            let legacy = RateLimits.RateWindow(
                usedPercentage: window.usedPercent,
                resetsAt: resetsAt,
                windowType: windowType,
                // Same policy as CodexTokenCountReducer: only the 1%-floor
                // five-hour snapshot is treated as possibly-just-reset.
                canBeStaleImmediatelyAfterReset: windowType == .fiveHour && window.usedPercent <= 1,
                observedAt: observation.observedAt
            )
            switch windowType {
            case .fiveHour: fiveHour = legacy
            case .sevenDay: sevenDay = legacy
            }
        }

        guard fiveHour != nil || sevenDay != nil else { return nil }
        return RateLimits(fiveHour: fiveHour, sevenDay: sevenDay)
    }
}

/// Chooses ONE capacity lane from several observations of the same provider.
///
/// Authority wins over freshness: the official app-server observation supersedes
/// the documented local artifact, which supersedes the legacy probe. Lanes whose
/// account relationship cannot be proved are never merged, and an ambiguous
/// account set fails `unavailable` rather than picking arbitrarily.
public enum SubscriptionSourcePrecedence {
    private static let authorityOrder: [SubscriptionSourceAuthority] = [
        .officialAppServer, .firstPartyLocalArtifact, .firstPartyRemoteEndpoint, .legacyUnsupportedProbe,
        .experimentalInternalProbe,
    ]

    public static func canMerge(
        _ a: SubscriptionCapacityObservation,
        _ b: SubscriptionCapacityObservation
    ) -> Bool {
        // One quota window per PROVIDER account. Two lanes never describe the
        // same resource — a GLM credit window and a Codex rate-limit window are
        // different subscriptions even if a digest shape happens to agree — so
        // an equal-looking fingerprint across providers is a coincidence, not a
        // reconciliation. This is a precondition added by Plan 6, and it can
        // only ever REMOVE a merge: every same-provider Codex answer is
        // byte-for-byte what Plan 5 shipped.
        guard a.providerID == b.providerID else { return false }
        guard a.accountConfidence == .identified, b.accountConfidence == .identified else {
            return false
        }
        guard let af = a.accountFingerprint, let bf = b.accountFingerprint else { return false }
        return af == bf
    }

    public static func select(
        _ candidates: [SubscriptionCapacityObservation],
        now: Date = Date()
    ) -> SubscriptionCapacityObservation? {
        let usable = candidates.filter { !$0.windows.isEmpty || $0.state.isFailure }
        guard !usable.isEmpty else { return nil }

        // `select` chooses ONE lane, and a lane belongs to exactly one provider.
        // A candidate set that spans providers is therefore not a lane at all:
        // report none rather than hand a caller one subscription's window under
        // another's identity. Single-provider input — every Plan 5 caller — is
        // untouched, which is also why the ambiguity rule below can be stated
        // once for the whole set.
        guard Set(usable.map(\.providerID)).count == 1 else { return nil }

        // Account ambiguity: two different identified accounts cannot be one lane.
        let identified = Set(usable.compactMap { observation -> SubscriptionAccountFingerprint? in
            observation.accountConfidence == .identified ? observation.accountFingerprint : nil
        })
        if identified.count > 1, let first = usable.first {
            return SubscriptionCapacityObservation(
                providerID: first.providerID,
                connectorVersion: first.connectorVersion,
                state: .unavailable,
                accountFingerprint: nil,
                accountConfidence: .ambiguous,
                planType: nil,
                windows: [],
                credits: nil,
                sourceAuthority: first.sourceAuthority,
                observedAt: now,
                lastSafeErrorCode: "ambiguousAccount",
                refreshPolicy: first.refreshPolicy
            )
        }

        let ordered = usable.sorted { lhs, rhs in
            let li = authorityOrder.firstIndex(of: lhs.sourceAuthority) ?? authorityOrder.count
            let ri = authorityOrder.firstIndex(of: rhs.sourceAuthority) ?? authorityOrder.count
            return li < ri
        }
        guard let best = ordered.first else { return nil }

        // An identified observation must not be displaced by an unidentified one
        // of equal authority, and vice versa: they are separate lanes.
        let sameAuthority = ordered.filter { $0.sourceAuthority == best.sourceAuthority }
        if best.accountConfidence == .unidentified,
           let identifiedPeer = sameAuthority.first(where: { $0.accountConfidence == .identified }) {
            return present(identifiedPeer)
        }
        return present(best)
    }

    /// The legacy probe may never PRESENT as freshly official data: its
    /// observation is reported as stale so no surface renders it as capacity.
    private static func present(_ observation: SubscriptionCapacityObservation) -> SubscriptionCapacityObservation {
        guard observation.sourceAuthority == .legacyUnsupportedProbe else { return observation }
        return observation.withState(.stale)
    }
}

/// The two independent user controls: whether the connector may ACTIVATE (start
/// a child, read outbound) and whether its row is DISPLAYED. Display hiding is
/// display-only and preserves retained history; disabling activity stops the
/// future without erasing the past.
public struct SubscriptionConnectorToggles: Sendable, Equatable, Codable {
    public var connectorEnabled: Bool
    public var displayEnabled: Bool
    public var disclosureAccepted: Bool

    public init(connectorEnabled: Bool = false, displayEnabled: Bool = true, disclosureAccepted: Bool = false) {
        self.connectorEnabled = connectorEnabled
        self.displayEnabled = displayEnabled
        self.disclosureAccepted = disclosureAccepted
    }

    /// Default-safe: inactive, disclosure unaccepted, display visible whenever
    /// data exists. Adding this feature therefore changes nothing until the owner
    /// turns it on.
    public static let defaults = SubscriptionConnectorToggles()
}

public struct SubscriptionConnectorToggleDecision: Sendable, Equatable {
    public let startsChildProcess: Bool
    public let refreshesNow: Bool
    public let showsConnectorRow: Bool
    public let clearsObservationHistory: Bool

    public var retainsObservationHistory: Bool { !clearsObservationHistory }
}

public enum SubscriptionConnectorToggleRules {
    public static func decide(
        toggles: SubscriptionConnectorToggles,
        providerVisible: Bool,
        lastObservation: SubscriptionCapacityObservation?,
        lastAttemptAt: Date? = nil,
        lastFailureAt: Date? = nil,
        now: Date,
        sessionInFlight: Bool,
        policy explicitPolicy: SubscriptionRefreshPolicy? = nil,
        consecutiveFailures: Int? = nil
    ) -> SubscriptionConnectorToggleDecision {
        // The lane's own policy wins when the caller knows it; otherwise the
        // last observation carries it, and only a lane that has never observed
        // anything falls back to the Plan 5 default.
        let policy = explicitPolicy ?? lastObservation?.refreshPolicy ?? .codexAppServer
        let active = toggles.connectorEnabled && toggles.disclosureAccepted && !sessionInFlight

        var due = lastAttemptAt == nil
        if let lastAttemptAt {
            let age = now.timeIntervalSince(lastAttemptAt)
            // The ATTEMPT floor, not the freshness window: Plan 6 keeps these
            // deliberately distinct (15 minutes of restraint, 20 minutes of
            // freshness). For every pre-Plan-6 policy they are the same number.
            due = age < 0 || age >= policy.minimumAttemptInterval
        }
        if due, let lastFailureAt {
            let sinceFailure = now.timeIntervalSince(lastFailureAt)
            // Effective interval is max(attempt floor, backoff).
            let interval = max(policy.minimumAttemptInterval, policy.backoff(attempt: backoffAttempt(
                consecutiveFailures: consecutiveFailures,
                since: lastFailureAt,
                lastAttemptAt: lastAttemptAt,
                policy: policy
            )))
            due = sinceFailure >= interval
        }

        return SubscriptionConnectorToggleDecision(
            startsChildProcess: active,
            refreshesNow: active && due,
            showsConnectorRow: toggles.connectorEnabled
                && toggles.displayEnabled
                && providerVisible
                && lastObservation != nil,
            clearsObservationHistory: false
        )
    }

    /// Which rung of the backoff ladder applies. The caller that owns the lane
    /// knows how many failures happened in a row, and that is the only honest
    /// answer — the lag heuristic below cannot distinguish "first failure" from
    /// "fourth failure", because the coordinator records the attempt and the
    /// failure at the same instant. The heuristic is kept for callers that do
    /// not track the count, so no existing call site changes meaning.
    private static func backoffAttempt(
        consecutiveFailures: Int?,
        since failureAt: Date,
        lastAttemptAt: Date?,
        policy: SubscriptionRefreshPolicy
    ) -> Int {
        if let consecutiveFailures, consecutiveFailures > 0 {
            return consecutiveFailures
        }
        return failureAttemptCount(since: failureAt, lastAttemptAt: lastAttemptAt, policy: policy)
    }

    /// Attempts since the last failure, derived from the shared clock so the
    /// backoff stays a pure function of the two timestamps.
    private static func failureAttemptCount(
        since failureAt: Date,
        lastAttemptAt: Date?,
        policy: SubscriptionRefreshPolicy
    ) -> Int {
        guard let lastAttemptAt, lastAttemptAt > failureAt else { return 1 }
        let lag = lastAttemptAt.timeIntervalSince(failureAt)
        guard lag > 0 else { return 1 }
        return max(1, Int(lag / max(1, policy.minimumAttemptInterval)))
    }
}

/// The redacted, non-secret record of one connector cycle. This is the only
/// thing the app may log or show: no raw provider payload, no account id, no
/// credential value, no email.
public struct SubscriptionConnectorReceipt: Sendable, Equatable, CustomStringConvertible {
    public let providerID: SubscriptionConnectorProviderID
    public let state: SubscriptionConnectorState
    public let sourceAuthority: SubscriptionSourceAuthority
    public let accountFingerprint: String?
    public let accountConfidence: SubscriptionAccountConfidence
    public let planType: String?
    public let windowSummary: String
    public let binaryMatchesPin: Bool
    public let initializeVersion: String?
    public let lastSafeErrorCode: String?
    public let sourceVersion: String?
    public let schemaDiscriminator: String?

    public init(
        observation: SubscriptionCapacityObservation,
        binaryMatchesPin: Bool,
        initializeVersion: String? = nil
    ) {
        providerID = observation.providerID
        state = observation.state
        sourceAuthority = observation.sourceAuthority
        // A lane that does not export its fingerprint keeps it in local state
        // only, even here.
        accountFingerprint = observation.providerID.exportsAccountFingerprint
            ? observation.accountFingerprint?.digest
            : nil
        accountConfidence = observation.accountConfidence
        planType = observation.planType
        windowSummary = observation.windows
            .filter { $0.isAccountQuotaBucket }
            .map { window in
                let duration = window.durationMinutes.map { "\($0)m" } ?? "unknownDuration"
                return "\(window.limitID):\(duration):\(window.usedPercent)%"
            }
            .joined(separator: ",")
        self.binaryMatchesPin = binaryMatchesPin
        self.initializeVersion = initializeVersion
        lastSafeErrorCode = observation.lastSafeErrorCode
        sourceVersion = observation.sourceVersion
        schemaDiscriminator = observation.schemaDiscriminator
    }

    public var description: String {
        "capacity[\(providerID.rawValue)] state=\(state.rawValue) authority=\(sourceAuthority.rawValue)"
            + " account=\(accountFingerprint ?? "unidentified") confidence=\(accountConfidence.rawValue)"
            + " plan=\(planType ?? "unknown") windows=[\(windowSummary)]"
            + " pin=\(binaryMatchesPin ? "ok" : "drift") version=\(initializeVersion ?? "unknown")"
            + " source=\(sourceVersion ?? "unknown") schema=\(schemaDiscriminator ?? "unknown")"
            + " error=\(lastSafeErrorCode ?? "none")"
    }
}
